// Run only on the disposable PayBack deployment named in the acceptance manifest.
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { existsSync, readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

const root = fileURLToPath(new URL("../", import.meta.url));
const target = JSON.parse(
  readFileSync(new URL("../config/PurchaseAcceptanceTarget.json", import.meta.url))
);
assert.equal(target.projectId, 1494012);
assert.equal(target.reference, "angan:payback-13abc:dev/connected-purchases-acceptance");
assert(Number.isSafeInteger(target.deploymentId) && target.deploymentId > 0);
assert.equal(process.argv.length, 2, "Acceptance smoke accepts no deployment arguments");
function checkExpiry() {
  assert(
    /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$/.test(target.expiresAt) &&
      Date.parse(target.expiresAt) > Date.now() &&
      new Date(target.expiresAt).toISOString().replace(".000Z", "Z") === target.expiresAt,
    "Purchase acceptance requires an unexpired, independently verified development deployment"
  );
}
checkExpiry();
assert(
  !["https://tacit-marmot-746.convex.cloud", "https://flippant-bobcat-304.convex.cloud"].includes(
    target.deploymentUrl
  )
);
assert(
  !Object.keys(process.env).some(
    (key) => /^(CONVEX_|PLAID_)/.test(key) || key === "PURCHASE_TOKEN_ENCRYPTION_KEY"
  ),
  "Use a shell without Convex or bank provider overrides"
);
assert(
  ![".env", ".env.local"].some((name) => existsSync(root + name)),
  "Run from the isolated acceptance worktree without a default environment file"
);

const pinned = new URL(target.deploymentUrl);
assert.match(pinned.origin, /^https:\/\/[a-z0-9-]+\.convex\.cloud$/);
assert.equal(target.deploymentUrl, pinned.origin);
const deploymentName = pinned.hostname.split(".")[0];

function cli(command, args, deployment = deploymentName) {
  checkExpiry();
  const result = spawnSync(
    "npm",
    [
      "exec",
      "--yes",
      "--package=convex@1.51.0",
      "--",
      "convex",
      command,
      "--deployment",
      deployment,
      ...args
    ],
    {
      cwd: root,
      encoding: "utf8",
      timeout: 60000,
      maxBuffer: 4 * 1024 * 1024,
      stdio: ["ignore", "pipe", "pipe"]
    }
  );
  if (result.status !== 0) {
    // Never echo the command, identities or raw response on an error.
    for (const code of [
      "PURCHASES_NOT_CONFIGURED",
      "Purchase not found",
      "Authenticated account changed"
    ]) {
      if (result.stderr?.includes(code)) throw new Error(code);
    }
    throw new Error(`Convex ${command} failed. Check CLI login, target and deployment status.`);
  }
  const output = result.stdout.trim();
  if (command === "env") return output.split(/\r?\n/).sort();
  return output ? JSON.parse(output) : null;
}
const spec = cli("function-spec", [], target.reference);
assert.equal(spec.url, target.deploymentUrl);
assert(
  spec.functions.some(
    (f) => f.identifier === "purchases.js:createReceipt" && f.visibility.kind === "public"
  )
);

// The receipt-only run must never create a provider session. This also stops
// a stale manifest before the first write if the named target was replaced.
assert.deepEqual(
  cli("env", ["list", "--names-only"]),
  ["PAYBACK_ACCEPTANCE_EXPIRES_AT", "PAYBACK_AUTH_ENV"],
  "Unexpected deployment settings. Use an isolated CLI-only deployment."
);
assert.equal(
  cli("run", [
    "--inline-query",
    `return process.env.CONVEX_CLOUD_URL === ${JSON.stringify(target.deploymentUrl)} &&
     process.env.PAYBACK_ACCEPTANCE_EXPIRES_AT === ${JSON.stringify(target.expiresAt)} &&
     process.env.PAYBACK_AUTH_ENV === "convex-smoke";`
  ]),
  true,
  "Server target or deadline mismatch"
);
const { exercisePurchaseSmoke } = await import("./fixtures/purchase-smoke.mjs");
const { run, owner, stranger, inbox } = await exercisePurchaseSmoke(cli);
assert.equal(inbox.bank_configured, false);
assert.throws(
  () => run(stranger, "purchases:get", { purchase_id: inbox.purchases[0].id }),
  /Purchase not found/
);
assert.throws(
  () => run(stranger, "purchases:list", { expected_account_id: owner.subject }),
  /Authenticated account changed/
);
assert.throws(
  () => run(owner, "purchaseConnections:createHostedLink", { expected_account_id: owner.subject }),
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
  "Cross-account reads and unconfigured bank linking denied. No Link session or token stored."
);
