"use node";

import { createCipheriv, createDecipheriv, randomBytes } from "node:crypto";
import { bankConfig, type PlaidConfig, type PlaidEnvironment } from "./purchaseBankConfig";
export type { PlaidConfig, PlaidEnvironment } from "./purchaseBankConfig";

// Request only purchase accounts. Check the same scope when syncing older or
// unfiltered Items, before retaining transaction details from the response.
export const purchaseAccountFilters = {
  depository: { account_subtypes: ["checking"] },
  credit: { account_subtypes: ["credit card"] }
};

function accountScope(accounts: unknown) {
  if (!Array.isArray(accounts)) throw new Error("Missing bank account metadata");
  const scope = new Map<string, boolean>();
  for (const raw of accounts) {
    const { account_id, type, subtype } = object(raw);
    const id = requiredString(account_id);
    if (scope.has(id)) throw new Error("Duplicate bank account metadata");
    scope.set(
      id,
      (type === "depository" || type === "credit") &&
        typeof subtype === "string" &&
        purchaseAccountFilters[type].account_subtypes.includes(subtype)
    );
  }
  return scope;
}

export type ImportedTransaction = {
  provider_transaction_id: string;
  provider_account_id: string;
  merchant: string;
  description: string;
  amount_minor: number;
  unrounded_amount?: string;
  currency_code: string;
  date: string;
  pending: boolean;
  pending_transaction_id?: string;
  excluded_reason?: string;
};

export class PurchaseProviderError extends Error {
  constructor(
    public readonly code: string,
    message: string
  ) {
    super(message);
  }
}

function encryptionKey() {
  const encoded = process.env.PURCHASE_TOKEN_ENCRYPTION_KEY ?? "";
  const key = Buffer.from(encoded, "base64");
  if (key.length !== 32 || key.toString("base64") !== encoded) {
    throw new PurchaseProviderError(
      "NOT_CONFIGURED",
      "Bank connections are not configured. Ask support to finish secure bank connection setup."
    );
  }
  return key;
}

export function getPlaidConfig(environment?: PlaidEnvironment): PlaidConfig {
  const config = bankConfig();
  if (!config || (environment !== undefined && config.environment !== environment)) {
    throw new PurchaseProviderError(
      "NOT_CONFIGURED",
      "Bank connections are not configured for this environment."
    );
  }
  return config;
}

/** Owner/context AAD prevents a copied envelope from becoming another owner's credential. */
export function encryptProviderToken(token: string, binding: string): string {
  const iv = randomBytes(12);
  const cipher = createCipheriv("aes-256-gcm", encryptionKey(), iv);
  cipher.setAAD(Buffer.from(binding));
  const encrypted = Buffer.concat([cipher.update(token, "utf8"), cipher.final()]);
  return [
    "v1",
    iv.toString("base64"),
    cipher.getAuthTag().toString("base64"),
    encrypted.toString("base64")
  ].join(".");
}

export function decryptProviderToken(envelope: string, binding: string): string {
  try {
    const [version, iv, tag, ciphertext, extra] = envelope.split(".");
    if (version !== "v1" || !iv || !tag || !ciphertext || extra)
      throw new Error("Invalid envelope");
    const decipher = createDecipheriv("aes-256-gcm", encryptionKey(), Buffer.from(iv, "base64"));
    decipher.setAAD(Buffer.from(binding));
    decipher.setAuthTag(Buffer.from(tag, "base64"));
    return Buffer.concat([
      decipher.update(Buffer.from(ciphertext, "base64")),
      decipher.final()
    ]).toString("utf8");
  } catch {
    throw new PurchaseProviderError(
      "TOKEN_UNAVAILABLE",
      "This bank connection needs attention. Contact support before reconnecting it."
    );
  }
}

