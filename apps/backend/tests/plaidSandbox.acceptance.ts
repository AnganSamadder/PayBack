import { test } from "vitest";
import { exerciseSandbox } from "./helpers/plaidSandbox";
import { authorizeInBrowser } from "./helpers/plaidSandboxBrowser";
import { sandboxCredentials } from "./helpers/plaidSandboxCredentials";
import { recoverSandboxItem, sandboxCheckpoint } from "./helpers/plaidSandboxRecovery";

const mode = process.env.PLAID_SANDBOX_MODE ?? "api";
test(
  "Plaid Sandbox with a disposable local PayBack database",
  async () => {
    if (mode !== "hosted" && mode !== "api" && mode !== "cleanup")
      throw new Error("Use PLAID_SANDBOX_MODE=api, hosted or cleanup.");
    const credentials = sandboxCredentials(process.env);
    if (mode === "cleanup") {
      await recoverSandboxItem(process.env, credentials);
      console.info("Confirmed removal of this Sandbox Item and its temporary recovery entry.");
      return;
    }
    const checkpoint = sandboxCheckpoint(process.env);
    if (mode === "hosted") {
      const result = await exerciseSandbox(
        credentials,
        fetch,
        2500,
        authorizeInBrowser,
        checkpoint
      );
      console.info("Plaid Hosted Link Sandbox + local Convex", result);
    } else {
      const result = await exerciseSandbox(credentials, fetch, 2500, undefined, checkpoint);
      console.info("Plaid Sandbox API + local Convex test database (no browser sign-in)", result);
    }
  },
  mode === "hosted" ? 1_460_000 : 240_000
);
