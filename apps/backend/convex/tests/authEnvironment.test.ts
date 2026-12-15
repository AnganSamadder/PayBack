import { afterEach, describe, expect, it, vi } from "vitest";
import { convexTest } from "convex-test";
import { api } from "../_generated/api";
import schema from "../schema";
import { modules } from "../test.setup";
import { authConfiguration } from "../authEnvironment";
import acceptanceTarget from "../../../../config/PurchaseAcceptanceTarget.json";

const legacyProduction = {
  PAYBACK_AUTH_PROFILE: "legacy-production-tacit-marmot-746",
  PAYBACK_AUTH_ENV: "production",
  CONVEX_CLOUD_URL: "https://tacit-marmot-746.convex.cloud",
  CLERK_JWT_ISSUER_DOMAIN: "https://accurate-eagle-80.clerk.accounts.dev",
  PAYBACK_AUTH_CONTINUITY_VERIFIED: "YES"
};

const isolatedTarget = {
  CONVEX_CLOUD_URL: acceptanceTarget.deploymentUrl,
  PAYBACK_ACCEPTANCE_EXPIRES_AT: acceptanceTarget.expiresAt
};

describe("authentication deployment environment", () => {
  afterEach(() => {
    vi.restoreAllMocks();
    vi.unstubAllEnvs();
    vi.useRealTimers();
  });

  it.each(["convex-smoke", "development"])(
    "can evaluate %s auth in Convex's clockless configuration runtime",
    (mode) => {
      const unavailable = () => {
        throw new Error("Date unsupported when evaluating auth config file");
      };
      vi.spyOn(Date, "parse").mockImplementation(unavailable);
      vi.spyOn(Date, "now").mockImplementation(unavailable);
      const config = authConfiguration({
        ...isolatedTarget,
        PAYBACK_AUTH_ENV: mode,
        CLERK_JWT_ISSUER_DOMAIN: "https://accurate-eagle-80.clerk.accounts.dev"
      });
      expect(config.providers).toHaveLength(mode === "development" ? 1 : 0);
    }
  );

  it.each([undefined, "2001-01-01T00:00:00Z", "2099-01-01T00:00:00Z"])(
    "refuses acceptance with a missing or different deployment deadline %s",
    (deadline) => {
      vi.useFakeTimers({ now: Date.parse(acceptanceTarget.expiresAt) - 1000 });
      expect(() =>
        authConfiguration({
          ...isolatedTarget,
          PAYBACK_AUTH_ENV: "convex-smoke",
          PAYBACK_ACCEPTANCE_EXPIRES_AT: deadline
        })
      ).toThrow(/expired|invalid/i);
    }
  );

  it.each(["convex-smoke", "development"])(
    "refuses the acceptance host at expiry even for an existing %s session",
    async (mode) => {
      const deadline = Date.parse(acceptanceTarget.expiresAt);
      vi.useFakeTimers({ now: deadline - 1000 });
      vi.stubEnv("PAYBACK_AUTH_ENV", mode);
      vi.stubEnv("CONVEX_CLOUD_URL", isolatedTarget.CONVEX_CLOUD_URL);
      vi.stubEnv("PAYBACK_ACCEPTANCE_EXPIRES_AT", isolatedTarget.PAYBACK_ACCEPTANCE_EXPIRES_AT);
      const t = convexTest(schema, modules);
      const identity = { subject: "smoke", email: "smoke@example.test" };
      const user = t.withIdentity(identity);
      await t.run((ctx) =>
        ctx.db.insert("accounts", {
          id: identity.subject,
          email: identity.email,
          member_id: "owner",
          display_name: "Owner",
          created_at: 1
        })
      );
      expect(await user.query(api.users.isAuthenticated, {})).toBe(true);
      expect((await user.query(api.purchases.list, {})).purchases).toEqual([]);
      vi.setSystemTime(deadline);
      expect(await user.query(api.users.isAuthenticated, {})).toBe(false);
      await expect(user.query(api.purchases.list, {})).rejects.toThrow(/expired/i);
      await expect(user.mutation(api.users.store, {})).rejects.toThrow(/expired/i);
      expect(await t.run((ctx) => ctx.db.query("accounts").collect())).toHaveLength(1);
    }
  );

  it.each([
    { deploymentUrl: "https://tacit-marmot-746.convex.cloud" },
    { deploymentUrl: "https://flippant-bobcat-304.convex.cloud" },
    { deploymentUrl: "https://host.convex.cloud.example.org" },
    { projectId: 1 },
    { deploymentId: 0 },
    { reference: "prod" },
    { expiresAt: "invalid" }
  ])("cannot enable test-only authentication with a misdirected manifest %o", (override) => {
    vi.useFakeTimers({ now: Date.parse(acceptanceTarget.expiresAt) - 1000 });
    const original = { ...acceptanceTarget };
    try {
      Object.assign(acceptanceTarget, override);
      expect(() =>
        authConfiguration({
          CONVEX_CLOUD_URL: acceptanceTarget.deploymentUrl,
          PAYBACK_ACCEPTANCE_EXPIRES_AT: acceptanceTarget.expiresAt,
          PAYBACK_AUTH_ENV: "convex-smoke"
        })
      ).toThrow();
    } finally {
      Object.assign(acceptanceTarget, original);
    }
  });
  it("accepts only CLI test identities on the dedicated loopback smoke server", () => {
    const origin = "http://127.0.0.1:32761";
    const local = { CONVEX_CLOUD_URL: origin, PAYBACK_AUTH_ENV: "convex-smoke" };
    expect(
      authConfiguration(
        new Proxy(local, {
          get(target, key: keyof typeof local) {
            if (!(key in target)) throw new Error("Unconfigured deployment variable");
            return target[key];
          }
        })
      ).providers
    ).toEqual([]);
    for (const mode of [undefined, "development", "production"]) {
      expect(() =>
        authConfiguration({
          ...legacyProduction,
          PAYBACK_AUTH_PROFILE: undefined,
          CLERK_JWT_ISSUER_DOMAIN: "https://clerk.example.test",
          CONVEX_CLOUD_URL: origin,
          PAYBACK_AUTH_ENV: mode
        })
      ).toThrow();
    }
    for (const url of [
      "http://localhost:32761",
      "http://127.0.0.1:3210",
      "http://127.0.0.1:32761/",
      "http://127.0.0.1:32761@example.org",
      "https://flippant-bobcat-304.convex.cloud",
      "https://tacit-marmot-746.convex.cloud"
    ])
      expect(() => authConfiguration({ ...local, CONVEX_CLOUD_URL: url })).toThrow();
  });

  it("leaves interactive login closed on the isolated acceptance deployment until explicitly enabled", () => {
    vi.useFakeTimers({ now: Date.parse(acceptanceTarget.expiresAt) - 1000 });
    const target = isolatedTarget;
    const isolated = { ...target, PAYBACK_AUTH_ENV: "convex-smoke" };
    const deployedEnvironment = new Proxy(isolated, {
      get(object, key: keyof typeof isolated) {
        if (!(key in object)) throw new Error("Unset deployment variable: " + key);
        return object[key];
      }
    });
    expect(authConfiguration(deployedEnvironment).providers).toEqual([]);
    expect(() => authConfiguration(target)).toThrow();
    expect(
      authConfiguration({
        ...target,
        PAYBACK_AUTH_ENV: "development",
        CLERK_JWT_ISSUER_DOMAIN: "https://accurate-eagle-80.clerk.accounts.dev"
      }).providers
    ).toEqual([
      { domain: "https://accurate-eagle-80.clerk.accounts.dev", applicationID: "convex" }
    ]);
    expect(() =>
      authConfiguration({
        ...target,
        PAYBACK_AUTH_ENV: "production",
        CLERK_JWT_ISSUER_DOMAIN: "https://clerk.example.test",
        PAYBACK_AUTH_CONTINUITY_VERIFIED: "YES"
      })
    ).toThrow();
    expect(() =>
      authConfiguration({
        ...target,
        PAYBACK_AUTH_ENV: "development",
        CLERK_JWT_ISSUER_DOMAIN: "https://clerk.example.test"
      })
    ).toThrow();
    expect(() =>
      authConfiguration({
        CONVEX_CLOUD_URL: "https://unlisted.convex.cloud",
        PAYBACK_AUTH_ENV: "development"
      })
    ).toThrow();
  });
  it("preserves only the explicitly verified existing production provider", () => {
    expect(authConfiguration(legacyProduction)).toEqual({
      providers: [
        { domain: "https://accurate-eagle-80.clerk.accounts.dev", applicationID: "convex" }
      ]
    });
  });

  it.each<[string, string | undefined]>([
    ["PAYBACK_AUTH_ENV", undefined],
    ["PAYBACK_AUTH_ENV", "development"],
    ["PAYBACK_AUTH_ENV", "Production"],
    ["CONVEX_CLOUD_URL", undefined],
    ["CONVEX_CLOUD_URL", "https://flippant-bobcat-304.convex.cloud"],
    ["CONVEX_CLOUD_URL", "https://other-production.convex.cloud"],
    ["CONVEX_CLOUD_URL", "https://tacit-marmot-746.convex.cloud/"],
    ["CLERK_JWT_ISSUER_DOMAIN", undefined],
    ["CLERK_JWT_ISSUER_DOMAIN", "https://other.clerk.accounts.dev"],
    ["CLERK_JWT_ISSUER_DOMAIN", "https://clerk.example.test"],
    ["CLERK_JWT_ISSUER_DOMAIN", "http://accurate-eagle-80.clerk.accounts.dev"],
    ["CLERK_JWT_ISSUER_DOMAIN", "https://accurate-eagle-80.clerk.accounts.dev/"],
    ["CLERK_JWT_ISSUER_DOMAIN", "https://user@accurate-eagle-80.clerk.accounts.dev"],
    ["CLERK_JWT_ISSUER_DOMAIN", "https://accurate-eagle-80.clerk.accounts.dev:443"],
    ["CLERK_JWT_ISSUER_DOMAIN", "https://accurate-eagle-80.clerk.accounts.dev/path"],
    ["CLERK_JWT_ISSUER_DOMAIN", "https://accurate-eagle-80.clerk.accounts.dev?query"],
    ["CLERK_JWT_ISSUER_DOMAIN", "https://accurate-eagle-80.clerk.accounts.dev#fragment"],
    ["PAYBACK_AUTH_CONTINUITY_VERIFIED", undefined],
    ["PAYBACK_AUTH_CONTINUITY_VERIFIED", ""],
    ["PAYBACK_AUTH_CONTINUITY_VERIFIED", "yes"]
  ])("rejects legacy production when %s is %s", (key, value) => {
    expect(() => authConfiguration({ ...legacyProduction, [key]: value })).toThrow();
  });

  it.each(["legacy-production", "modern-production", " legacy-production-tacit-marmot-746", " "])(
    "fails closed on unknown profile %s even with otherwise valid modern or development settings",
    (profile) => {
      for (const environment of [
        legacyProduction,
        {
          PAYBACK_AUTH_ENV: "production",
          CLERK_JWT_ISSUER_DOMAIN: "https://clerk.example.test",
          PAYBACK_AUTH_CONTINUITY_VERIFIED: "YES"
        },
        { CONVEX_CLOUD_URL: "https://flippant-bobcat-304.convex.cloud" }
      ]) {
        expect(() => authConfiguration({ ...environment, PAYBACK_AUTH_PROFILE: profile })).toThrow(
          /profile/
        );
      }
    }
  );

  it.each([undefined, ""])("keeps modern production strict when profile is %s", (profile) => {
    const environment = { ...legacyProduction, PAYBACK_AUTH_PROFILE: profile };
    expect(() => authConfiguration(environment)).toThrow(/production Clerk/);
    expect(
      authConfiguration({ ...environment, CLERK_JWT_ISSUER_DOMAIN: "https://clerk.example.test" })
        .providers
    ).toEqual([{ domain: "https://clerk.example.test", applicationID: "convex" }]);
  });

  it("retains the known development issuer for the existing development deployment", () => {
    expect(
      authConfiguration({ CONVEX_CLOUD_URL: "https://flippant-bobcat-304.convex.cloud" })
        .providers[0].domain
    ).toBe("https://accurate-eagle-80.clerk.accounts.dev");
  });
  it("requires explicit production issuer and verified account continuity", () => {
    const environment = {
      PAYBACK_AUTH_ENV: "production",
      CLERK_JWT_ISSUER_DOMAIN: "https://clerk.example.test",
      PAYBACK_AUTH_CONTINUITY_VERIFIED: "YES"
    };
    expect(authConfiguration(environment).providers[0].domain).toBe("https://clerk.example.test");
    expect(() =>
      authConfiguration({ ...environment, PAYBACK_AUTH_CONTINUITY_VERIFIED: undefined })
    ).toThrow(/continuity/);
    expect(() =>
      authConfiguration({
        ...environment,
        CLERK_JWT_ISSUER_DOMAIN: "https://accurate-eagle-80.clerk.accounts.dev"
      })
    ).toThrow(/production Clerk/);
  });
  it("rejects production issuer on the development deployment", () => {
    expect(() =>
      authConfiguration({
        PAYBACK_AUTH_ENV: "development",
        CLERK_JWT_ISSUER_DOMAIN: "https://clerk.example.test"
      })
    ).toThrow(/do not match/);
    expect(() =>
      authConfiguration({
        PAYBACK_AUTH_ENV: "production",
        CLERK_JWT_ISSUER_DOMAIN: "https://clerk.example.test",
        CONVEX_CLOUD_URL: "https://flippant-bobcat-304.convex.cloud"
      })
    ).toThrow(/do not match/);
  });
  it("fails closed on unknown deployments and development/production mismatch", () => {
    expect(() => authConfiguration({})).toThrow(/Configure/);
    expect(() =>
      authConfiguration({
        CONVEX_CLOUD_URL: "https://tacit-marmot-746.convex.cloud",
        PAYBACK_AUTH_ENV: "development"
      })
    ).toThrow(/different Convex/);
  });
});