export async function plaidRequest(
  config: PlaidConfig,
  path: string,
  body: Record<string, unknown>
): Promise<Record<string, unknown>> {
  let response: Response;
  try {
    response = await fetch(`https://${config.environment}.plaid.com${path}`, {
      method: "POST",
      redirect: "error",
      headers: { "Content-Type": "application/json", "Plaid-Version": "2020-09-14" },
      body: JSON.stringify({ ...body, client_id: config.clientId, secret: config.secret }),
      signal: AbortSignal.timeout(15_000)
    });
  } catch {
    throw new PurchaseProviderError(
      "UNAVAILABLE",
      "The bank connection service is unavailable. Try again shortly."
    );
  }
  let data: Record<string, unknown>;
  try {
    data = object(await response.json());
  } catch {
    throw new PurchaseProviderError(
      "INVALID_RESPONSE",
      "The bank returned an incomplete response. Try again shortly."
    );
  }
  if (!response.ok) {
    const code = typeof data.error_code === "string" ? data.error_code : "UNAVAILABLE";
    const message =
      code === "ITEM_LOGIN_REQUIRED"
        ? "Your bank needs you to sign in again. Use Reconnect account in Bank accounts."
        : code === "ITEM_NOT_SUPPORTED"
          ? "This account is unsupported. Try another checking account or credit card."
          : "The bank could not update purchases. Try again shortly.";
    // Provider responses can contain credentials and PII: never return or log them.
    throw new PurchaseProviderError(code, message);
  }
  if (path === "/item/remove" && !confirmedItemRemoval(data))
    throw new PurchaseProviderError("INVALID_RESPONSE", "Plaid did not confirm removal.");
  return data;
}

// Plaid-Version 2020-09-14 confirms removal with a request ID.
export function confirmedItemRemoval(value: unknown): boolean {
  if (!value || typeof value !== "object" || Array.isArray(value)) return false;
  const data = value as Record<string, unknown>;
  return (
    typeof data.request_id === "string" &&
    data.request_id.trim().length > 0 &&
    data.error_code === undefined &&
    data.removed !== false
  );
}

export async function removePlaidItem(config: PlaidConfig, accessToken: string) {
  try {
    await plaidRequest(config, "/item/remove", { access_token: accessToken });
  } catch (error) {
    // A lost response can be retried. INVALID_ACCESS_TOKEN can also mean the
    // wrong environment, so only an absent Item confirms removal.
    if (!(error instanceof PurchaseProviderError) || error.code !== "ITEM_NOT_FOUND") throw error;
  }
}

export function object(value: unknown): Record<string, unknown> {
  if (!value || typeof value !== "object" || Array.isArray(value))
    throw new Error("Invalid bank response");
  return value as Record<string, unknown>;
}

export function requiredString(value: unknown, max = 500): string {
  if (typeof value !== "string" || !value || value.length > max)
    throw new Error("Invalid bank response");
  return value;
}

export function hostedLinkResults(
  response: Record<string, unknown>
): Array<{ public_token: string; institution_name: string }> {
  const results = new Map<string, string>();
  const sessions = response.link_sessions ?? [];
  if (!Array.isArray(sessions) || sessions.length > 20)
    throw new Error("Invalid bank session response");
  for (const value of sessions) {
    const session = object(value);
    const current = session.results ? object(session.results).item_add_results : [];
    if (current && !Array.isArray(current)) throw new Error("Invalid bank session response");
    for (const raw of (current ?? []) as unknown[]) {
      const result = object(raw);
      const institution = result.institution ? object(result.institution) : {};
      results.set(
        requiredString(result.public_token),
        typeof institution.name === "string" ? institution.name.slice(0, 200) : "Connected bank"
      );
    }
    // Plaid still returns this documented field for legacy accounts.
    if (session.on_success) {
      const result = object(session.on_success);
      const metadata = result.metadata ? object(result.metadata) : {};
      const institution = metadata.institution ? object(metadata.institution) : {};
      const token = requiredString(result.public_token);
      if (!results.has(token))
        results.set(
          token,
          typeof institution.name === "string" ? institution.name.slice(0, 200) : "Connected bank"
        );
    }
  }
  if (results.size > 1)
    throw new PurchaseProviderError(
      "MULTIPLE_ITEMS",
      "Connect one bank at a time. Start a new bank connection."
    );
  return Array.from(results, ([public_token, institution_name]) => ({
    public_token,
    institution_name
  }));
}

