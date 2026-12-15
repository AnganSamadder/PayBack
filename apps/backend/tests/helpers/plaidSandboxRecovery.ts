import { spawnSync } from "node:child_process";
import { randomUUID } from "node:crypto";
import { homedir } from "node:os";
import { join } from "node:path";
import { removePlaidItem } from "../../convex/purchaseProvider";
import { assertSandboxEnvironment } from "./plaidSandboxCredentials";

export type SandboxCheckpoint = { save(token: string): void; clear(token: string): void };

// This service has only disposable Sandbox Items. The reusable developer pair
// lives in a different service and is never changed by this helper.
function keychain(operation: "save" | "read" | "clear", id: string, token?: string) {
  const script = `
    import { readFileSync, writeSync } from "node:fs";
    const { operation, id, token } = JSON.parse(readFileSync(0, "utf8"));
    const ref = { service: "com.angansamadder.PayBack.PlaidSandbox.PendingTestItem", name: "test-" + id };
    const old = await Bun.secrets.get(ref);
    if (operation === "read") {
      if (old) writeSync(3, old);
    } else if (operation === "save") {
      if (old != null) process.exit(1);
      await Bun.secrets.set({ ...ref, value: token });
      if (await Bun.secrets.get(ref) !== token) process.exit(1);
    } else if (operation === "clear" && old != null) {
      if (old !== token) process.exit(1);
      await Bun.secrets.delete(ref);
      if (await Bun.secrets.get(ref) != null) process.exit(1);
    }
  `;
  const result = spawnSync(join(homedir(), ".bun/bin/bun"), ["--no-env-file", "-e", script], {
    cwd: "/",
    env: { HOME: homedir() },
    encoding: "utf8",
    timeout: 10_000,
    stdio: ["pipe", "ignore", "ignore", "pipe"],
    input: JSON.stringify({ operation, id, token })
  });
  if (result.status !== 0) throw new Error("Unable to verify the Sandbox recovery entry.");
  return result.output[3] || undefined;
}

const macKeychain = process.platform === "darwin" ? keychain : undefined;

function localRun(env: NodeJS.ProcessEnv) {
  assertSandboxEnvironment(env);
  return (
    !env.CI && env.PLAID_CLIENT_ID_FILE === undefined && env.PLAID_SANDBOX_SECRET_FILE === undefined
  );
}

const sandboxToken = /^access-sandbox-[a-zA-Z0-9-]{12,160}$/;

export function sandboxCheckpoint(
  env: NodeJS.ProcessEnv,
  store = macKeychain
): SandboxCheckpoint | undefined {
  if (!localRun(env) || !store) return;
  const id = randomUUID();
  return {
    save(token) {
      if (!sandboxToken.test(token)) throw new Error("Expected a Sandbox Item.");
      console.info("Local Sandbox cleanup ID", id);
      store("save", id, token);
    },
    clear(token) {
      store("clear", id, token);
      console.info("Cleared temporary Sandbox recovery entry.");
    }
  };
}

// Recovery is an explicit operation for one interrupted run. Never scan for or
// remove another active test's Item when a new test starts.
export async function recoverSandboxItem(
  env: NodeJS.ProcessEnv,
  credentials: { clientId: string; secret: string },
  store = macKeychain
) {
  const id = env.PAYBACK_SANDBOX_CLEANUP_ID;
  if (
    !localRun(env) ||
    !store ||
    env.PLAID_SANDBOX_MODE !== "cleanup" ||
    !id ||
    !/^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$/.test(id)
  )
    throw new Error("Use the local Sandbox cleanup ID from the interrupted run.");
  const token = store("read", id);
  if (!token || !sandboxToken.test(token)) throw new Error("No pending Sandbox Item for this run.");
  await removePlaidItem(
    { clientId: credentials.clientId, secret: credentials.secret, environment: "sandbox" },
    token
  );
  store("clear", id, token);
}
