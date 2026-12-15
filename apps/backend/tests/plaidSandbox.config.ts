import { defineConfig } from "vitest/config";

// Only the explicit test:plaid-sandbox command selects the networked acceptance file.
export default defineConfig({
  envDir: false,
  test: {
    include: [
      process.env.PLAID_SANDBOX_MODE === "ios"
        ? "tests/plaidSandboxIOS.acceptance.ts"
        : "tests/plaidSandbox.acceptance.ts"
    ],
    maxWorkers: 1,
    testTimeout: 240_000
  }
});
