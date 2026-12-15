import { convexTest } from "convex-test";
import { makeFunctionReference } from "convex/server";
import { afterEach, describe, expect, test, vi } from "vitest";
import schema from "../schema";
import { modules } from "../test.setup";
import { api, internal } from "../_generated/api";
import type { Id } from "../_generated/dataModel";
import { decryptProviderToken, encryptProviderToken } from "../purchaseProvider";
import { productionDeploymentUrl } from "../authEnvironment";
import acceptanceTarget from "../../../../config/PurchaseAcceptanceTarget.json";

const mutation = (name: string) =>
  makeFunctionReference<"mutation">(`purchaseConnectionStore:${name}`);
const query = (name: string) => makeFunctionReference<"query">(`purchaseConnectionStore:${name}`);
const action = (name: string) => makeFunctionReference<"action">(`purchaseConnections:${name}`);

afterEach(() => {
  vi.unstubAllEnvs();
  vi.unstubAllGlobals();
});

async function fixture() {
  const t = convexTest(schema, modules);
  const owner = await t.run((ctx) =>
    ctx.db.insert("accounts", {
      id: "auth_owner",
      email: "owner@test.com",
      display_name: "Owner",
      member_id: "owner-member",
      created_at: 1
    })
  );
  const other = await t.run((ctx) =>
    ctx.db.insert("accounts", {
      id: "auth_other",
      email: "other@test.com",
      display_name: "Other",
      member_id: "other-member",
      created_at: 1
    })
  );
  const user = t.withIdentity({ subject: "auth_owner", email: "owner@test.com" });
  return { t, owner, other, user };
}

function configure() {
  vi.stubEnv("PLAID_ENV", "sandbox");
  vi.stubEnv("PLAID_CLIENT_ID", "client-test");
  vi.stubEnv("PLAID_SANDBOX_SECRET", "secret-test");
  vi.stubEnv("PURCHASE_TOKEN_ENCRYPTION_KEY", Buffer.alloc(32, 3).toString("base64"));
}

function configureLiveFixture(owner: Id<"accounts"> | undefined, template: string | undefined) {
  vi.stubEnv("PAYBACK_AUTH_ENV", "production");
  vi.stubEnv("CONVEX_CLOUD_URL", productionDeploymentUrl);
  vi.stubEnv("PLAID_ENV", "production");
  vi.stubEnv("PLAID_CLIENT_ID", "fixture-client");
  vi.stubEnv("PLAID_PRODUCTION_SECRET", "fixture-only");
  vi.stubEnv("PURCHASE_TOKEN_ENCRYPTION_KEY", Buffer.alloc(32, 3).toString("base64"));
  vi.stubEnv("PLAID_PILOT_ACCOUNT_ID", owner);
  vi.stubEnv("PLAID_LINK_CUSTOMIZATION_NAME", template);
}

async function connected() {
  configure();
  const f = await fixture();
  const connection = await f.t.run(async (ctx) => {
    const id = await ctx.db.insert("purchase_connections", {
      owner_id: f.owner,
      item_id: "item-one",
      environment: "sandbox",
      institution_name: "Bank",
      status: "active",
      generation: 1,
      created_at: 1,
      updated_at: 1
    });
    await ctx.db.insert("purchase_connection_secrets", {
      connection_id: id,
      access_token: encryptProviderToken("access-one", `${f.owner}:access`)
    });
    return id;
  });
  return { ...f, connection };
}

test("a fractional-cent bank row cannot block other purchases or be rounded into a debt", async () => {
  const { t, user, connection } = await connected();
  const actor = { expected_account_id: "auth_owner" };
  const charge = {
    name: "Sample Store",
    transaction_id: "posted",
    account_id: "card",
    amount: 16.99,
    iso_currency_code: "USD",
    date: "2026-12-13",
    pending: false
  };
  const precise = { ...charge, transaction_id: "extra", name: "Extra", amount: 12.345 };
  const page = {
    accounts: [{ account_id: "card", type: "credit", subtype: "credit card" }],
    removed: [],
    has_more: false
  };
  vi.stubGlobal(
    "fetch",
    vi
      .fn()
      .mockResolvedValueOnce(
        Response.json({ ...page, added: [precise, charge], modified: [], next_cursor: "first" })
      )
      .mockResolvedValueOnce(
        Response.json({
          ...page,
          added: [],
          modified: [{ ...precise, amount: 12.35 }],
          next_cursor: "second"
        })
      )
  );
  expect(await user.action(api.purchaseConnections.refresh, actor)).toEqual({ synced: 1 });
  const rows = (await user.query(api.purchases.list, actor)).purchases;
  const blocked = rows.find((row) => row.merchant === "Extra");
  expect(blocked).toMatchObject({
    unrounded_amount: "12.345",
    amount_minor: 0,
    excluded_reason: expect.stringContaining("whole cents")
  });
  expect(rows.find((row) => row.merchant === "Sample Store")).toMatchObject({ amount_minor: 1699 });
  expect((await t.run((ctx) => ctx.db.get(connection)))?.cursor).toBe("first");
  expect(
    (
      await t
        .withIdentity({ subject: "auth_other", email: "other@test.com" })
        .query(api.purchases.list, {})
    ).purchases
  ).toEqual([]);
  await user.action(api.purchaseConnections.refresh, actor);
  const fixed = await user.query(api.purchases.get, { ...actor, purchase_id: blocked!.id });
  expect(fixed).toMatchObject({ amount_minor: 1235, revision: 2 });
  expect(fixed.unrounded_amount).toBeUndefined();
  expect(fixed.excluded_reason).toBeUndefined();
});

test.each([
  ["INTERNAL_SERVER_ERROR", 503],
  ["INVALID_ACCESS_TOKEN", 400],
  ["INVALID_RESPONSE", 200]
] as const)(
  "an unconfirmed removal (%s) stops imports and exposes a retry only to the owner",
  async (code, status) => {
    const { t, user, connection } = await connected();
    const args = { expected_account_id: "auth_owner", connection_id: connection };
    const request = vi
      .fn()
      .mockResolvedValueOnce(Response.json(status === 200 ? {} : { error_code: code }, { status }))
      .mockResolvedValueOnce(Response.json({ request_id: "test-remove" }));
    vi.stubGlobal("fetch", request);
    await expect(user.action(api.purchaseConnections.disconnect, args)).rejects.toThrow();
    const inbox = await user.query(api.purchases.list, {});
    expect(inbox.connections).toMatchObject([
      { id: connection, status: "disconnected", revocation_pending: true }
    ]);
    expect(JSON.stringify(inbox)).not.toMatch(/access-one|item-one|token|secret/);
    const other = t.withIdentity({ subject: "auth_other", email: "other@test.com" });
    expect((await other.query(api.purchases.list, {})).connections).toEqual([]);
    expect(
      await user.action(api.purchaseConnections.refresh, { expected_account_id: "auth_owner" })
    ).toEqual({ synced: 0 });
    expect(request).toHaveBeenCalledTimes(1);
    expect(
      await t.run((ctx) => ctx.db.query("purchase_connection_secrets").first())
    ).not.toBeNull();
    await user.action(api.purchaseConnections.disconnect, args);
    expect(
      (await user.query(api.purchases.list, {})).connections[0]?.revocation_pending
    ).toBeFalsy();
    expect(await t.run((ctx) => ctx.db.query("purchase_connection_secrets").first())).toBeNull();
    expect(request).toHaveBeenCalledTimes(2);
  }
);

