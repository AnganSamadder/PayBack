import { afterEach, expect, test, vi } from "vitest";
import { exerciseSandbox, sandboxRequestAllowed } from "./helpers/plaidSandbox";

afterEach(() => {
  vi.unstubAllEnvs();
  vi.unstubAllGlobals();
});
test("the opt-in bank smoke can only send non-redirected requests to Plaid Sandbox", () => {
  const post = { method: "POST", redirect: "error" } as const;
  const sync = "https://sandbox.plaid.com/transactions/sync";
  expect(sandboxRequestAllowed(sync, post)).toBe(true);
  for (const url of [
    "https://production.plaid.com/transactions/sync",
    "https://sandbox.plaid.com.example.org/item/get",
    "http://sandbox.plaid.com/item/get",
    "https://sandbox.plaid.com/transfer/create",
    sync + "?extra=true"
  ]) {
    expect(sandboxRequestAllowed(url, post)).toBe(false);
  }
  expect(sandboxRequestAllowed(sync, { method: "POST" })).toBe(false);
});

function replay(breakSync = false) {
  const events: string[] = [];
  let expired = false;
  let linked = false;
  let polls = 0;
  const transport: typeof fetch = async (url, init) => {
    const path = new URL(String(url)).pathname;
    events.push(path);
    const body = JSON.parse(String(init?.body));
    const ok = (value: unknown) => Response.json(value);
    const error = () =>
      Response.json(
        {
          error_code: expired ? "ITEM_LOGIN_REQUIRED" : "UNAVAILABLE",
          error_message: "never-print-this-payload"
        },
        { status: 400 }
      );
    switch (path) {
      case "/link/token/create":
        return ok({
          link_token: "fixture-link",
          hosted_link_url: "https://secure.plaid.com/link/test",
          expiration: new Date(Date.now() + 30 * 60_000).toISOString()
        });
      case "/link/token/get":
        return ok({
          link_sessions: linked
            ? [{ results: { item_add_results: [{ public_token: "fixture-public" }] } }]
            : []
        });
      case "/sandbox/public_token/create":
        return ok({ public_token: "fixture-public" });
      case "/item/public_token/exchange":
        return ok({ item_id: "fixture-bank", access_token: "fixture-private" });
      case "/sandbox/item/reset_login":
        expired = true;
        return ok({ reset_login: true });
      case "/item/get":
        return ok({
          item: {
            item_id: "fixture-bank",
            error: expired ? { error_code: "ITEM_LOGIN_REQUIRED" } : null
          }
        });
      case "/transactions/sync": {
        if (breakSync || expired) return error();
        if (++polls === 1)
          return ok({ next_cursor: "", added: [], modified: [], removed: [], has_more: false });
        const first = !body.cursor;
        return ok({
          accounts: [{ account_id: "card", type: "credit", subtype: "credit card" }],
          next_cursor: "posted",
          added: first
            ? [
                {
                  transaction_id: "charge",
                  account_id: "card",
                  amount: 20.01,
                  iso_currency_code: "USD",
                  date: "2026-12-12",
                  name: "Sample Cafe",
                  pending: false
                }
              ]
            : [],
          modified: [],
          removed: [],
          has_more: false
        });
      }
      case "/item/remove":
        return ok({ request_id: "test-remove" });
      default:
        throw new Error("Unexpected request");
    }
  };
  const authorize = vi.fn(async (_url: string, step: string) => {
    if (step === "link") linked = true;
    if (step === "repair") expired = false;
  });
  return { events, transport, authorize };
}

test("a hosted run exchanges the browser result once and repairs the original Item", async () => {
  const { events, transport, authorize } = replay();
  const result = await exerciseSandbox(
    { clientId: "test-only", secret: "test-secret" },
    transport,
    0,
    authorize
  );
  expect(authorize.mock.calls.map(([, step]) => step)).toEqual(["link", "repair"]);
  expect(events).not.toContain("/sandbox/public_token/create");
  expect(events.filter((e) => e === "/item/public_token/exchange")).toHaveLength(1);
  expect(events.at(-1)).toBe("/item/remove");
  expect(result).toMatchObject({
    imported: 1,
    expenses: 1,
    repaired: true,
    cursorResumed: true,
    removed: true
  });
  expect(JSON.stringify(result)).not.toMatch(/fixture|test-secret|token/i);
});