export function normalizePlaidTransaction(
  raw: unknown,
  fractionalCents: "reject" | "exclude" = "reject"
): ImportedTransaction {
  const value = object(raw);
  const amount = value.amount;
  const date = requiredString(value.date, 10);
  const hasFraction = typeof amount === "number" && Math.round(amount * 100) / 100 !== amount;
  if (
    !/^\d{4}-\d{2}-\d{2}$/.test(date) ||
    !Number.isFinite(Date.parse(date)) ||
    new Date(date).toISOString().slice(0, 10) !== date ||
    typeof amount !== "number" ||
    !Number.isFinite(amount) ||
    Math.abs(amount) > 1_000_000_000 ||
    (hasFraction && fractionalCents === "reject") ||
    typeof value.pending !== "boolean"
  ) {
    throw new PurchaseProviderError(
      "INVALID_TRANSACTION",
      "A bank purchase has an unsupported amount or date. Contact support."
    );
  }
  const name = requiredString(value.name, 2000).slice(0, 200);
  const primary = value.personal_finance_category
    ? object(value.personal_finance_category).primary
    : undefined;
  const isTransferOrPayment =
    ["TRANSFER_IN", "TRANSFER_OUT", "LOAN_PAYMENTS"].includes(String(primary)) ||
    (Array.isArray(value.category) &&
      value.category.some((category) => category === "Payment" || category === "Transfer"));
  return {
    provider_transaction_id: requiredString(value.transaction_id),
    provider_account_id: requiredString(value.account_id),
    merchant:
      typeof value.merchant_name === "string" && value.merchant_name
        ? value.merchant_name.slice(0, 200)
        : name,
    description: name,
    // No integer cents are available to allocate. Preserve the provider's decimal
    // for display only. A later corrected amount supersedes this exclusion.
    amount_minor: hasFraction ? 0 : Math.round(amount * 100),
    // Unknown denominations are not USD; authoring rejects them.
    currency_code:
      typeof value.iso_currency_code === "string" ? value.iso_currency_code : "UNKNOWN",
    date,
    pending: value.pending,
    ...(hasFraction
      ? { unrounded_amount: String(amount), excluded_reason: "Only whole cents can be split." }
      : isTransferOrPayment
        ? { excluded_reason: "Transfers and payments cannot become shared expenses." }
        : {}),
    ...(typeof value.pending_transaction_id === "string"
      ? { pending_transaction_id: value.pending_transaction_id }
      : {})
  };
}

/** Fetch the complete stable window before any database write. The committed cursor
 * remains unchanged on errors, so partial chunk writes can safely replay. */
export async function readTransactionUpdate(
  config: PlaidConfig,
  accessToken: string,
  initialCursor?: string
) {
  for (let attempt = 0; attempt < 3; attempt += 1) {
    let cursor = initialCursor;
    const changed = new Map<string, ImportedTransaction>();
    const removed = new Set<string>();
    try {
      for (let page = 0; page < 40; page += 1) {
        const data = await plaidRequest(config, "/transactions/sync", {
          access_token: accessToken,
          ...(cursor ? { cursor } : {}),
          count: 100
        });
        if (
          !Array.isArray(data.added) ||
          !Array.isArray(data.modified) ||
          !Array.isArray(data.removed) ||
          typeof data.has_more !== "boolean"
        )
          throw new Error("Invalid bank sync response");
        if (data.added.length + data.modified.length + data.removed.length > 300)
          throw new Error("Bank sync page exceeds its limit");
        const changes = [...data.added, ...data.modified];
        const scope = accountScope(changes.length ? data.accounts : []);
        for (const raw of changes) {
          const allowed = scope.get(requiredString(object(raw).account_id));
          if (allowed === undefined) throw new Error("Missing bank account metadata");
          if (!allowed) {
            // Invalidate a previously received transaction if its account left scope.
            const id = requiredString(object(raw).transaction_id);
            changed.delete(id);
            removed.add(id);
            continue;
          }
          const transaction = normalizePlaidTransaction(raw, "exclude");
          changed.set(transaction.provider_transaction_id, transaction);
          removed.delete(transaction.provider_transaction_id);
        }
        for (const raw of data.removed) {
          const id = requiredString(object(raw).transaction_id);
          removed.add(id);
          changed.delete(id);
        }
        // Initial sync can succeed before the bank has prepared any data and
        // return an empty cursor. Polling later starts the same initial window.
        if (
          typeof data.next_cursor !== "string" ||
          data.next_cursor.length > 10000 ||
          (!data.next_cursor &&
            (page > 0 || data.has_more || changes.length > 0 || data.removed.length > 0))
        ) {
          throw new Error("Invalid bank sync cursor");
        }
        cursor = data.next_cursor;
        if (!data.has_more)
          return { transactions: [...changed.values()], removed: [...removed], cursor };
      }
      throw new PurchaseProviderError(
        "SYNC_LIMIT",
        "This bank returned too many updates for one import. Contact support to finish the import."
      );
    } catch (error) {
      if (
        error instanceof PurchaseProviderError &&
        error.code === "TRANSACTIONS_SYNC_MUTATION_DURING_PAGINATION" &&
        attempt < 2
      )
        continue;
      throw error;
    }
  }
  throw new Error("Bank sync could not finish");
}