test("a retry after Plaid already removed the Item completes the disconnect", async () => {
  const { t, user, connection } = await connected();
  const request = vi
    .fn()
    .mockResolvedValueOnce(Response.json({ error_code: "ITEM_NOT_FOUND" }, { status: 400 }));
  vi.stubGlobal("fetch", request);
  const args = { expected_account_id: "auth_owner", connection_id: connection };
  await user.action(api.purchaseConnections.disconnect, args);
  await user.action(api.purchaseConnections.disconnect, args);
  expect((await user.query(api.purchases.list, {})).connections[0]?.revocation_pending).toBeFalsy();
  expect(await t.run((ctx) => ctx.db.query("purchase_connection_secrets").first())).toBeNull();
  expect(request).toHaveBeenCalledTimes(1);
});

test.each(["active", "reauth_required"] as const)(
  "revoking access outside PayBack retires the %s Item and preserves history",
  async (status) => {
    const { t, user, connection } = await connected();
    const args = { expected_account_id: "auth_owner" };
    const request = vi
      .fn()
      .mockResolvedValueOnce(
        Response.json({
          accounts: [{ account_id: "card", type: "credit", subtype: "credit card" }],
          added: [
            {
              name: "Market",
              transaction_id: "posted",
              account_id: "card",
              amount: 12.5,
              iso_currency_code: "USD",
              date: "2026-12-13",
              pending: false
            }
          ],
          modified: [],
          removed: [],
          next_cursor: "verified",
          has_more: false
        })
      )
      .mockResolvedValueOnce(Response.json({ error_code: "ITEM_NOT_FOUND" }, { status: 400 }));
    vi.stubGlobal("fetch", request);
    await user.action(api.purchaseConnections.refresh, args);
    await t.run((ctx) => ctx.db.patch(connection, { status }));
    expect(await user.action(api.purchaseConnections.refresh, args)).toEqual({ synced: 0 });
    expect(await t.run((ctx) => ctx.db.get(connection))).toMatchObject({
      status: "disconnected",
      revocation_complete: true,
      generation: 2,
      cursor: "verified"
    });
    expect(await t.run((ctx) => ctx.db.query("purchase_connection_secrets").first())).toBeNull();
    const inbox = await user.query(api.purchases.list, args);
    expect(inbox.purchases).toMatchObject([{ merchant: "Market", amount_minor: 1250 }]);
    expect(inbox.connections).toMatchObject([
      { status: "disconnected", disconnect_reason: "revoked" }
    ]);
    await user.action(api.purchaseConnections.refresh, args);
    expect(request).toHaveBeenCalledTimes(2);
  }
);

test.each(["active", "reauth_required"] as const)(
  "a delayed missing Item response cannot retire a newer %s connection",
  async (status) => {
    const { t, user, connection, owner } = await connected();
    await t.run((ctx) => ctx.db.patch(connection, { status }));
    vi.stubGlobal(
      "fetch",
      vi.fn(async () => {
        if (status === "active") {
          await t.run((ctx) => ctx.db.patch(connection, { sync_lease: "newer-worker" }));
        } else {
          await t.mutation(mutation("finishRepair"), {
            owner_id: owner,
            connection_id: connection,
            generation: 1,
            item_id: "item-one"
          });
        }
        return Response.json({ error_code: "ITEM_NOT_FOUND" }, { status: 400 });
      })
    );
    await user.action(api.purchaseConnections.refresh, { expected_account_id: "auth_owner" });
    expect((await t.run((ctx) => ctx.db.get(connection)))?.status).toEqual("active");
    expect(
      await t.run((ctx) => ctx.db.query("purchase_connection_secrets").first())
    ).not.toBeNull();
  }
);

test("a previously working bank that now needs an update offers reconnection", async () => {
  const { t, user, connection } = await connected();
  await t.run((ctx) => ctx.db.patch(connection, { cursor: "previous", last_synced_at: 1 }));
  vi.stubGlobal(
    "fetch",
    vi.fn(async () => Response.json({ error_code: "ITEM_NOT_SUPPORTED" }, { status: 400 }))
  );
  await expect(
    user.action(api.purchaseConnections.refresh, { expected_account_id: "auth_owner" })
  ).rejects.toThrow(/PURCHASES_REAUTH_REQUIRED/);
  expect((await user.query(api.purchases.list, {})).connections).toMatchObject([
    { id: connection, status: "reauth_required" }
  ]);
  expect((await t.run((ctx) => ctx.db.get(connection)))?.cursor).toBe("previous");
});

test.each(["ready", "unsupported"] as const)(
  "an empty first cursor means preparing until the bank is %s",
  async (result) => {
    const { t, user, connection } = await connected();
    const actor = { expected_account_id: "auth_owner" };
    const page = { removed: [], modified: [], added: [], has_more: false, next_cursor: "" };
    const request = vi
      .fn()
      .mockResolvedValueOnce(Response.json(page))
      .mockResolvedValueOnce(
        result === "unsupported"
          ? Response.json({ error_code: "ITEM_NOT_SUPPORTED" }, { status: 400 })
          : Response.json({
              ...page,
              next_cursor: "usable",
              accounts: [{ account_id: "card", type: "credit", subtype: "credit card" }],
              added: [
                {
                  account_id: "card",
                  transaction_id: "first",
                  name: "Market",
                  date: "2026-12-14",
                  pending: false,
                  amount: 19.91,
                  iso_currency_code: "USD"
                }
              ]
            })
      )
      .mockResolvedValueOnce(Response.json({ request_id: "test-remove" }));
    vi.stubGlobal("fetch", request);
    const first = await user.action(api.purchaseConnections.refresh, actor);
    const preparing = await t.run((ctx) => ctx.db.get(connection));
    const second = await user.action(api.purchaseConnections.refresh, actor);
    expect(first).toEqual({ synced: 0 });
    expect(preparing?.sync_lease).toBeUndefined();
    expect(preparing?.cursor).toBeUndefined();
    expect(preparing?.last_synced_at).toBeUndefined();
    const after = await t.run((ctx) => ctx.db.get(connection));
    if (result === "ready") {
      expect(second).toEqual({ synced: 1 });
      expect(after).toMatchObject({ status: "active", cursor: "usable" });
      expect((await user.query(api.purchases.list, actor)).purchases).toMatchObject([
        { amount_minor: 1991 }
      ]);
    } else {
      expect(second).toEqual({ synced: 0 });
      expect(after).toMatchObject({ status: "disconnected", revocation_complete: true });
    }
  }
);

