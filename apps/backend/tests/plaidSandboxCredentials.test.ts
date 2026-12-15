import { afterEach, expect, test, vi } from "vitest";
import { sandboxCredentials } from "./helpers/plaidSandboxCredentials";
import { recoverSandboxItem, sandboxCheckpoint } from "./helpers/plaidSandboxRecovery";

afterEach(() => {
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
});

const local = { PLAID_ENV: "sandbox" };
const pair = { clientId: "fixture-client", secret: "fixture-secret" };

test("a clean local sandbox can reuse one complete Keychain entry", () => {
  const lookup = vi.fn(() => JSON.stringify(pair));
  expect(sandboxCredentials(local, lookup)).toEqual(pair);
  expect(lookup).toHaveBeenCalledTimes(1);
});

test("reject unsafe settings before consulting the Keychain", () => {
  const lookup = vi.fn();
  for (const env of [
    {},
    { PLAID_ENV: "production" },
    { ...local, PAYBACK_AUTH_ENV: "production" },
    { ...local, PLAID_PRODUCTION_SECRET: "fixture" },
    { ...local, CONVEX_DEPLOY_KEY: "fixture" },
    { ...local, CONVEX_CLOUD_URL: "fixture" },
    { ...local, CONVEX_SELF_HOSTED_URL: "http://localhost" },
    { ...local, CONVEX_SELF_HOSTED_ADMIN_KEY: "fixture" },
    { ...local, CONVEX_DEPLOYMENT: "prod:fixture" }
  ]) {
    expect(() => sandboxCredentials(env, lookup)).toThrow(/clean local shell/);
  }
  expect(() => sandboxCredentials({ ...local, CI: "1" }, lookup)).toThrow(/private files/);
  expect(lookup).not.toHaveBeenCalled();
});

test("recovery is bound to one interrupted run and clears only on confirmed Sandbox removal", async () => {
  const token = "access-sandbox-synthetic-test";
  const store = vi.fn((operation: string, _id: string) =>
    operation === "read" ? token : undefined
  );
  const log = vi.spyOn(console, "info").mockImplementation(() => {});
  const first = sandboxCheckpoint(local, store)!;
  const second = sandboxCheckpoint(local, store)!;
  first.save(token);
  second.save("access-sandbox-another-fixture");
  const [[, id], [, other]] = store.mock.calls;
  expect(id).not.toBe(other);
  expect(JSON.stringify(log.mock.calls)).not.toContain("access-sandbox");
  const env = { ...local, PLAID_SANDBOX_MODE: "cleanup", PAYBACK_SANDBOX_CLEANUP_ID: id };
  const request = vi
    .fn()
    .mockResolvedValueOnce(Response.json({ error_code: "INVALID_ACCESS_TOKEN" }, { status: 400 }))
    .mockResolvedValueOnce(Response.json({ error_code: "ITEM_NOT_FOUND" }, { status: 400 }));
  vi.stubGlobal("fetch", request);
  await expect(recoverSandboxItem(env, pair, store)).rejects.toThrow();
  expect(store.mock.calls.at(-1)).toEqual(["read", id]);
  await recoverSandboxItem(env, pair, store);
  expect(store.mock.calls.at(-1)).toEqual(["clear", id, token]);
  expect(request).toHaveBeenCalledTimes(2);
  for (const [url, init] of request.mock.calls) {
    expect(url).toBe("https://sandbox.plaid.com/item/remove");
    expect(init.redirect).toBe("error");
    expect(JSON.parse(init.body).access_token).toBe(token);
  }
});

test("cleanup refuses automatic, CI, deployment, private-file, unknown and non-Sandbox entries", async () => {
  const request = vi.fn();
  vi.stubGlobal("fetch", request);
  const store = vi.fn(() => "access-production-synthetic");
  const env = {
    ...local,
    PLAID_SANDBOX_MODE: "cleanup",
    PAYBACK_SANDBOX_CLEANUP_ID: "c065cd62-eeef-4224-a3e2-2f6da847397a"
  };
  for (const flags of [
    { PLAID_SANDBOX_MODE: "api" },
    { CI: "1" },
    { PAYBACK_SANDBOX_CLEANUP_ID: "local-development" },
    { PLAID_CLIENT_ID_FILE: "fixture" },
    { CONVEX_DEPLOYMENT: "fixture" },
    { PLAID_ENV: "production" }
  ])
    await expect(recoverSandboxItem({ ...env, ...flags }, pair, store)).rejects.toThrow();
  expect(sandboxCheckpoint({ ...local, CI: "1" }, store)).toBeUndefined();
  expect(() => sandboxCheckpoint(local, store)!.save("access-production-synthetic")).toThrow();
  expect(store).not.toHaveBeenCalled();
  await expect(recoverSandboxItem(env, pair, store)).rejects.toThrow(/^No pending Sandbox Item/);
  expect(store).toHaveBeenCalledTimes(1);
  expect(request).not.toHaveBeenCalled();
});

test("explicit files take precedence and a bad or partial override never falls back", () => {
  const lookup = vi.fn();
  const read = vi.fn((file: string) => (file === "client" ? pair.clientId : pair.secret) + "\n");
  const files = { ...local, PLAID_CLIENT_ID_FILE: "client", PLAID_SANDBOX_SECRET_FILE: "secret" };
  expect(sandboxCredentials(files, lookup, read)).toEqual(pair);
  for (const env of [
    { ...local, PLAID_CLIENT_ID_FILE: "client" },
    { ...local, PLAID_SANDBOX_SECRET_FILE: "secret" },
    { ...files, PLAID_CLIENT_ID_FILE: "" }
  ]) {
    expect(() => sandboxCredentials(env, lookup, read)).toThrow(/private files/);
  }
  expect(() => sandboxCredentials(files, lookup, () => "a\nb")).toThrow(/private files/);
  expect(lookup).not.toHaveBeenCalled();
});

test("bad or unavailable inputs cannot echo secret values or file names", () => {
  for (const lookup of [
    () => undefined,
    () => pair.secret,
    () => JSON.stringify({ secret: pair.secret }),
    () => JSON.stringify({ ...pair, secret: [pair.secret] }),
    () => {
      throw new Error(pair.secret);
    }
  ]) {
    expect(() => sandboxCredentials(local, lookup)).toThrow(
      /^Plaid Sandbox credentials unavailable\./
    );
  }
});
