import { randomBytes, randomUUID } from "node:crypto";
import { setTimeout as delay } from "node:timers/promises";
import { convexTest } from "convex-test";
import { vi } from "vitest";
import { api, internal } from "../../convex/_generated/api";
import {
  confirmedItemRemoval,
  encryptProviderToken,
  getPlaidConfig,
  plaidRequest,
  removePlaidItem,
  requiredString
} from "../../convex/purchaseProvider";
import schema from "../../convex/schema";
import { modules } from "../../convex/test.setup";
import type { SandboxCheckpoint } from "./plaidSandboxRecovery";

const endpoints = new Set(
  [
    "/link/token/create",
    "/link/token/get",
    "/sandbox/public_token/create",
    "/item/public_token/exchange",
    "/transactions/sync",
    "/sandbox/item/reset_login",
    "/item/get",
    "/item/remove"
  ].map((path) => "https://sandbox.plaid.com" + path)
);

export function sandboxRequestAllowed(url: string, init?: RequestInit) {
  return endpoints.has(url) && init?.method === "POST" && init.redirect === "error";
}

export async function sandboxRemovalConfirmed(response: Response) {
  const body = await response
    .clone()
    .json()
    .catch(() => null);
  return response.ok ? confirmedItemRemoval(body) : body?.error_code === "ITEM_NOT_FOUND";
}