test("a previously stored empty cursor is not evidence of a working connection", async () => {
  const { t, user, connection } = await connected();
  await t.run((ctx) => ctx.db.patch(connection, { cursor: "", last_synced_at: 1 }));
  vi.stubGlobal(
    "fetch",
    vi
      .fn()
      .mockResolvedValueOnce(Response.json({ error_code: "ITEM_NOT_SUPPORTED" }, { status: 400 }))
      .mockResolvedValueOnce(Response.json({ request_id: "test-remove" }))
  );
  await user.action(api.purchaseConnections.refresh, { expected_account_id: "auth_owner" });
  expect((await t.run((ctx) => ctx.db.get(connection)))?.revocation_complete).toBe(true);
});

test.each(["ITEM_LOGIN_REQUIRED", "ITEM_NOT_SUPPORTED"])(
  "a late %s cannot prompt a disconnected user to sign in",
  async (code) => {
    const { t, owner, user, connection } = await connected();
    await t.run((ctx) => ctx.db.patch(connection, { cursor: "stable", last_synced_at: 1 }));
    vi.stubGlobal(
      "fetch",
      vi.fn(async () => {
        await t.mutation(mutation("beginDisconnect"), {
          owner_id: owner,
          connection_id: connection
        });
        return Response.json({ error_code: code }, { status: 400 });
      })
    );
    expect(
      await user.action(api.purchaseConnections.refresh, { expected_account_id: "auth_owner" })
    ).toEqual({ synced: 0 });
    expect(await t.run((ctx) => ctx.db.get(connection))).toMatchObject({
      status: "disconnected",
      cursor: "stable"
    });
  }
);

test.each([true, false])(
  "an unsupported new account stops importing and requests removal (confirmed=%s)",
  async (confirmed) => {
    const { t, user, connection } = await connected();
    const actor = { expected_account_id: "auth_owner" };
    const request = vi
      .fn()
      .mockResolvedValueOnce(
        Response.json(
          { error_code: "ITEM_NOT_SUPPORTED", error_message: "private" },
          { status: 400 }
        )
      )
      .mockResolvedValueOnce(
        confirmed
          ? Response.json({ request_id: "test-remove" })
          : Response.json({}, { status: 503 })
      )
      .mockResolvedValueOnce(Response.json({ request_id: "test-retry" }));
    vi.stubGlobal("fetch", request);
    expect(await user.action(api.purchaseConnections.refresh, actor)).toEqual({ synced: 0 });
    expect(request.mock.calls.map(([url]) => new URL(url).pathname)).toEqual([
      "/transactions/sync",
      "/item/remove"
    ]);
    const inbox = await user.query(api.purchases.list, actor);
    expect(inbox.connections).toMatchObject([
      { id: connection, status: "disconnected", disconnect_reason: "unsupported" }
    ]);
    expect(!!inbox.connections[0]?.revocation_pending).toBe(!confirmed);
    expect(JSON.stringify(inbox)).not.toContain("private");
    expect(inbox.purchases).toEqual([]);
    if (!confirmed)
      await user.action(api.purchaseConnections.disconnect, {
        ...actor,
        connection_id: connection
      });
    expect(await t.run((ctx) => ctx.db.query("purchase_connection_secrets").first())).toBeNull();
    expect((await user.query(api.purchases.list, actor)).connections).toMatchObject([
      { disconnect_reason: "unsupported" }
    ]);
  }
);

test("a missing Item during repair-link creation clears the stale reconnect action", async () => {
  const { t, user, connection } = await connected();
  await t.run((ctx) => ctx.db.patch(connection, { status: "reauth_required" }));
  vi.stubGlobal(
    "fetch",
    vi.fn(async () => Response.json({ error_code: "ITEM_NOT_FOUND" }, { status: 400 }))
  );
  await expect(
    user.action(api.purchaseConnections.createHostedLink, {
      expected_account_id: "auth_owner",
      connection_id: connection
    })
  ).rejects.toThrow();
  expect((await user.query(api.purchases.list, {})).connections).toMatchObject([
    { status: "disconnected", disconnect_reason: "revoked" }
  ]);
  expect(await t.run((ctx) => ctx.db.query("purchase_connection_secrets").first())).toBeNull();
});

test("completed bank removals leave retry capacity for failed and legacy revocations", async () => {
  const { t, owner, connection } = await connected();
  const removed = await t.run(async (ctx) => {
    const ids: Id<"purchase_connections">[] = [];
    for (let i = 0; i < 22; i++) {
      const id = await ctx.db.insert("purchase_connections", {
        owner_id: owner,
        item_id: "removed-" + i,
        environment: "sandbox",
        institution_name: "Bank",
        status: "disconnected",
        generation: 2,
        created_at: 1,
        updated_at: 1
      });
      ids.push(id);
    }
    return ids;
  });
  for (const id of removed) {
    expect(await t.mutation(mutation("getRevocation"), { connection_id: id })).toBeNull();
    await t.run((ctx) => ctx.db.patch(id, { updated_at: 1 }));
  }
  const work = await t.mutation(mutation("beginDisconnect"), {
    owner_id: owner,
    connection_id: connection
  });
  await t.run((ctx) => ctx.db.patch(connection, { updated_at: 2 }));
  const retry = () => t.query(query("backgroundWork"), {});
  expect((await retry()).revocations.map((row: { _id: string }) => row._id)).toEqual([connection]);
  await t.mutation(mutation("finishRevocation"), {
    connection_id: connection,
    access_token: "wrong"
  });
  expect((await retry()).revocations).toHaveLength(1);
  await t.mutation(mutation("finishRevocation"), {
    connection_id: connection,
    access_token: work.access_token
  });
  await t.run((ctx) => ctx.db.patch(connection, { updated_at: 2 }));
  expect((await retry()).revocations).toEqual([]);
  expect(await t.run((ctx) => ctx.db.query("purchase_connection_secrets").collect())).toEqual([]);
});

const purchase = {
  provider_transaction_id: "txn-one",
  provider_account_id: "acct",
  merchant: "Store",
  description: "Store",
  amount_minor: 1234,
  currency_code: "USD",
  date: "2026-11-17",
  pending: false
};

