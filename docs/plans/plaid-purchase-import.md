# Private bank purchases on iOS

This change builds on [standalone expense splitting](on-device-expense-splits.md). A user can still split an expense or receipt without linking a bank. With the bank feature enabled, choose **+ → Bank purchases**, connect a supported US bank or card, then refresh the private inbox. A charge stays private until the user reviews the resulting expense and taps Save. Only the approved expense goes into the shared ledger.

Use a posted USD purchase to test splitting. Check the amount, date and account, match a receipt when needed, and review possible duplicates. Pending transactions, credits, unsupported currencies, removals and stale revisions must never silently become debts. A repeated save must open the original expense. Check the same source under a different account cannot be read or reused.

## Local verification

1. Install the locked packages from the repository root. Run `bun run ci` and `bash scripts/tests/purchase-acceptance-smoke.test.sh`. The latter uses a stub CLI and makes no provider requests.
2. For an actual local Convex backend, use a checkout without environment files and install the standalone backend and the matching Convex CLI. Point `PAYBACK_CONVEX_BINARY` and `PAYBACK_CONVEX_CLI` at their absolute paths. Run `node scripts/purchase-local-smoke.mjs` with no other provider or deployment settings. This creates a disposable database on loopback ports 32761 and 32762, uses synthetic identities, checks the ledger and removes the temporary instance on exit.
3. Generate the iOS project with `xcodegen generate`. For an offline sample, run a Debug Simulator build with `--purchase-journey-fixture --purchase-assistant-demo --purchase-from-add`. Choose **+ → Bank purchases** and look for the $67.43 Harbor Market charge. The local sample has no live bank connection. Verify that opening a purchase and cancelling leaves Activity unchanged. Check a second attempt, confirm the split, reopen the expense, and verify the imported purchase has a single destination. Relaunching discards the sample.
4. Run `./scripts/test-ci-locally.sh`, then run it separately with `SANITIZER=thread` and `SANITIZER=address`. No provider account is needed for these checks.

## Separate provider acceptance

Only run provider tests with permission to use a dedicated Plaid Sandbox account, test institutions and synthetic identities. Never use personal bank credentials in Sandbox. The opt-in runner accepts local Mac Keychain entries or the paths to two protected files through `PLAID_CLIENT_ID_FILE` and `PLAID_SANDBOX_SECRET_FILE`. Keep these outside the checkout. The app never needs a Plaid client secret.

- Run `PLAID_ENV=sandbox bun run --cwd apps/backend test:plaid-sandbox` from a clean local shell. This uses a disposable test database. Set `PLAID_SANDBOX_MODE=hosted` for Hosted Link in a browser.
- For iOS, use a US English `payback_sandbox` Link customization with consent for test accounts and transaction tracking. Build **PayBackInternal** for a Debug Simulator with the separate bundle ID `com.angansamadder.PayBack.plaid-sandbox`. Use the same command with `PLAID_SANDBOX_MODE=ios`. Open the sample, confirm the consent text, cancel once, retry, complete Link with a test institution, return to PayBack, refresh, split and save. Check disconnect, revocation and cleanup. A local session does not prove a deployed login works.
- Real-bank access is outside this test. Deployment, production consent review and a live pilot are separate decisions. The checked-in acceptance manifest is intentionally expired and points to a disabled example. Keep it disabled in published changes. The hosted smoke requires a separately approved empty development deployment, preflight checks and a short server-enforced deadline. Never run it against an existing shared environment.

## Stop or roll back

Disconnect test items while the original environment and encryption key are still available. Confirm revocation and that no pending cleanup remains. If provider cleanup fails, keep the local recovery record and retry the runner’s cleanup for that test item. Do not clear credentials first. Close the sample and stop the local runner. For an authorized disposable deployment, remove only that deployment after verifying its identity and cleanup. Revert the bank changes independently of the standalone editor. Never delete ledger entries to undo an import or roll a schema back over records written by a newer build.
