import { expect, test } from "vitest";
import { browserHandoff } from "./helpers/plaidSandboxBrowser";

test("a browser handoff is local, single-use and finishes only after a separate return", async () => {
  const provider = "https://secure.plaid.com/link/test";
  const handoff = await browserHandoff(provider);
  const url = handoff.url;
  const post = (action: string, origin = new URL(url).origin) =>
    fetch(url + "/" + action, { method: "POST", headers: { origin }, redirect: "manual" });
  try {
    expect(new URL(url).hostname).toBe("127.0.0.1");
    const landing = await fetch(url);
    expect(landing.headers.get("cache-control")).toBe("no-store");
    // no-referrer on the form page makes a real browser POST with Origin: null.
    expect(landing.headers.get("referrer-policy")).toBe("same-origin");
    expect(await landing.text()).not.toContain(provider);
    expect((await post("done")).status).toBe(404);
    expect((await post("start", "null")).status).toBe(404);
    expect((await post("start", "https://example.test")).status).toBe(404);
    const redirect = await post("start");
    expect(redirect.headers.get("location")).toBe(provider);
    expect(redirect.headers.get("referrer-policy")).toBe("no-referrer");
    expect((await post("start")).status).toBe(404);
    expect((await post("done")).status).toBe(200);
    await expect(handoff.finished).resolves.toBe(true);
  } finally {
    handoff.close();
  }
});

test("cancel the local browser test without treating a return as authorization", async () => {
  const handoff = await browserHandoff("https://secure.plaid.com/link/test");
  try {
    await fetch(handoff.url + "/cancel", {
      method: "POST",
      headers: { origin: new URL(handoff.url).origin }
    });
    await expect(handoff.finished).resolves.toBe(false);
  } finally {
    handoff.close();
  }
});

test("the test handoff refuses unrelated destinations and browser credentials", async () => {
  for (const url of [
    "https://secure.plaid.com.example.org/",
    "http://secure.plaid.com/",
    "https://untrusted@secure.plaid.com/",
    "https://secure.plaid.com:1234/"
  ]) {
    await expect(browserHandoff(url)).rejects.toThrow(/destination/);
  }
});