describe("purchase connection lifecycle", () => {
  test("rejects unauthenticated requests and stale expected accounts before provider calls", async () => {
    const { t, user } = await fixture();
    const fetch = vi.fn();
    vi.stubGlobal("fetch", fetch);
    await expect(
      t.action(action("createHostedLink"), { expected_account_id: "auth_owner" })
    ).rejects.toThrow();
    await expect(
      user.action(action("createHostedLink"), { expected_account_id: "auth_other" })
    ).rejects.toThrow(/account changed/);
    expect(fetch).not.toHaveBeenCalled();
  });

  test("reports missing setup without exposing credentials", async () => {
    const { user } = await fixture();
    vi.stubEnv("PLAID_ENV", "");
    await expect(
      user.action(action("createHostedLink"), { expected_account_id: "auth_owner" })
    ).rejects.toThrow(/PURCHASES_NOT_CONFIGURED/);
  });

  test.each([undefined, "  ", "default", " Default ", " PAYBACK_SANDBOX "])(
    "live sign-in cannot fall back to an unreviewed template (%s)",
    async (template) => {
      const { owner, user } = await fixture();
      configureLiveFixture(owner, template);
      const request = vi.fn();
      vi.stubGlobal("fetch", request);
      const actor = { expected_account_id: "auth_owner" };
      const inbox = await user.query(api.purchases.list, actor);
      expect(inbox.bank_configured).toBe(false);
      expect(inbox.bank_environment).toBeUndefined();
      await expect(user.action(api.purchaseConnections.createHostedLink, actor)).rejects.toThrow(
        /PURCHASES_NOT_CONFIGURED/
      );
      expect(request).not.toHaveBeenCalled();
    }
  );

  test("only the selected server account gets a live link and the same template must survive browser return", async () => {
    const { t, user, owner } = await fixture();
    const other = t.withIdentity({ subject: "auth_other", email: "other@test.com" });
    const actor = { expected_account_id: "auth_owner" };
    const request = vi.fn().mockImplementation(async () =>
      Response.json({
        hosted_link_url: "https://secure.plaid.com/link/fixture",
        link_token: "private-link",
        expiration: new Date(Date.now() + 1800_000).toISOString()
      })
    );
    vi.stubGlobal("fetch", request);
    configureLiveFixture(undefined, "payback_us");
    expect((await user.query(api.purchases.list, actor)).bank_configured).toBe(false);
    await expect(user.action(api.purchaseConnections.createHostedLink, actor)).rejects.toThrow(
      /PURCHASES_NOT_CONFIGURED/
    );
    vi.stubEnv("PLAID_PILOT_ACCOUNT_ID", "auth_owner");
    expect((await user.query(api.purchases.list, actor)).bank_configured).toBe(false);
    vi.stubEnv("PLAID_PILOT_ACCOUNT_ID", owner);
    expect((await other.query(api.purchases.list, {})).bank_configured).toBe(false);
    await expect(other.action(api.purchaseConnections.createHostedLink, actor)).rejects.toThrow(
      /account changed/
    );
    await expect(
      other.action(api.purchaseConnections.createHostedLink, {
        expected_account_id: "auth_other"
      })
    ).rejects.toThrow(/PURCHASES_NOT_CONFIGURED/);
    expect(request).not.toHaveBeenCalled();
    expect(await user.query(api.purchases.list, actor)).toMatchObject({
      bank_configured: true,
      bank_environment: "production"
    });
    await user.action(api.purchaseConnections.createHostedLink, actor);
    expect(JSON.parse(request.mock.calls[0]![1].body)).toMatchObject({
      link_customization_name: "payback_us",
      country_codes: ["US"],
      language: "en",
      products: ["transactions"]
    });
    vi.stubEnv("PLAID_LINK_CUSTOMIZATION_NAME", "changed_template");
    await user.action(api.purchaseConnections.refresh, actor);
    expect(request).toHaveBeenCalledTimes(1);
    expect(await t.run((ctx) => ctx.db.query("purchase_link_sessions").unique())).toMatchObject({
      completed: true,
      link_token: ""
    });
    expect(await t.run((ctx) => ctx.db.query("purchase_connections").first())).toBeNull();
  });

  test.each(["owner", "template", "lease"])(
    "a change of %s during a Hosted Link poll prevents exchange",
    async (change) => {
      const { t, user, owner } = await fixture();
      configureLiveFixture(owner, "payback_us");
      const session = await t.mutation(internal.purchaseConnectionStore.storeLinkSession, {
        owner_id: owner,
        environment: "production",
        link_customization_name: "payback_us",
        link_token: encryptProviderToken("link-fixture", owner + ":link"),
        expires_at: Date.now() + 60_000
      });
      const request = vi.fn(async () => {
        if (change === "owner") vi.stubEnv("PLAID_PILOT_ACCOUNT_ID", undefined);
        if (change === "template") vi.stubEnv("PLAID_LINK_CUSTOMIZATION_NAME", "other");
        if (change === "lease")
          await t.run((ctx) => ctx.db.patch(session, { lease: "another-poll" }));
        return Response.json({
          link_sessions: [{ results: { item_add_results: [{ public_token: "test-public" }] } }]
        });
      });
      vi.stubGlobal("fetch", request);
      expect(
        await user.action(api.purchaseConnections.refresh, { expected_account_id: "auth_owner" })
      ).toEqual({ synced: 0 });
      expect(request).toHaveBeenCalledTimes(1);
      expect(await t.run((ctx) => ctx.db.query("purchase_connection_secrets").first())).toBeNull();
      if (change !== "lease")
        expect((await t.run((ctx) => ctx.db.get(session)))?.completed).toBe(true);
    }
  );

  test("the hosted deadline rejects in-flight Sandbox Link and sync results", async () => {
    const deadline = Date.parse(acceptanceTarget.expiresAt);
    vi.useFakeTimers({ now: deadline - 1000 });
    try {
      vi.stubEnv("CONVEX_CLOUD_URL", acceptanceTarget.deploymentUrl);
      vi.stubEnv("PAYBACK_ACCEPTANCE_EXPIRES_AT", acceptanceTarget.expiresAt);
      const { t, owner, connection } = await connected();
      const session = await t.mutation(mutation("storeLinkSession"), {
        owner_id: owner,
        environment: "sandbox",
        link_token: "encrypted",
        expires_at: deadline + 60_000
      });
      const claim = { session_id: session, lease: "fixture" };
      const sync = { connection_id: connection, lease: "sync" };
      expect(await t.mutation(mutation("claimLinkSession"), claim)).not.toBeNull();
      expect(await t.mutation(mutation("claimSync"), sync)).not.toBeNull();
      vi.setSystemTime(deadline);
      expect(
        await t.mutation(mutation("applySyncChunk"), {
          ...sync,
          generation: 1,
          transactions: [purchase],
          removed: []
        })
      ).toBe(false);
      await expect(
        t.mutation(mutation("storeConnection"), {
          ...claim,
          item_id: "late-item",
          access_token: "encrypted",
          institution_name: "Test Bank"
        })
      ).rejects.toThrow(/expired/i);
      expect(await t.run((ctx) => ctx.db.query("imported_purchases").first())).toBeNull();
      expect(await t.run((ctx) => ctx.db.query("purchase_connections").collect())).toHaveLength(1);
    } finally {
      vi.useRealTimers();
    }
  });

  test("removing live access prevents a claimed link from committing and stops further imports, but still allows disconnect", async () => {
    const { t, user, owner, connection } = await connected();
    configureLiveFixture(owner, "payback_us");
    await t.run((ctx) => ctx.db.patch(connection, { environment: "production" }));
    const actor = { expected_account_id: "auth_owner" };
    const request = vi.fn().mockResolvedValue(Response.json({ request_id: "test-remove" }));
    vi.stubGlobal("fetch", request);
    const session = await t.mutation(mutation("storeLinkSession"), {
      owner_id: owner,
      environment: "production",
      link_token: "encrypted",
      expires_at: Date.now() + 60_000,
      link_customization_name: "payback_us"
    });
    const claim = { session_id: session, lease: "fixture" };
    expect(await t.mutation(mutation("claimLinkSession"), claim)).not.toBeNull();
    const sync = { connection_id: connection, lease: "sync" };
    expect(await t.mutation(mutation("claimSync"), sync)).not.toBeNull();
    vi.stubEnv("PLAID_PILOT_ACCOUNT_ID", undefined);
    await expect(
      t.mutation(mutation("storeConnection"), {
        ...claim,
        item_id: "new-item",
        access_token: "encrypted",
        institution_name: "Bank"
      })
    ).rejects.toThrow(/expired|changed/i);
    expect(
      await t.mutation(mutation("applySyncChunk"), {
        ...sync,
        generation: 1,
        transactions: [purchase],
        removed: []
      })
    ).toBe(false);
    await t.run((ctx) => ctx.db.patch(connection, { sync_lease_expires_at: 0 }));
    await user.action(api.purchaseConnections.refresh, actor);
    expect(request).not.toHaveBeenCalled();
    await user.action(api.purchaseConnections.disconnect, { ...actor, connection_id: connection });
    expect(request).toHaveBeenCalledTimes(1);
    expect(request.mock.calls[0]?.[0]).toBe("https://production.plaid.com/item/remove");
    expect(await t.run((ctx) => ctx.db.query("purchase_connection_secrets").first())).toBeNull();
  });

  test("a test-bank template blocks live authorization but not removal of an existing Item", async () => {
    const { t, user, owner, connection } = await connected();
    await t.run((ctx) => ctx.db.patch(connection, { environment: "production" }));
    configureLiveFixture(owner, "  payback_sandbox  ");
    const request = vi.fn().mockResolvedValue(Response.json({ request_id: "test-remove" }));
    vi.stubGlobal("fetch", request);
    const actor = { expected_account_id: "auth_owner" };
    expect((await user.query(api.purchases.list, actor)).bank_configured).toBe(false);
    await expect(user.action(api.purchaseConnections.createHostedLink, actor)).rejects.toThrow(
      /PURCHASES_NOT_CONFIGURED/
    );
    expect(request).not.toHaveBeenCalled();
    await user.action(api.purchaseConnections.disconnect, { ...actor, connection_id: connection });
    expect(request).toHaveBeenCalledTimes(1);
    expect(request.mock.calls[0]?.[0]).toBe("https://production.plaid.com/item/remove");
    expect((await t.run((ctx) => ctx.db.get(connection)))?.revocation_complete).toBe(true);
    vi.stubEnv("PLAID_LINK_CUSTOMIZATION_NAME", "separate_live_template");
    expect((await user.query(api.purchases.list, actor)).bank_configured).toBe(true);
  });

  test.each([
    ["active", { consented_use_cases: ["Invest your money", "Pay down debt"] }],
    ["active", { consented_use_cases: ["Track and manage your finances", "Invest your money"] }],
    ["active", { consented_data_scopes: ["contact_info"] }],
    ["reauth_required", { consented_use_cases: [] }],
    ["reauth_required", { consented_products: ["auth"] }]
  ] as const)(
    "a conflicting consent stops %s before any transaction request (%j)",
    async (status, consent) => {
      const { t, user, owner, connection } = await connected();
      configureLiveFixture(owner, "payback_us");
      const previous = status === "reauth_required" ? "previous" : undefined;
      await t.run((ctx) =>
        ctx.db.patch(connection, { environment: "production", status, cursor: previous })
      );
      const request = vi.fn(async (url: string) => {
        if (url.endsWith("/item/get"))
          return Response.json({ item: { item_id: "item-one", error: null, ...consent } });
        if (url.endsWith("/item/remove")) return Response.json({ request_id: "test-remove" });
        throw new Error("Transactions must not be requested");
      });
      vi.stubGlobal("fetch", request);
      const actor = { expected_account_id: "auth_owner" };
      expect(await user.action(api.purchaseConnections.refresh, actor)).toEqual({ synced: 0 });
      expect(request.mock.calls.map(([url]) => new URL(url).pathname)).toEqual([
        "/item/get",
        "/item/remove"
      ]);
      expect((await user.query(api.purchases.list, actor)).connections).toMatchObject([
        { id: connection, status: "disconnected", disconnect_reason: "consent" }
      ]);
      expect((await t.run((ctx) => ctx.db.get(connection)))?.cursor).toBe(previous);
      expect(await t.run((ctx) => ctx.db.query("purchase_connection_secrets").first())).toBeNull();
      expect(await t.run((ctx) => ctx.db.query("imported_purchases").first())).toBeNull();
    }
  );

  test.each(["disconnect", "pause"])(
    "a %s during the first consent check stops the request for bank transactions",
    async (operation) => {
      const { t, user, owner, connection } = await connected();
      configureLiveFixture(owner, "payback_us");
      await t.run((ctx) => ctx.db.patch(connection, { environment: "production" }));
      const request = vi.fn(async (url: string) => {
        if (!url.endsWith("/item/get")) throw new Error("Unexpected transaction request");
        if (operation === "disconnect")
          await t.mutation(mutation("beginDisconnect"), {
            owner_id: owner,
            connection_id: connection
          });
        else vi.stubEnv("PLAID_PILOT_ACCOUNT_ID", undefined);
        return Response.json({ item: { item_id: "item-one", error: null } });
      });
      vi.stubGlobal("fetch", request);
      expect(
        await user.action(api.purchaseConnections.refresh, { expected_account_id: "auth_owner" })
      ).toEqual({ synced: 0 });
      expect(request.mock.calls.map(([url]) => new URL(url).pathname)).toEqual(["/item/get"]);
    }
  );

  test("a failed consent readback preserves the connection and does not start a sync", async () => {
    const { t, user, owner, connection } = await connected();
    configureLiveFixture(owner, "payback_us");
    await t.run((ctx) => ctx.db.patch(connection, { environment: "production" }));
    const request = vi
      .fn()
      .mockResolvedValueOnce(Response.json({ item: { item_id: "other", error: null } }));
    vi.stubGlobal("fetch", request);
    await expect(
      user.action(api.purchaseConnections.refresh, { expected_account_id: "auth_owner" })
    ).rejects.toThrow();
    expect(request.mock.calls.map(([url]) => new URL(url).pathname)).toEqual(["/item/get"]);
    const bank = await t.run((ctx) => ctx.db.get(connection));
    expect(bank?.status).toBe("active");
    expect(bank?.sync_lease).toBeUndefined();
    expect(bank?.cursor).toBeUndefined();
    expect(
      await t.run((ctx) => ctx.db.query("purchase_connection_secrets").first())
    ).not.toBeNull();
  });

  test.each(["sandbox", "production"] as const)(
    "round trips a simulated %s Hosted Link through exchange and deduplicated incremental import",
    async (environment) => {
      configure();
      vi.stubEnv("PLAID_LINK_CUSTOMIZATION_NAME", undefined);
      const { t, owner, user } = await fixture();
      if (environment === "production") configureLiveFixture(owner, "payback_us");
      let exchanges = 0;
      let consentReads = 0;
      let link;
      vi.stubGlobal(
        "fetch",
        vi.fn(async (url: string, init: RequestInit) => {
          expect(new URL(url).origin).toBe(`https://${environment}.plaid.com`);
          if (url.endsWith("/link/token/create")) {
            link = JSON.parse(String(init.body));
            return Response.json({
              hosted_link_url: "https://secure.plaid.com/link/test",
              link_token: "link-private",
              expiration: new Date(Date.now() + 1800_000).toISOString()
            });
          }
          if (url.endsWith("/link/token/get"))
            return Response.json({
              link_sessions: [
                {
                  results: {
                    item_add_results: [
                      { public_token: "public-one", institution: { name: "Bank" } }
                    ]
                  }
                }
              ]
            });
          if (url.endsWith("/item/public_token/exchange")) {
            exchanges += 1;
            return Response.json({ item_id: "item-one", access_token: "access-private" });
          }
          if (url.endsWith("/item/get")) {
            consentReads += 1;
            return Response.json({
              item: {
                item_id: "item-one",
                error: null,
                consented_use_cases: ["Track and manage your finances"],
                consented_data_scopes: ["contact_info", "account_balance_info", "transactions"],
                consented_products: ["transactions"]
              }
            });
          }
          if (url.endsWith("/transactions/sync"))
            return Response.json({
              accounts: [{ account_id: "acct", type: "depository", subtype: "checking" }],
              added: [
                {
                  transaction_id: "txn-one",
                  account_id: "acct",
                  merchant_name: "Store",
                  name: "Store",
                  amount: 12.34,
                  iso_currency_code: "USD",
                  date: "2026-11-17",
                  pending: false
                }
              ],
              modified: [],
              removed: [],
              next_cursor: "cursor-one",
              has_more: false
            });
          throw new Error(`Unexpected endpoint ${url}`);
        })
      );
      expect(
        await user.action(action("createHostedLink"), { expected_account_id: "auth_owner" })
      ).toEqual({ url: "https://secure.plaid.com/link/test" });
      expect(link).toMatchObject({
        link_customization_name: environment === "sandbox" ? "payback_sandbox" : "payback_us",
        country_codes: ["US"],
        products: ["transactions"],
        account_filters: {
          depository: { account_subtypes: ["checking"] },
          credit: { account_subtypes: ["credit card"] }
        }
      });
      const session = await t.run((ctx) => ctx.db.query("purchase_link_sessions").first());
      expect(session?.link_token).not.toContain("link-private");
      expect(decryptProviderToken(session!.link_token, `${owner}:link`)).toBe("link-private");
      await user.action(action("refresh"), { expected_account_id: "auth_owner" });
      await user.action(action("refresh"), { expected_account_id: "auth_owner" });
      expect(exchanges).toBe(1);
      expect(consentReads).toBe(environment === "production" ? 1 : 0);
      const saved = await t.run((ctx) => ctx.db.query("imported_purchases").collect());
      expect(saved).toHaveLength(1);
      expect(saved[0]).toMatchObject({ amount_minor: 1234, revision: 1 });
      const secret = await t.run((ctx) => ctx.db.query("purchase_connection_secrets").first());
      expect(secret?.access_token).not.toContain("access-private");
    }
  );

  test("disconnect fences in-flight sync and is owner-scoped", async () => {
    const { t, user, other, owner, connection } = await connected();
    await t.mutation(mutation("claimSync"), { connection_id: connection, lease: "lease-one" });
    await expect(
      t.mutation(mutation("beginDisconnect"), { owner_id: other, connection_id: connection })
    ).rejects.toThrow(/not found/);
    vi.stubGlobal(
      "fetch",
      vi.fn(async () => Response.json({ request_id: "test-remove" }))
    );
    await user.action(action("disconnect"), {
      expected_account_id: "auth_owner",
      connection_id: connection
    });
    expect(
      await t.mutation(mutation("applySyncChunk"), {
        connection_id: connection,
        generation: 1,
        lease: "lease-one",
        transactions: [purchase],
        removed: []
      })
    ).toBe(false);
    expect(
      await t.mutation(mutation("finishSync"), {
        connection_id: connection,
        generation: 1,
        lease: "lease-one",
        cursor: "stale"
      })
    ).toBe(false);
    expect(
      await t.run((ctx) => ctx.db.query("purchase_connection_secrets").collect())
    ).toHaveLength(0);
    expect(await t.run((ctx) => ctx.db.query("imported_purchases").collect())).toHaveLength(0);
    expect((await t.run((ctx) => ctx.db.get(connection)))?.owner_id).toBe(owner);
  });

  test("no-op replay preserves revisions; source updates retain review state", async () => {
    const { t, connection } = await connected();
    const scope = { connection_id: connection, generation: 1, lease: "lease-one" };
    await t.mutation(mutation("claimSync"), { connection_id: connection, lease: "lease-one" });
    await t.mutation(mutation("applySyncChunk"), {
      ...scope,
      transactions: [purchase],
      removed: []
    });
    const saved = await t.run((ctx) => ctx.db.query("imported_purchases").first());
    await t.run((ctx) => ctx.db.patch(saved!._id, { review_status: "dismissed" }));
    await t.mutation(mutation("applySyncChunk"), {
      ...scope,
      transactions: [purchase],
      removed: []
    });
    expect((await t.run((ctx) => ctx.db.get(saved!._id)))?.revision).toBe(1);
    await t.mutation(mutation("applySyncChunk"), {
      ...scope,
      transactions: [{ ...purchase, amount_minor: 1250 }],
      removed: []
    });
    expect(await t.run((ctx) => ctx.db.get(saved!._id))).toMatchObject({
      revision: 2,
      amount_minor: 1250,
      review_status: "dismissed"
    });
  });

  test("posted rows replace pending predecessors without a second actionable purchase", async () => {
    const { t, connection } = await connected();
    const scope = { connection_id: connection, generation: 1, lease: "lease-one" };
    await t.mutation(mutation("claimSync"), { connection_id: connection, lease: "lease-one" });
    await t.mutation(mutation("applySyncChunk"), {
      ...scope,
      transactions: [{ ...purchase, pending: true }],
      removed: []
    });
    await t.mutation(mutation("applySyncChunk"), {
      ...scope,
      transactions: [
        { ...purchase, provider_transaction_id: "posted", pending_transaction_id: "txn-one" }
      ],
      removed: []
    });
    const rows = await t.run((ctx) => ctx.db.query("imported_purchases").collect());
    expect(rows.filter((row) => !row.removed)).toHaveLength(1);
    expect(rows.find((row) => row.provider_transaction_id === "txn-one")?.removed).toBe(true);
  });

  test("provider corrections clear exclusion metadata and invalidate old drafts", async () => {
    const { t, connection } = await connected();
    const scope = { connection_id: connection, generation: 1, lease: "lease-one" };
    await t.mutation(mutation("claimSync"), { connection_id: connection, lease: "lease-one" });
    await t.mutation(mutation("applySyncChunk"), {
      ...scope,
      transactions: [{ ...purchase, excluded_reason: "Transfer" }],
      removed: []
    });
    await t.mutation(mutation("applySyncChunk"), {
      ...scope,
      transactions: [purchase],
      removed: []
    });
    const saved = await t.run((ctx) => ctx.db.query("imported_purchases").first());
    expect(saved?.excluded_reason).toBeUndefined();
    expect(saved?.revision).toBe(2);
  });

  test("connection capacity is rechecked when pending sessions commit", async () => {
    const { t, owner } = await fixture();
    const sessions = await t.run(async (ctx) => {
      for (let i = 0; i < 19; i += 1)
        await ctx.db.insert("purchase_connections", {
          owner_id: owner,
          item_id: `old-${i}`,
          environment: "sandbox",
          institution_name: "Bank",
          status: "disconnected",
          generation: 1,
          created_at: i,
          updated_at: i
        });
      return await Promise.all(
        ["one", "two"].map((lease) =>
          ctx.db.insert("purchase_link_sessions", {
            owner_id: owner,
            link_token: "encrypted",
            environment: "sandbox",
            completed: false,
            lease,
            lease_expires_at: Date.now() + 60_000,
            created_at: 1,
            expires_at: Date.now() + 60_000
          })
        )
      );
    });
    await t.mutation(mutation("storeConnection"), {
      session_id: sessions[0],
      lease: "one",
      item_id: "new-one",
      access_token: "encrypted",
      institution_name: "Bank"
    });
    expect(
      (
        await t.run((ctx) =>
          ctx.db
            .query("purchase_connections")
            .withIndex("by_item", (q) => q.eq("item_id", "new-one"))
            .unique()
        )
      )?.created_at
    ).toBe(1);
    await expect(
      t.mutation(mutation("storeConnection"), {
        session_id: sessions[1],
        lease: "two",
        item_id: "new-two",
        access_token: "encrypted",
        institution_name: "Bank"
      })
    ).rejects.toThrow(/limit/);
    expect(await t.run((ctx) => ctx.db.query("purchase_connections").collect())).toHaveLength(20);
    await expect(
      t.mutation(mutation("storeLinkSession"), {
        owner_id: owner,
        environment: "sandbox",
        link_token: "encrypted",
        expires_at: Date.now() + 60_000
      })
    ).rejects.toThrow(/limit/);
  });

  test("scheduled polling rotates past abandoned sessions", async () => {
    const { t, owner } = await fixture();
    const sessions = await t.run(async (ctx) => {
      const ids: Id<"purchase_link_sessions">[] = [];
      for (let i = 0; i < 25; i += 1)
        ids.push(
          await ctx.db.insert("purchase_link_sessions", {
            owner_id: owner,
            link_token: "encrypted",
            environment: "sandbox",
            completed: false,
            created_at: i,
            expires_at: Date.now() + 60_000
          })
        );
      return ids;
    });
    const first = await t.query(query("backgroundWork"), {});
    expect(first.sessions).toHaveLength(20);
    for (const row of first.sessions) {
      await t.mutation(mutation("claimLinkSession"), { session_id: row._id, lease: "lease" });
      await t.mutation(mutation("releaseLinkSession"), { session_id: row._id, lease: "lease" });
    }
    const next = await t.query(query("backgroundWork"), {});
    expect(next.sessions.slice(0, 5).map((row) => row._id)).toEqual(sessions.slice(20));
  });

  test("five expired links receive a recovery poll and release capacity for a new link", async () => {
    configure();
    const { t, owner, user } = await fixture();
    await t.run(async (ctx) => {
      for (let index = 0; index < 5; index += 1)
        await ctx.db.insert("purchase_link_sessions", {
          owner_id: owner,
          link_token: encryptProviderToken(`link-${index}`, `${owner}:link`),
          environment: "sandbox",
          completed: false,
          created_at: Date.now() - 1800_000,
          expires_at: Date.now() - 1
        });
    });
    let recoveryPolls = 0;
    vi.stubGlobal(
      "fetch",
      vi.fn(async (url: string) => {
        if (url.endsWith("/link/token/get")) {
          recoveryPolls += 1;
          return Response.json({ link_sessions: [] });
        }
        return Response.json({
          hosted_link_url: "https://secure.plaid.com/link/new",
          link_token: "link-new",
          expiration: new Date(Date.now() + 1800_000).toISOString()
        });
      })
    );
    expect(
      await user.action(action("createHostedLink"), { expected_account_id: "auth_owner" })
    ).toEqual({ url: "https://secure.plaid.com/link/new" });
    expect(recoveryPolls).toBe(5);
    const sessions = await t.run((ctx) => ctx.db.query("purchase_link_sessions").collect());
    expect(sessions.filter((session) => !session.completed)).toHaveLength(1);
    expect(
      sessions.filter((session) => session.completed).every((session) => session.link_token === "")
    ).toBe(true);
  });
});

