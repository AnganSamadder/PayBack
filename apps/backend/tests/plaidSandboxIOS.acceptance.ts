import { randomBytes } from "node:crypto";
import { existsSync, mkdtempSync, unlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import { convexTest } from "convex-test";
import { makeFunctionReference } from "convex/server";
import { test, vi } from "vitest";
import { api } from "../convex/_generated/api";
import {
  getPlaidConfig,
  plaidRequest,
  removePlaidItem,
  requiredString
} from "../convex/purchaseProvider";
import schema from "../convex/schema";
import { modules } from "../convex/test.setup";
import { sandboxRemovalConfirmed, sandboxRequestAllowed } from "./helpers/plaidSandbox";
import { sandboxCredentials } from "./helpers/plaidSandboxCredentials";
import { sandboxCheckpoint } from "./helpers/plaidSandboxRecovery";
import { simulatorSession } from "./helpers/plaidSandboxIOS";

// Manual, opt-in acceptance only. No API-created Item, automatic sign-in or saved identity.
test("PayBack on iOS Simulator with Plaid Hosted Link", async () => {
  if (process.env.PLAID_SANDBOX_MODE !== "ios" || process.env.CI) throw new Error("Local iOS only");
  const credentials = sandboxCredentials(process.env);
  const checkpoint = sandboxCheckpoint(process.env);
  const t = convexTest(schema, modules);
  const account = { subject: "purchase-fixture", email: "fixture@example.test" };
  const other = { subject: "another-user", email: "other@example.test" };
  const owner = t.withIdentity(account);
  const stranger = t.withIdentity(other);
  const member = (n: number) => "00000000-0000-4000-8000-00000000000" + n;
  await t.run(async (ctx) => {
    for (const user of [account, other]) {
      await ctx.db.insert("accounts", {
        id: user.subject,
        email: user.email,
        display_name: "You",
        member_id: member(user === account ? 1 : 4),
        created_at: 1
      });
    }
    for (const [index, name] of ["Alex", "Maya"].entries()) {
      await ctx.db.insert("account_friends", {
        account_email: account.email,
        member_id: member(index + 2),
        name,
        profile_avatar_color: "#000000",
        has_linked_account: false,
        link_state: "unlinked",
        status: "manual",
        updated_at: 1
      });
    }
  });

  const dir = mkdtempSync(join(tmpdir(), "payback-simulator-"));
  const file = join(dir, "PayBackSandbox.json");
  const reset = join(dir, "reset-login");
  const stop = join(dir, "finish");
  const request = fetch;
  let access: string | undefined;
  let cursor: string | undefined;
  let resumed = false;
  let removed = false;
  let firstItem: string | undefined;
  let firstConnection: string | undefined;
  let repaired = false;
  let singleAccount = true;
  let sawPrivateImport = false;
  let verifiedRetry = false;
  let reachedReauth = false;
  let lastCount = 0;
  const sandbox: typeof fetch = async (url, init) => {
    if (
      typeof url !== "string" ||
      !sandboxRequestAllowed(url, init) ||
      url.endsWith("/sandbox/public_token/create") ||
      (url.endsWith("/item/public_token/exchange") && access)
    )
      throw new Error("Blocked request");
    if (url.endsWith("/transactions/sync") && cursor && reachedReauth && !resumed) {
      if (JSON.parse(String(init?.body)).cursor !== cursor) throw new Error("Cursor changed");
      resumed = true;
    }
    const result = await request(url, init);
    if (result.ok && url.endsWith("/item/public_token/exchange")) {
      access = requiredString((await result.clone().json()).access_token);
      checkpoint?.save(access);
    }
    if (access && url.endsWith("/item/remove") && (await sandboxRemovalConfirmed(result))) {
      checkpoint?.clear(access);
      access = undefined;
    }
    return result;
  };
  vi.stubGlobal("fetch", sandbox);
  vi.stubEnv("PAYBACK_AUTH_ENV", "development");
  vi.stubEnv("PLAID_COMPLETION_REDIRECT_URI", undefined);
  vi.stubEnv("PLAID_CLIENT_ID", credentials.clientId);
  vi.stubEnv("PLAID_SANDBOX_SECRET", credentials.secret);
  vi.stubEnv("PURCHASE_TOKEN_ENCRYPTION_KEY", randomBytes(32).toString("base64"));

  async function inspect() {
    const unseen = await stranger.query(api.purchases.list, {});
    const { bank, rows, expenses, groups, token } = await t.run(async (ctx) => ({
      bank: await ctx.db.query("purchase_connections").unique(),
      rows: await ctx.db.query("imported_purchases").collect(),
      expenses: await ctx.db.query("expenses").collect(),
      groups: await ctx.db.query("groups").collect(),
      token: !!(await ctx.db.query("purchase_connection_secrets").first())
    }));
    firstItem ??= bank?.item_id;
    firstConnection ??= bank?._id;
    lastCount = rows.length;
    const accounts = new Set(rows.map((r) => r.provider_account_id)).size;
    if (
      unseen.connections.length ||
      unseen.purchases.length ||
      bank?.item_id !== firstItem ||
      bank?._id !== firstConnection ||
      new Set(rows.map((r) => r.provider_transaction_id)).size !== rows.length
    )
      throw new Error("Check isolation, connection and duplicates");
    if (accounts > 1) singleAccount = false;
    if (rows.length && !expenses.length && !groups.length) sawPrivateImport = true;
    if (bank?.status === "reauth_required") reachedReauth = true;
    if (resumed && bank?.status === "active" && bank.cursor && expenses.length === 1)
      repaired = true;
    if (bank?.revocation_complete && !token && !access) removed = true;
    console.info("Simulator readback", {
      state: bank?.status ?? "empty",
      accounts,
      rows: rows.length,
      expenses: expenses.length,
      groups: groups.length,
      otherUserRows: unseen.purchases.length,
      resumed,
      repaired,
      removed
    });
  }

  const config = getPlaidConfig("sandbox");
  const session = await simulatorSession(async (name, args) => {
    if (name === "purchaseConnections:refresh" && access && existsSync(reset)) {
      unlinkSync(reset);
      cursor = await t.run(
        async (ctx) => (await ctx.db.query("purchase_connections").unique())?.cursor
      );
      await plaidRequest(config, "/sandbox/item/reset_login", { access_token: access });
    }
    if (name.startsWith("purchaseConnections:")) {
      const result = await owner.action(makeFunctionReference<"action">(name), args);
      if (name === "purchaseConnections:disconnect") await inspect();
      return result;
    }
    if (name === "expenses:createV2") {
      const save = () => owner.mutation(makeFunctionReference<"mutation">(name), args);
      const result = await save();
      const again = await save();
      verifiedRetry =
        result.expense._id === again.expense._id &&
        (await t.run(
          async (ctx) =>
            (await ctx.db.query("expenses").collect()).length === 1 &&
            (await ctx.db.query("imported_purchases").collect()).some(
              (p) => p.expense_ref === result.expense._id
            )
        ));
      return result;
    }
    const result = await owner.query(makeFunctionReference<"query">(name), args);
    if (name === "purchases:list") await inspect();
    return result;
  });
  try {
    writeFileSync(file, JSON.stringify(session.config), { mode: 0o600, flag: "wx" });
    console.info("Install the Simulator test resource from", file);
    const until = Date.now() + 45 * 60_000;
    while (!existsSync(stop) && Date.now() < until) await delay(1000);
    console.info("iOS Sandbox result", {
      lastCount,
      sawPrivateImport,
      verifiedRetry,
      reachedReauth,
      singleAccount,
      resumed,
      repaired,
      removed
    });
    if (!sawPrivateImport || !singleAccount || !verifiedRetry || !repaired || !removed)
      throw new Error("Incomplete iOS flow");
  } finally {
    await session.close();
    if (existsSync(file)) unlinkSync(file);
    try {
      if (access) await removePlaidItem(config, access);
    } finally {
      vi.unstubAllGlobals();
      vi.unstubAllEnvs();
    }
  }
}, 2_770_000);
