import acceptanceTarget from "../../../config/PurchaseAcceptanceTarget.json";

export const productionDeploymentUrl = "https://tacit-marmot-746.convex.cloud";
const developmentURL = "https://flippant-bobcat-304.convex.cloud";

// Convex evaluates auth.config without a clock. Bind the manifest to the
// deployment's independently confirmed expiry, then check time in the handlers.
function checkAcceptanceTarget(deploymentExpiry: string | undefined) {
  const { deploymentUrl, deploymentId, projectId, reference, expiresAt } = acceptanceTarget;
  if (
    projectId !== 1494012 ||
    reference !== "angan:payback-13abc:dev/connected-purchases-acceptance" ||
    !Number.isSafeInteger(deploymentId) ||
    deploymentId <= 0 ||
    deploymentUrl === productionDeploymentUrl ||
    deploymentUrl === developmentURL ||
    !/^https:\/\/[a-z0-9-]+\.convex\.cloud$/.test(deploymentUrl) ||
    !/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$/.test(expiresAt) ||
    deploymentExpiry !== expiresAt
  )
    throw new Error("The purchase acceptance target is invalid or expired");
}

export function acceptanceExpired() {
  if (process.env.CONVEX_CLOUD_URL !== acceptanceTarget.deploymentUrl) return false;
  return (
    process.env.PAYBACK_ACCEPTANCE_EXPIRES_AT !== acceptanceTarget.expiresAt ||
    !(Date.parse(acceptanceTarget.expiresAt) > Date.now())
  );
}

/** Pure deployment validation. Changing issuers requires an account-continuity rollout. */
export function authConfiguration(environment: Record<string, string | undefined>) {
  // The disposable local smoke uses the CLI's synthetic identities only. Never
  // register a real login provider or infer this mode from another local port.
  if (environment.CONVEX_CLOUD_URL === "http://127.0.0.1:32761") {
    if (environment.PAYBACK_AUTH_ENV !== "convex-smoke")
      throw new Error("The local purchase smoke requires CLI-only auth");
    return { providers: [] };
  }
  const developmentIssuer = "https://accurate-eagle-80.clerk.accounts.dev";
  if (environment.CONVEX_CLOUD_URL === acceptanceTarget.deploymentUrl) {
    checkAcceptanceTarget(environment.PAYBACK_ACCEPTANCE_EXPIRES_AT);
    // Convex rejects even a read of an unset variable during auth-config evaluation.
    // The CLI-only smoke needs no issuer or provider credentials.
    const mode = environment.PAYBACK_AUTH_ENV;
    if (mode === "convex-smoke") return { providers: [] };
    if (mode === "development" && environment.CLERK_JWT_ISSUER_DOMAIN === developmentIssuer) {
      return { providers: [{ domain: developmentIssuer, applicationID: "convex" }] };
    }
    throw new Error("Isolated acceptance requires convex-smoke or the pinned development issuer");
  }
  const profile = environment.PAYBACK_AUTH_PROFILE;
  if (profile && profile !== "legacy-production-tacit-marmot-746") {
    throw new Error(
      "Unknown authentication profile in PAYBACK_AUTH_PROFILE; leave unset for modern production"
    );
  }
  if (profile === "legacy-production-tacit-marmot-746") {
    // Preserve the verified existing provider only; never infer this profile from the URL.
    if (
      environment.PAYBACK_AUTH_ENV !== "production" ||
      environment.CONVEX_CLOUD_URL !== productionDeploymentUrl ||
      environment.CLERK_JWT_ISSUER_DOMAIN !== "https://accurate-eagle-80.clerk.accounts.dev"
    ) {
      throw new Error(
        "Legacy production profile requires the exact verified deployment and issuer"
      );
    }
    if (environment.PAYBACK_AUTH_CONTINUITY_VERIFIED !== "YES") {
      throw new Error(
        "Legacy production profile requires explicit account continuity verification"
      );
    }
    return {
      providers: [
        { domain: "https://accurate-eagle-80.clerk.accounts.dev", applicationID: "convex" }
      ]
    };
  }
  const mode = environment.PAYBACK_AUTH_ENV;
  const cloudURL = environment.CONVEX_CLOUD_URL;
  const isDevelopment = mode === "development" || (!mode && cloudURL === developmentURL);
  const issuer =
    environment.CLERK_JWT_ISSUER_DOMAIN ?? (isDevelopment ? developmentIssuer : undefined);
  if (!issuer) {
    throw new Error(
      "Configure PAYBACK_AUTH_ENV and CLERK_JWT_ISSUER_DOMAIN before deployment; see docs/linking/RELEASE_READINESS.md"
    );
  }
  const url = new URL(issuer);
  if (
    url.protocol !== "https:" ||
    url.pathname !== "/" ||
    url.search ||
    url.hash ||
    url.username ||
    url.port
  ) {
    throw new Error("CLERK_JWT_ISSUER_DOMAIN must be an HTTPS issuer origin");
  }
  if (!isDevelopment && (mode !== "production" || url.hostname.endsWith(".accounts.dev"))) {
    throw new Error(
      "Production requires PAYBACK_AUTH_ENV=production and a production Clerk issuer"
    );
  }
  if (
    (isDevelopment && url.origin !== developmentIssuer) ||
    (!isDevelopment && cloudURL === developmentURL)
  ) {
    throw new Error("Clerk issuer and Convex deployment environments do not match");
  }
  if (isDevelopment && cloudURL && cloudURL !== developmentURL) {
    throw new Error(
      "Development Clerk configuration cannot be deployed to a different Convex environment"
    );
  }
  if (!isDevelopment && environment.PAYBACK_AUTH_CONTINUITY_VERIFIED !== "YES") {
    throw new Error(
      "Verify existing account-ID continuity before changing the production issuer; set PAYBACK_AUTH_CONTINUITY_VERIFIED=YES only after verification"
    );
  }
  return { providers: [{ domain: url.origin, applicationID: "convex" }] };
}