test("receipt-only refresh and background work do not require or poll a bank provider", async () => {
  const { t, owner, user } = await fixture();
  vi.stubEnv("PLAID_ENV", "");
  const receipt = await t.run((ctx) =>
    ctx.db.insert("purchase_connections", {
      owner_id: owner,
      item_id: "manual",
      source_kind: "receipt",
      environment: "sandbox",
      institution_name: "Receipts",
      status: "active",
      generation: 1,
      created_at: 1,
      updated_at: 1
    })
  );
  const fetch = vi.fn();
  vi.stubGlobal("fetch", fetch);
  expect(await user.action(action("refresh"), { expected_account_id: "auth_owner" })).toEqual({
    synced: 0
  });
  expect((await t.query(query("backgroundWork"), {})).connections).toEqual([]);
  await expect(
    user.action(action("disconnect"), { expected_account_id: "auth_owner", connection_id: receipt })
  ).rejects.toThrow("not found");
  expect(fetch).not.toHaveBeenCalled();
});

describe("Plaid reconnect", () => {
  test.each(["sandbox", "production"] as const)(
    "simulated %s update mode repairs the original Item and resumes from its existing cursor",
    async (environment) => {
      const { t, user, connection, owner } = await connected();
      if (environment === "production") configureLiveFixture(owner, "payback_us");
      else vi.stubEnv("PLAID_LINK_CUSTOMIZATION_NAME", "  alternate_sandbox  ");
      await t.run((ctx) =>
        ctx.db.patch(connection, { environment, status: "reauth_required", cursor: "already-read" })
      );
      const account = { expected_account_id: "auth_owner" };
      let repaired = false;
      const fetch = vi.fn(async (url: string, init: RequestInit) => {
        const payload = JSON.parse(String(init.body));
        expect(init.redirect).toBe("error");
        expect(new URL(url).origin).toBe(`https://${environment}.plaid.com`);
        expect(payload.access_token).toBe("access-one");
        if (url.endsWith("/link/token/create")) {
          expect(payload.link_customization_name).toBe(
            environment === "sandbox" ? "alternate_sandbox" : "payback_us"
          );
          expect(payload.products).toBeUndefined();
          expect(payload.transactions).toBeUndefined();
          expect(payload.account_filters).toBeUndefined();
          expect(payload.user.client_user_id).toBe(owner);
          return Response.json({
            hosted_link_url: "https://secure.plaid.com/link/repair",
            link_token: "updating",
            expiration: new Date(Date.now() + 1800_000).toISOString()
          });
        }
        if (url.endsWith("/item/get")) {
          return Response.json({
            item: {
              item_id: "item-one",
              error: repaired ? null : { error_code: "ITEM_LOGIN_REQUIRED" }
            }
          });
        }
        if (url.endsWith("/transactions/sync")) {
          expect(payload.cursor).toBe("already-read");
          return Response.json({
            accounts: [{ account_id: "acct", type: "depository", subtype: "checking" }],
            added: [
              {
                amount: 12.34,
                account_id: "acct",
                transaction_id: "txn-one",
                iso_currency_code: "USD",
                name: "Store",
                date: purchase.date,
                pending: false
              }
            ],
            modified: [],
            removed: [],
            next_cursor: "next",
            has_more: false
          });
        }
        throw new Error("Repair must not exchange a new Item.");
      });
      vi.stubGlobal("fetch", fetch);
      expect(
        await user.action(action("createHostedLink"), { ...account, connection_id: connection })
      ).toEqual({ url: "https://secure.plaid.com/link/repair" });
      expect(await t.run((ctx) => ctx.db.query("purchase_link_sessions").collect())).toHaveLength(
        0
      );
      expect(await user.action(action("refresh"), account)).toEqual({ synced: 0 });
      expect((await t.run((ctx) => ctx.db.get(connection)))?.status).toBe("reauth_required");
      repaired = true;
      expect(await user.action(action("refresh"), account)).toEqual({ synced: 1 });
      expect(await t.run((ctx) => ctx.db.query("purchase_connections").collect())).toMatchObject([
        { _id: connection, item_id: "item-one", status: "active", cursor: "next" }
      ]);
      expect(await t.run((ctx) => ctx.db.query("imported_purchases").collect())).toHaveLength(1);
      expect(fetch).toHaveBeenCalledTimes(4);
    }
  );

  test("active, foreign and disconnected connections cannot obtain a repair URL", async () => {
    const { t, user, connection } = await connected();
    const attempt = { expected_account_id: "auth_owner", connection_id: connection };
    const fetch = vi.fn();
    vi.stubGlobal("fetch", fetch);
    await expect(user.action(action("createHostedLink"), attempt)).rejects.toThrow();
    await t.run((ctx) => ctx.db.patch(connection, { status: "reauth_required" }));
    const other = t.withIdentity({ subject: "auth_other", email: "other@test.com" });
    await expect(
      other.action(action("createHostedLink"), { ...attempt, expected_account_id: "auth_other" })
    ).rejects.toThrow();
    await t.run((ctx) => ctx.db.patch(connection, { status: "disconnected" }));
    await expect(user.action(action("createHostedLink"), attempt)).rejects.toThrow();
    expect(fetch).not.toHaveBeenCalled();
  });

  test("a different Item cannot repair the selected bank and a disconnect wins over refresh", async () => {
    const { t, user, owner, connection } = await connected();
    await t.run((ctx) => ctx.db.patch(connection, { status: "reauth_required" }));
    const fetch = vi
      .fn()
      .mockResolvedValueOnce(Response.json({ item: { item_id: "unrelated", error: null } }))
      .mockImplementationOnce(async () => {
        await t.mutation(mutation("beginDisconnect"), {
          owner_id: owner,
          connection_id: connection
        });
        return Response.json({ item: { item_id: "item-one", error: null } });
      });
    vi.stubGlobal("fetch", fetch);
    const account = { expected_account_id: "auth_owner" };
    expect(await user.action(action("refresh"), account)).toEqual({ synced: 0 });
    expect((await t.run((ctx) => ctx.db.get(connection)))?.status).toBe("reauth_required");
    expect(await user.action(action("refresh"), account)).toEqual({ synced: 0 });
    expect((await t.run((ctx) => ctx.db.get(connection)))?.status).toBe("disconnected");
    expect(fetch).toHaveBeenCalledTimes(2);
  });
});
