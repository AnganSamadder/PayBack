import { afterEach, describe, expect, test, vi } from "vitest";
import acceptanceTarget from "../../../../config/PurchaseAcceptanceTarget.json";
import {
  decryptProviderToken,
  encryptProviderToken,
  getPlaidConfig,
  hostedLinkResults,
  normalizePlaidTransaction,
  readTransactionUpdate
} from "../purchaseProvider";

afterEach(() => {
  vi.unstubAllEnvs();
  vi.unstubAllGlobals();
});

describe("purchase provider boundary", () => {
  test("the acceptance deployment rejects a production default or stored production connection", () => {
    vi.stubEnv("CONVEX_CLOUD_URL", acceptanceTarget.deploymentUrl);
    vi.stubEnv("PLAID_CLIENT_ID", "fixture");
    vi.stubEnv("PLAID_PRODUCTION_SECRET", "fixture");
    vi.stubEnv("PLAID_SANDBOX_SECRET", "fixture");
    vi.stubEnv("PURCHASE_TOKEN_ENCRYPTION_KEY", Buffer.alloc(32, 7).toString("base64"));
    vi.stubEnv("PLAID_ENV", "production");
    expect(() => getPlaidConfig()).toThrow();
    vi.stubEnv("PLAID_ENV", "sandbox");
    expect(() => getPlaidConfig("production")).toThrow();
    expect(getPlaidConfig().environment).toBe("sandbox");
  });
  test("a stored production connection cannot override a sandbox or development configuration", () => {
    vi.stubEnv("PLAID_CLIENT_ID", "fixture-only");
    vi.stubEnv("PLAID_SANDBOX_SECRET", "fixture-only");
    vi.stubEnv("PLAID_PRODUCTION_SECRET", "fixture-only");
    vi.stubEnv("PURCHASE_TOKEN_ENCRYPTION_KEY", Buffer.alloc(32, 7).toString("base64"));
    vi.stubEnv("PLAID_ENV", "sandbox");
    expect(() => getPlaidConfig("production")).toThrow();
    vi.stubEnv("PAYBACK_AUTH_ENV", "development");
    vi.stubEnv("PLAID_ENV", "production");
    expect(() => getPlaidConfig()).toThrow();
    vi.stubEnv("PAYBACK_AUTH_ENV", "production");
    vi.stubEnv("CONVEX_CLOUD_URL", "https://tacit-marmot-746.convex.cloud");
    expect(getPlaidConfig().environment).toBe("production");
    expect(() => getPlaidConfig("sandbox")).toThrow();
  });

  test("requires explicit environment and a real encryption key", () => {
    vi.stubEnv("PLAID_ENV", "");
    expect(() => getPlaidConfig()).toThrow(/not configured/);
  });

  test("environment flags cannot turn a development or unknown host into a live bank target", () => {
    vi.stubEnv("PLAID_CLIENT_ID", "fixture");
    vi.stubEnv("PLAID_SANDBOX_SECRET", "fixture");
    vi.stubEnv("PLAID_PRODUCTION_SECRET", "fixture");
    vi.stubEnv("PURCHASE_TOKEN_ENCRYPTION_KEY", Buffer.alloc(32, 7).toString("base64"));
    vi.stubEnv("PLAID_ENV", "production");
    vi.stubEnv("PAYBACK_AUTH_ENV", "production");
    for (const target of [
      undefined,
      "https://flippant-bobcat-304.convex.cloud",
      acceptanceTarget.deploymentUrl,
      "https://peaceful-penguin-744.convex.cloud",
      "https://unknown.convex.cloud"
    ]) {
      vi.stubEnv("CONVEX_CLOUD_URL", target);
      expect(() => getPlaidConfig()).toThrow(/not configured/);
    }
    vi.stubEnv("PLAID_ENV", "sandbox");
    vi.stubEnv("PAYBACK_AUTH_ENV", "development");
    vi.stubEnv("CONVEX_CLOUD_URL", "https://tacit-marmot-746.convex.cloud");
    expect(() => getPlaidConfig()).toThrow(/not configured/);
  });

  test("encrypts credentials and authenticates the owner binding", () => {
    vi.stubEnv("PURCHASE_TOKEN_ENCRYPTION_KEY", Buffer.alloc(32, 7).toString("base64"));
    const encrypted = encryptProviderToken("access-private", "owner-one");
    expect(encrypted).not.toContain("access-private");
    expect(decryptProviderToken(encrypted, "owner-one")).toBe("access-private");
    expect(() => decryptProviderToken(encrypted, "owner-two")).toThrow();
  });

  test("reads current Hosted Link results and deduplicates legacy callbacks", () => {
    expect(
      hostedLinkResults({
        link_sessions: [
          {
            results: {
              item_add_results: [{ public_token: "public-one", institution: { name: "Bank" } }]
            },
            on_success: { public_token: "public-one", metadata: { institution: { name: "Bank" } } }
          }
        ]
      })
    ).toEqual([{ public_token: "public-one", institution_name: "Bank" }]);
  });

  test("preserves refunds and unsupported currency, rejects malformed money", () => {
    const transaction = {
      transaction_id: "txn",
      account_id: "account",
      name: "Store",
      amount: -12.34,
      iso_currency_code: "CAD",
      date: "2026-11-17",
      pending: false
    };
    expect(normalizePlaidTransaction(transaction)).toMatchObject({
      amount_minor: -1234,
      currency_code: "CAD"
    });
    expect(() => normalizePlaidTransaction({ ...transaction, amount: 1.001 })).toThrow();
    expect(() => normalizePlaidTransaction({ ...transaction, date: "2026-99-99" })).toThrow();
  });

  test("marks known transfers and loan payments as ineligible", () => {
    const transaction = {
      transaction_id: "txn",
      account_id: "account",
      name: "Payment",
      amount: 12,
      iso_currency_code: "USD",
      date: "2026-11-17",
      pending: false
    };
    for (const primary of ["TRANSFER_IN", "TRANSFER_OUT", "LOAN_PAYMENTS"]) {
      expect(
        normalizePlaidTransaction({ ...transaction, personal_finance_category: { primary } })
          .excluded_reason
      ).toMatch(/Transfers and payments/);
    }
    expect(normalizePlaidTransaction(transaction).excluded_reason).toBeUndefined();
  });

  test("only checking and credit card accounts can populate the purchase inbox", async () => {
    const accounts = [
      { account_id: "check", type: "depository", subtype: "checking" },
      { account_id: "cc", type: "credit", subtype: "credit card" },
      { account_id: "loan", type: "loan", subtype: "mortgage" },
      { account_id: "loc", type: "credit", subtype: "line of credit" },
      { account_id: "savings", type: "depository", subtype: "savings" },
      { account_id: "other", type: "credit", subtype: null }
    ];
    const changes = accounts.map(({ account_id }) => ({
      account_id,
      transaction_id: "txn-" + account_id,
      amount: 15.75,
      name: "Store",
      iso_currency_code: "USD",
      date: "2026-12-14",
      pending: false
    }));
    const page = {
      accounts,
      added: changes.slice(0, 3),
      modified: changes.slice(3),
      removed: [],
      has_more: false,
      next_cursor: "complete"
    };
    const fetchPage = () =>
      readTransactionUpdate(
        { environment: "sandbox", clientId: "fixture", secret: "fixture" },
        "fixture"
      );
    vi.stubGlobal("fetch", async () => Response.json(page));
    const result = await fetchPage();
    expect(result.transactions.map((t) => t.provider_account_id)).toEqual(["check", "cc"]);
    expect(result.removed).toEqual(["txn-loan", "txn-loc", "txn-savings", "txn-other"]);
    for (const metadata of [undefined, accounts.slice(1), [...accounts, accounts[0]]]) {
      vi.stubGlobal("fetch", async () => Response.json({ ...page, accounts: metadata }));
      await expect(fetchPage()).rejects.toThrow(/account/);
    }
  });

  test("restarts the complete pagination window without returning partial data", async () => {
    const cursors: unknown[] = [];
    let call = 0;
    vi.stubGlobal(
      "fetch",
      vi.fn(async (_url, init) => {
        cursors.push(JSON.parse(init.body).cursor);
        call += 1;
        if (call === 2)
          return Response.json(
            { error_code: "TRANSACTIONS_SYNC_MUTATION_DURING_PAGINATION" },
            { status: 400 }
          );
        return Response.json({
          added: [],
          modified: [],
          removed: [],
          next_cursor: call === 1 ? "first" : "done",
          has_more: call === 1
        });
      })
    );
    const result = await readTransactionUpdate(
      { environment: "sandbox", clientId: "client", secret: "secret" },
      "token",
      "original"
    );
    expect(cursors).toEqual(["original", "first", "original"]);
    expect(result.cursor).toBe("done");
  });

  test("accepts the empty initial cursor while transaction data is preparing", async () => {
    vi.stubGlobal(
      "fetch",
      vi.fn(async () =>
        Response.json({ added: [], modified: [], removed: [], next_cursor: "", has_more: false })
      )
    );
    expect(
      await readTransactionUpdate(
        { environment: "sandbox", clientId: "client", secret: "secret" },
        "token"
      )
    ).toEqual({ transactions: [], removed: [], cursor: "" });
  });

  test.each([
    { has_more: true, removed: [] },
    { has_more: false, removed: [{ transaction_id: "old" }] }
  ])("an empty cursor cannot accompany more pages or changes", async (fields) => {
    vi.stubGlobal(
      "fetch",
      vi.fn(async () => Response.json({ added: [], modified: [], next_cursor: "", ...fields }))
    );
    await expect(
      readTransactionUpdate(
        { environment: "sandbox", clientId: "test", secret: "fixture" },
        "token"
      )
    ).rejects.toThrow(/cursor/i);
    expect(fetch).toHaveBeenCalledTimes(1);
  });
});
