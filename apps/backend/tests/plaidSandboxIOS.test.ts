import { expect, test, vi } from "vitest";
import { simulatorSession } from "./helpers/plaidSandboxIOS";

test("Simulator test transport is local, session-bound and limited to one synthetic owner", async () => {
  const invoke = vi.fn(async () => ({ bank_environment: "sandbox" }));
  const session = await simulatorSession(invoke);
  const { port, id } = session.config;
  const post = (
    name = "purchases:list",
    owner = "purchase-fixture",
    headers: Record<string, string> = {}
  ) =>
    fetch("http://127.0.0.1:" + port + "/call", {
      method: "POST",
      headers: { "Content-Type": "application/json", "X-PayBack-Test": id, ...headers },
      body: JSON.stringify({
        name,
        arguments: { expected_account_id: JSON.stringify(owner), purchase_revision: "2" }
      })
    });
  try {
    expect((await post(undefined, undefined, { origin: "https://example.com" })).status).toBe(403);
    expect((await post(undefined, undefined, { "X-PayBack-Test": "stale" })).status).toBe(403);
    expect((await post("purchases:list", "other")).status).toBe(400);
    expect((await post("purchaseConnectionStore:claimSync")).status).toBe(400);
    expect((await post("expenses:clearAllForUserV2")).status).toBe(400);
    expect((await post("x".repeat(65_537))).status).toBe(400);
    expect(invoke).not.toHaveBeenCalled();
    const response = await post();
    expect(response.headers.get("cache-control")).toBe("no-store");
    expect(await response.json()).toEqual({ bank_environment: "sandbox" });
    expect(invoke).toHaveBeenCalledWith("purchases:list", {
      expected_account_id: "purchase-fixture",
      purchase_revision: 2
    });
    invoke.mockRejectedValueOnce({
      data: { code: "PURCHASES_REAUTH_REQUIRED", message: "sensitive" }
    });
    expect(await (await post("purchaseConnections:refresh")).json()).toEqual({
      code: "PURCHASES_REAUTH_REQUIRED"
    });
    invoke.mockRejectedValueOnce({
      data: JSON.stringify({ code: "PURCHASES_REAUTH_REQUIRED", message: "private details" })
    });
    expect(await (await post("purchaseConnections:refresh")).json()).toEqual({
      code: "PURCHASES_REAUTH_REQUIRED"
    });
    for (const data of [
      "malformed",
      null,
      '{"code":"SENSITIVE"}',
      '{"code":"PURCHASES_PRIVATE"}'
    ]) {
      invoke.mockRejectedValueOnce({ data });
      expect(await (await post("purchaseConnections:refresh")).json()).toEqual({ code: "FAILED" });
    }
  } finally {
    await session.close();
  }
});
