import { spawnSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";

// Vitest runs under Node. Keep the Keychain read in the same Bun executable that
// saved the item. Use a private pipe, never stdout, argv or an environment value.
function localKeychain() {
  if (process.platform !== "darwin") return;
  const script = `
    import { writeSync } from "node:fs";
    const value = await Bun.secrets.get({
      service: "com.angansamadder.PayBack.PlaidSandbox",
      name: "local-development"
    });
    if (value) writeSync(3, value);
  `;
  const result = spawnSync(join(homedir(), ".bun/bin/bun"), ["--no-env-file", "-e", script], {
    cwd: "/",
    env: { HOME: homedir() },
    stdio: ["ignore", "ignore", "ignore", "pipe"],
    timeout: 10_000,
    encoding: "utf8"
  });
  if (result.status === 0) return result.output[3] || undefined;
}

function valid(value: unknown): value is string {
  return typeof value === "string" && /^[a-zA-Z0-9_-]{12,128}$/.test(value);
}

export function assertSandboxEnvironment(env: NodeJS.ProcessEnv) {
  if (
    env.PLAID_ENV !== "sandbox" ||
    env.PAYBACK_AUTH_ENV === "production" ||
    env.PLAID_PRODUCTION_SECRET ||
    env.CONVEX_DEPLOY_KEY ||
    env.CONVEX_CLOUD_URL ||
    env.CONVEX_DEPLOYMENT ||
    env.CONVEX_SELF_HOSTED_URL ||
    env.CONVEX_SELF_HOSTED_ADMIN_KEY
  )
    throw new Error(
      "Use PLAID_ENV=sandbox in a clean local shell without production or deployment settings."
    );
}

export function sandboxCredentials(
  env: NodeJS.ProcessEnv,
  lookup: () => string | undefined = localKeychain,
  read = (path: string) => readFileSync(path, "utf8")
) {
  assertSandboxEnvironment(env);
  const idFile = env.PLAID_CLIENT_ID_FILE;
  const secretFile = env.PLAID_SANDBOX_SECRET_FILE;
  try {
    if (idFile !== undefined || secretFile !== undefined) {
      if (idFile && secretFile) {
        const clientId = read(idFile).trim();
        const secret = read(secretFile).trim();
        if (valid(clientId) && valid(secret)) return { clientId, secret };
      }
    } else if (!env.CI) {
      const { clientId, secret } = JSON.parse(lookup() ?? "null");
      if (valid(clientId) && valid(secret)) return { clientId, secret };
    }
  } catch {
    // File paths, Keychain errors and JSON snippets can contain private values.
  }
  throw new Error(
    "Plaid Sandbox credentials unavailable. Use the local Mac Keychain or provide both private files via PLAID_CLIENT_ID_FILE and PLAID_SANDBOX_SECRET_FILE."
  );
}
