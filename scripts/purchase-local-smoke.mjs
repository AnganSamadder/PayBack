// Run with the local Convex binary and CLI installed. There is deliberately no
// remote URL option, retained database, shared login or Plaid credential here.
import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import { randomBytes } from "node:crypto";
import { once } from "node:events";
import { existsSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { isAbsolute, join } from "node:path";
import { setTimeout as delay } from "node:timers/promises";
import { exercisePurchaseSmoke } from "./fixtures/purchase-smoke.mjs";

const origin = "http://127.0.0.1:32761";
const binary = process.env.PAYBACK_CONVEX_BINARY;
const cliPath = process.env.PAYBACK_CONVEX_CLI;
assert(
  process.platform === "darwin" || process.platform === "linux",
  "Requires POSIX process groups"
);
assert(process.argv.length === 2, "Local smoke accepts no deployment arguments");
assert(
  existsSync("apps/backend/convex/schema.ts") && existsSync("convex.json"),
  "Run from the PayBack root"
);
assert(![".env", ".env.local"].some((f) => existsSync(f)), "Refusing default environment files");
assert(
  !Object.keys(process.env).some((k) => k.startsWith("CONVEX_") || k.startsWith("PLAID_")),
  "Refusing deployment and provider overrides"
);
assert(
  binary &&
    cliPath &&
    isAbsolute(binary) &&
    isAbsolute(cliPath) &&
    existsSync(binary) &&
    existsSync(cliPath),
  "Set PAYBACK_CONVEX_BINARY and PAYBACK_CONVEX_CLI to the local binary and CLI entry point."
);

process.umask(0o077);
const dir = mkdtempSync(join(tmpdir(), "payback-local-convex-"));
const env = {
  HOME: dir,
  TMPDIR: dir,
  PATH: process.env.PATH,
  CONVEX_DISABLE_TELEMETRY: "1",
  NO_COLOR: "1",
  CI: "1"
};
const instance = "payback-" + randomBytes(8).toString("hex");
const instanceArgs = [
  "--instance-name",
  instance,
  "--instance-secret",
  randomBytes(32).toString("hex")
];
let server;
const stop = () => {
  if (!server?.pid) return;
  // The local Node action executor may outlive the server. Both are started in
  // this process group, isolated from other developers and other test runners.
  try {
    process.kill(-server.pid, "SIGTERM");
  } catch (err) {
    if (err.code !== "ESRCH") throw err;
  }
};
try {
  const key = spawnSync(binary, ["keygen", "admin-key", ...instanceArgs], {
    cwd: dir,
    env,
    encoding: "utf8",
    stdio: ["ignore", "pipe", "ignore"]
  });
  assert(key.status === 0 && key.stdout.trim(), "Could not initialize the test instance");
  server = spawn(
    binary,
    [
      "--interface",
      "127.0.0.1",
      "--port",
      "32761",
      "--site-proxy-port",
      "32762",
      "--convex-origin",
      origin,
      "--convex-site",
      "http://127.0.0.1:32762",
      "--disable-beacon",
      ...instanceArgs
    ],
    { cwd: dir, env, stdio: "ignore", detached: true }
  );
  await once(server, "spawn");
  process.once("SIGTERM", stop);
  process.once("SIGINT", stop);
  let ready = false;
  for (let n = 0; n < 100 && server.exitCode === null && !server.signalCode; n++) {
    const status = await fetch(origin + "/instance_name", {
      redirect: "error",
      signal: AbortSignal.timeout(500)
    }).catch(() => null);
    if (status) {
      assert(
        status.ok && (await status.text()).trim() === instance,
        "Refusing to use an existing server"
      );
      ready = true;
      break;
    }
    await delay(100);
  }
  assert(ready, "Could not start the loopback server");
  console.log("Verified fresh disposable server", origin);

  function cli(command, args) {
    assert(server.exitCode === null && !server.signalCode, "Local server stopped");
    const result = spawnSync(process.execPath, [cliPath, command, ...args], {
      env: {
        ...env,
        CONVEX_SELF_HOSTED_URL: origin,
        CONVEX_SELF_HOSTED_ADMIN_KEY: key.stdout.trim()
      },
      encoding: "utf8",
      timeout: 60000,
      maxBuffer: 4 * 1024 * 1024,
      stdio: ["ignore", "pipe", "pipe"]
    });
    if (result.status !== 0) {
      if (result.stderr?.includes("PURCHASES_NOT_CONFIGURED"))
        throw new Error("PURCHASES_NOT_CONFIGURED");
      const fn = args.find((a) => /^[a-zA-Z]+:[a-zA-Z0-9]+$/.test(a));
      throw new Error(
        `Local Convex ${command} ${fn ?? ""} failed. Check the CLI version and backend typecheck.`
      );
    }
    if (command === "env") return;
    return result.stdout.trim() ? JSON.parse(result.stdout) : null;
  }
  cli("env", ["set", "PAYBACK_AUTH_ENV", "convex-smoke"]);
  assert.equal(
    cli("run", ["--push", "--codegen", "disable", "users:isAuthenticated", "{}"]),
    false
  );
  const spec = cli("function-spec", []);
  assert.equal(spec.url, origin);
  for (const name of [
    "purchases.js:createReceipt",
    "purchaseConnections.js:createHostedLink",
    "expenses.js:createV2"
  ]) {
    assert(
      spec.functions.some((f) => f.identifier === name && f.visibility.kind === "public"),
      name
    );
  }
  console.log("Verified current local functions", spec.functions.length);
  const { run, owner, stranger, ownerId, inbox } = await exercisePurchaseSmoke(cli);
  assert.equal(inbox.bank_configured, false);
  assert.equal(inbox.bank_environment, undefined);
  assert.throws(
    () =>
      cli("run", [
        "--identity",
        JSON.stringify(owner),
        "purchaseConnections:createHostedLink",
        JSON.stringify({ expected_account_id: owner.subject })
      ]),
    /PURCHASES_NOT_CONFIGURED/
  );
  assert.equal(
    cli("run", [
      "--inline-query",
      '!(await ctx.db.query("purchase_link_sessions").first()) && !(await ctx.db.query("purchase_connection_secrets").first())'
    ]),
    true
  );
  console.log(
    "Unconfigured bank linking rejected the request without creating a session or credential."
  );

  // Exercise the real transaction boundaries with nonfunctional placeholders.
  // No provider values enter this server. This portion never runs on a hosted deployment.
  const store = (method, args) => run(null, "purchaseConnectionStore:" + method, args);
  const session_id = store("storeLinkSession", {
    owner_id: ownerId,
    environment: "sandbox",
    link_token: "synthetic-placeholder",
    link_customization_name: "payback_sandbox",
    expires_at: Date.now() + 120_000
  });
  const claim = { session_id, lease: "test-link" };
  assert.equal(store("claimLinkSession", claim).owner_id, ownerId);
  assert.equal(
    store("claimLinkSession", { ...claim, lease: "stale", before_exchange: true }),
    null
  );
  assert.equal(store("claimLinkSession", { ...claim, before_exchange: true }).owner_id, ownerId);
  const connection_id = store("storeConnection", {
    ...claim,
    item_id: "synthetic-item",
    access_token: "synthetic-placeholder",
    institution_name: "Synthetic test institution"
  });
  const sync = { connection_id, lease: "test-sync" };
  const { generation } = store("claimSync", sync).connection;
  const scope = { ...sync, generation };
  const chunk = {
    ...scope,
    removed: [],
    transactions: [
      {
        provider_transaction_id: "fixture-transaction",
        provider_account_id: "fixture-account",
        merchant: "Synthetic bookshop",
        description: "Synthetic purchase",
        amount_minor: 1621,
        currency_code: "USD",
        date: "2026-12-12",
        pending: false
      }
    ]
  };
  for (let replay = 0; replay < 2; replay++) assert.equal(store("applySyncChunk", chunk), true);
  const bankRows = (actor) =>
    run(actor, "purchases:list").purchases.filter((p) => p.connection_id === connection_id);
  const rows = bankRows(owner);
  assert.equal(rows.length, 1);
  assert.equal(rows[0].amount_minor, 1621);
  assert.equal(rows[0].review_status, "new");
  assert.equal(rows[0].revision, 1);
  assert.deepEqual(bankRows(stranger), []);
  assert.equal(store("finishSync", { ...scope, disconnect_reason: "revoked" }), true);
  assert.equal(store("applySyncChunk", chunk), false);
  const after = run(owner, "purchases:list");
  assert.equal(after.connections[0].status, "disconnected");
  assert.equal(after.connections[0].disconnect_reason, "revoked");
  assert.equal(after.purchases.length, 2);
  assert.equal(
    cli("run", [
      "--inline-query",
      '!(await ctx.db.query("purchase_connection_secrets").first()) && (await ctx.db.query("expenses").take(2)).length === 1'
    ]),
    true
  );
  console.log(
    "Synthetic bank fixture replayed once, stayed private, stopped stale writes after revocation and created no debt."
  );
} finally {
  process.removeListener("SIGINT", stop);
  process.removeListener("SIGTERM", stop);
  const running = server?.pid && server.exitCode === null && server.signalCode === null;
  const exit = running ? once(server, "exit") : undefined;
  stop();
  await exit;
  rmSync(dir, { recursive: true, force: true });
  console.log("Removed disposable local database.");
}