test("an abandoned browser repair revokes the Item and hides private errors", async () => {
  const { events, transport, authorize } = replay();
  await expect(
    exerciseSandbox(
      { clientId: "test-only", secret: "test-secret" },
      transport,
      0,
      async (url, step) => {
        if (step === "repair") throw new Error("do-not-print");
        await authorize(url, step);
      }
    )
  ).rejects.toThrow(/^Sandbox failed at browser repair$/);
  expect(events.at(-1)).toBe("/item/remove");
});

test("offline replay covers an empty first sync, explicit confirmation, retry, expiry and removal", async () => {
  const { events, transport } = replay();
  const result = await exerciseSandbox(
    { clientId: "test-only", secret: "test-secret" },
    transport,
    0
  );
  expect(result).toMatchObject({ imported: 1, expenses: 1, removed: true, reauth: true });
  expect(events.filter((p) => p === "/item/remove")).toHaveLength(1);
  expect(events.filter((p) => p === "/link/token/create")).toHaveLength(2);
  expect(events).toContain("/link/token/get");
  expect(events).toContain("/item/get");
  expect(JSON.stringify(result)).not.toMatch(/fixture|test-secret|token/i);
});
test("a failed import must also remove the test Item and hide provider responses", async () => {
  const { events, transport } = replay(true);
  await expect(
    exerciseSandbox({ clientId: "test-only", secret: "test-secret" }, transport, 0)
  ).rejects.toThrow(/^Sandbox failed at transaction sync \(HTTP 400 UNAVAILABLE\)$/);
  expect(events.at(-1)).toBe("/item/remove");
});

test("report lost cleanup separately and restore the offline process", async () => {
  const { transport } = replay(true);
  const original = globalThis.fetch;
  const failRemoval: typeof fetch = async (url, init) =>
    String(url).endsWith("/item/remove")
      ? Response.json({ error_message: "private" }, { status: 503 })
      : transport(url, init);
  await expect(
    exerciseSandbox({ clientId: "test-only", secret: "test-secret" }, failRemoval, 0)
  ).rejects.toThrow(/Sandbox failed at transaction sync .*Could not confirm Item removal/);
  expect(globalThis.fetch).toBe(original);
});

test("an incomplete HTTP 200 does not drop the cleanup handle before a second removal attempt", async () => {
  const { transport } = replay();
  let attempts = 0;
  const incomplete: typeof fetch = async (url, init) => {
    if (String(url).endsWith("/item/remove") && ++attempts === 1) return Response.json({});
    return transport(url, init);
  };
  await expect(
    exerciseSandbox({ clientId: "test-only", secret: "test-secret" }, incomplete, 0)
  ).rejects.toThrow(/^Sandbox failed at disconnection$/);
  expect(attempts).toBe(2);
});

test.each([true, false])(
  "the temporary Item survives until confirmed removal (%s)",
  async (confirmed) => {
    const { transport } = replay();
    const checkpoint = { save: vi.fn(), clear: vi.fn() };
    const request: typeof fetch = async (url, init) => {
      if (String(url).endsWith("/transactions/sync"))
        expect(checkpoint.save).toHaveBeenCalledWith("fixture-private");
      if (!confirmed && String(url).endsWith("/item/remove"))
        return Response.json({}, { status: 503 });
      return transport(url, init);
    };
    const run = exerciseSandbox(
      { clientId: "test-only", secret: "test-secret" },
      request,
      0,
      undefined,
      checkpoint
    );
    if (confirmed) await run;
    else await expect(run).rejects.toThrow(/Could not confirm Item removal/);
    expect(checkpoint.save).toHaveBeenCalledTimes(1);
    expect(checkpoint.clear).toHaveBeenCalledTimes(confirmed ? 1 : 0);
    if (confirmed) expect(checkpoint.clear).toHaveBeenCalledWith("fixture-private");
  }
);

test("failure to save a recovery handle stops the run and revokes the new Item", async () => {
  const { transport, events } = replay();
  const checkpoint = {
    save: () => {
      throw new Error("private test detail");
    },
    clear: vi.fn()
  };
  await expect(
    exerciseSandbox(
      { clientId: "test-only", secret: "test-secret" },
      transport,
      0,
      undefined,
      checkpoint
    )
  ).rejects.toThrow(/^Sandbox failed at synthetic token exchange$/);
  expect(events).not.toContain("/transactions/sync");
  expect(events.at(-1)).toBe("/item/remove");
});
