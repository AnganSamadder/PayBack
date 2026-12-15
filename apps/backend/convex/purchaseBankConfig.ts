import { acceptanceExpired, productionDeploymentUrl } from "./authEnvironment";
import type { Id } from "./_generated/dataModel";
import { v } from "convex/values";

export const bankDisconnectReason = v.union(
  v.literal("revoked"),
  v.literal("unsupported"),
  v.literal("consent")
);

export type PlaidEnvironment = "sandbox" | "production";
export type PlaidConfig = { environment: PlaidEnvironment; clientId: string; secret: string };

// This template explicitly says "test bank or card". A setup mistake must block
// Link, but never prevent syncing or revoking an existing Item.
const sandboxConsent = "payback_sandbox";

// The first live rollout belongs to one server-resolved account. A client account
// string, email or wildcard cannot grant access. Removal is always independent.
export function bankImportAllowed(ownerId: Id<"accounts">, environment: PlaidEnvironment) {
  return environment === "sandbox"
    ? !acceptanceExpired()
    : process.env.PLAID_PILOT_ACCOUNT_ID === ownerId;
}

export function bankLinkConfig(ownerId: Id<"accounts">, expected?: PlaidEnvironment) {
  const config = bankConfig();
  if (
    !config ||
    (expected && expected !== config.environment) ||
    !bankImportAllowed(ownerId, config.environment)
  )
    return;
  const customization =
    process.env.PLAID_LINK_CUSTOMIZATION_NAME?.trim() ||
    (config.environment === "sandbox" ? sandboxConsent : undefined);
  // Plaid's shared default describes a different use of financial data.
  if (
    config.environment === "production" &&
    (!customization || ["default", sandboxConsent].includes(customization.toLowerCase()))
  )
    return;
  return { ...config, customization };
}

// A previously linked Item may only be used in the environment selected by this deployment.
// Keep the inbox hint and the Node actions on the same validation path.
export function bankConfig(): PlaidConfig | undefined {
  const environment = process.env.PLAID_ENV;
  if (environment !== "sandbox" && environment !== "production") return;
  const production = process.env.PAYBACK_AUTH_ENV === "production";
  if (production !== (environment === "production")) return;
  if (production !== (process.env.CONVEX_CLOUD_URL === productionDeploymentUrl)) return;
  const clientId = process.env.PLAID_CLIENT_ID?.trim();
  const secret = (
    production ? process.env.PLAID_PRODUCTION_SECRET : process.env.PLAID_SANDBOX_SECRET
  )?.trim();
  const key = process.env.PURCHASE_TOKEN_ENCRYPTION_KEY;
  if (!clientId || !secret || !key || key.length !== 44) return;
  try {
    const bytes = atob(key);
    if (bytes.length !== 32 || btoa(bytes) !== key) return;
  } catch {
    return;
  }
  return { environment, clientId, secret };
}