// The live entry point supplies native fetch. CI supplies a closed replay with no network fallback.
export async function exerciseSandbox(
  credentials: { clientId: string; secret: string },
  transport: typeof fetch,
  waitMs: number,
  authorize?: (url: string, step: "link" | "repair") => Promise<void>,
  checkpoint?: SandboxCheckpoint
) {
  const t = convexTest(schema, modules);
  const account = { subject: "sandbox-owner", email: "owner@example.test" };
  const other = { subject: "sandbox-other", email: "other@example.test" };
  const actor = { expected_account_id: account.subject };
  const owner = t.withIdentity(account);
  const stranger = t.withIdentity(other);
  const ownerId = await t.run(async (ctx) => {
    for (const user of [other, account]) {
      await ctx.db.insert("accounts", {
        id: user.subject,
        email: user.email,
        display_name: "Tester",
        member_id: user.subject,
        created_at: 1
      });
    }
    await ctx.db.insert("account_friends", {
      account_email: account.email,
      member_id: "guest",
      name: "Guest",
      profile_avatar_color: "#000000",
      has_linked_account: false,
      link_state: "unlinked",
      status: "manual",
      updated_at: 1
    });
    return (await ctx.db
      .query("accounts")
      .withIndex("by_auth_id", (q) => q.eq("id", account.subject))
      .unique())!._id;
  });
  const actions = api.purchaseConnections;
  const storage = internal.purchaseConnectionStore;
  const refresh = () => owner.action(actions.refresh, actor);
  let step = "Sandbox configuration";
  let access: string | undefined;
  let resumeCursor: string | undefined;
  let cursorResumed = false;
  let rejected = false;
  let lastStatus: number | undefined;
  let lastCode: string | undefined;
  const safeFetch: typeof fetch = async (url, init) => {
    if (typeof url !== "string" || !sandboxRequestAllowed(url, init))
      throw new Error("Blocked non-Sandbox request");
    if (authorize && url.endsWith("/sandbox/public_token/create"))
      throw new Error("Hosted Link requires browser authorization");
    if (resumeCursor && url.endsWith("/transactions/sync") && !cursorResumed) {
      if (JSON.parse(String(init?.body)).cursor !== resumeCursor) throw new Error();
      cursorResumed = true;
    }
    const response = await transport(url, init);
    if (!response.ok) {
      lastStatus = response.status;
      const code = (
        await response
          .clone()
          .json()
          .catch(() => null)
      )?.error_code;
      if (typeof code === "string" && /^[A-Z_]{2,60}$/.test(code)) lastCode = code;
    }
    if (url.endsWith("/item/public_token/exchange") && response.ok) {
      access = requiredString((await response.clone().json()).access_token);
      checkpoint?.save(access);
    }
    if (access && url.endsWith("/item/remove") && (await sandboxRemovalConfirmed(response))) {
      checkpoint?.clear(access);
      access = undefined;
    }
    return response;
  };
  vi.stubGlobal("fetch", safeFetch);
  vi.stubEnv("PAYBACK_AUTH_ENV", "development");
  vi.stubEnv("PLAID_ENV", "sandbox");
  vi.stubEnv("PLAID_COMPLETION_REDIRECT_URI", undefined);
  vi.stubEnv("PLAID_CLIENT_ID", credentials.clientId);
  vi.stubEnv("PLAID_SANDBOX_SECRET", credentials.secret);
  vi.stubEnv("PURCHASE_TOKEN_ENCRYPTION_KEY", randomBytes(32).toString("base64"));
  try {
    const config = getPlaidConfig("sandbox");
    step = "Hosted Link creation";
    const pending = await owner.action(actions.createHostedLink, actor);
    step = "uncompleted Hosted Link";
    if ((await refresh()).synced !== 0) throw new Error();
    const session = await t.run((ctx) => ctx.db.query("purchase_link_sessions").unique());
    if (!session || session.completed || session.environment !== "sandbox") throw new Error();
    if (authorize) {
      step = "initial browser sign-in";
      await authorize(pending.url, "link");
      // The public refresh action must discover and exchange the finished session.
    } else {
      // Plaid's API shortcut skips the browser. Bind the resulting Item through the normal
      // encrypted storage mutation. No simulated public token or browser success is injected.
      step = "synthetic Item creation";
      const created = await plaidRequest(config, "/sandbox/public_token/create", {
        institution_id: "ins_109508",
        initial_products: ["transactions"],
        options: {
          override_username: "user_transactions_dynamic",
          transactions: { days_requested: 30 }
        }
      });
      step = "synthetic token exchange";
      const exchange = await plaidRequest(config, "/item/public_token/exchange", {
        public_token: requiredString(created.public_token)
      });
      access = requiredString(exchange.access_token);
      step = "private connection storage";
      const claim = { session_id: session._id, lease: randomUUID() };
      if (!(await t.mutation(storage.claimLinkSession, claim))) throw new Error();
      await t.mutation(storage.storeConnection, {
        ...claim,
        item_id: requiredString(exchange.item_id),
        institution_name: "First Platypus Bank",
        access_token: encryptProviderToken(access, ownerId + ":access")
      });
    }
    step = "transaction sync";
    const inbox = () => owner.query(api.purchases.list, actor);
    const posted = async () =>
      (await inbox()).purchases.find(
        (p) =>
          !p.pending &&
          !p.removed &&
          !p.excluded_reason &&
          p.review_status === "new" &&
          p.currency_code === "USD" &&
          p.amount_minor > 1
      );
    let purchase;
    for (let attempt = 0; attempt < 5; attempt++) {
      if (attempt) await delay(waitMs);
      await refresh();
      purchase = await posted();
      if (purchase) break;
    }
    const original = await t.run((ctx) => ctx.db.query("purchase_connections").unique());
    if (!purchase || !access || original?.status !== "active") throw new Error();
    const connection_id = original._id;
    step = "cursor replay and privacy";
    await refresh();
    const visible = await inbox();
    const unseen = await stranger.query(api.purchases.list, {});
    const rows = await t.run((ctx) => ctx.db.query("imported_purchases").collect());
    if (
      new Set(rows.map((r) => r.provider_transaction_id)).size !== rows.length ||
      visible.bank_environment !== "sandbox" ||
      visible.connections.length !== 1 ||
      unseen.purchases.length ||
      unseen.connections.length ||
      (await t.run((ctx) => ctx.db.query("expenses").first())) ||
      (await t.run((ctx) => ctx.db.query("groups").first()))
    )
      throw new Error();
    step = "explicit confirmation and retry";
    const cents = purchase.amount_minor;
    const participants = [account.subject, "guest"];
    const args = {
      ...actor,
      financial_contract_version: 2,
      currency_code: "USD",
      purchase_id: purchase.id,
      purchase_revision: purchase.revision,
      id: randomUUID(),
      group_id: randomUUID(),
      context_kind: "direct" as const,
      description: "Sandbox purchase",
      date: Date.parse(purchase.date),
      total_amount: cents / 100,
      paid_by_member_id: account.subject,
      involved_member_ids: participants,
      participant_member_ids: participants,
      is_settled: false,
      splits: participants.map((member_id, i) => ({
        id: randomUUID(),
        member_id,
        amount: Math.floor((cents + 1 - i) / 2) / 100,
        is_settled: false
      })),
      participants: participants.map((member_id, i) => ({
        member_id,
        name: i ? "Guest" : "Tester"
      }))
    };
    const saved = await owner.mutation(api.expenses.createV2, args);
    const retry = await owner.mutation(api.expenses.createV2, args);
    const linked = await owner.query(api.purchases.get, { ...actor, purchase_id: purchase.id });
    const expenses = await t.run((ctx) => ctx.db.query("expenses").collect());
    if (
      expenses.length !== 1 ||
      saved.expense._id !== retry.expense._id ||
      linked.expense_id !== args.id
    )
      throw new Error();
    step = "login reset";
    await plaidRequest(config, "/sandbox/item/reset_login", { access_token: access });
    try {
      await refresh();
    } catch {
      rejected = true;
    }
    if (!rejected || (await inbox()).connections[0]?.status !== "reauth_required")
      throw new Error();
    lastStatus = undefined;
    lastCode = undefined;
    step = "update link and cancelled return";
    const update = await owner.action(actions.createHostedLink, { ...actor, connection_id });
    if (
      (await refresh()).synced !== 0 ||
      (await inbox()).connections[0]?.status !== "reauth_required"
    )
      throw new Error();
    if (authorize) {
      step = "browser repair";
      resumeCursor = (await t.run((ctx) => ctx.db.get(connection_id)))?.cursor;
      await authorize(update.url, "repair");
      step = "repair verification";
      const sync = await refresh();
      const after = await t.run((ctx) => ctx.db.query("purchase_connections").unique());
      const restored = await t.run((ctx) => ctx.db.query("imported_purchases").collect());
      const source = await owner.query(api.purchases.get, { ...actor, purchase_id: purchase.id });
      if (
        sync.synced !== 1 ||
        after?._id !== connection_id ||
        after.item_id !== original.item_id ||
        after.status !== "active" ||
        !after.cursor ||
        !cursorResumed ||
        new Set(restored.map((row) => row.provider_transaction_id)).size !== restored.length ||
        source.expense_id !== args.id ||
        (await t.run((ctx) => ctx.db.query("expenses").collect())).length !== 1
      )
        throw new Error();
    }
    step = "disconnection";
    await owner.action(actions.disconnect, { ...actor, connection_id });
    const removed = await t.run(
      async (ctx) =>
        !!(await ctx.db.get(connection_id))?.revocation_complete &&
        !(await ctx.db.query("purchase_connection_secrets").first())
    );
    if (!removed || access !== undefined) throw new Error();
    return {
      imported: rows.length,
      expenses: expenses.length,
      removed,
      reauth: rejected,
      ...(authorize ? { repaired: true, sameItem: true, cursorResumed, privacy: true } : {})
    };
  } catch {
    const reason =
      "Sandbox failed at " +
      step +
      (lastStatus ? " (HTTP " + lastStatus + " " + (lastCode ?? "unknown") + ")" : "");
    try {
      if (access) await removePlaidItem(getPlaidConfig("sandbox"), access);
    } catch {
      throw new Error(
        reason + ". Could not confirm Item removal. Check Plaid Sandbox before retrying."
      );
    }
    throw new Error(reason);
  } finally {
    vi.unstubAllEnvs();
    vi.unstubAllGlobals();
  }
}
