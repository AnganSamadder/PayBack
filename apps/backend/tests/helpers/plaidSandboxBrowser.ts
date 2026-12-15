import { randomUUID } from "node:crypto";
import { createServer } from "node:http";
import { once } from "node:events";

// Never print a Hosted Link or put it in a file. A deliberate same-origin POST
// opens it once. A second click only resumes testing, never grants bank access.
export async function browserHandoff(providerUrl: string) {
  const remote = new URL(providerUrl);
  if (
    remote.protocol !== "https:" ||
    remote.username ||
    remote.password ||
    remote.port ||
    !(remote.hostname === "plaid.com" || remote.hostname.endsWith(".plaid.com"))
  )
    throw new Error("Unexpected Sandbox destination");
  const path = "/sandbox/" + randomUUID();
  let host = "";
  let started = false;
  let complete: (value: boolean) => void;
  const finished = new Promise<boolean>((resolve) => {
    complete = resolve;
  });
  const server = createServer((req, res) => {
    res.setHeader("Cache-Control", "no-store");
    res.setHeader("Referrer-Policy", "same-origin");
    res.setHeader("Content-Security-Policy", "default-src 'none'; frame-ancestors 'none'");
    const reject = () => res.writeHead(404).end();
    if (req.socket.remoteAddress !== "127.0.0.1" || req.headers.host !== host) return reject();
    if (req.method === "GET" && req.url === path) {
      res.setHeader("Content-Type", "text/html; charset=utf-8");
      res.end(`<!doctype html><title>PayBack Sandbox check</title><main>
        <h1>PayBack · Plaid Sandbox</h1>
        <p>Use only First Platypus Bank and Plaid test credentials. Skip phone and account saving.</p>
        <p>After Plaid shows success, reopen this same local address to continue.</p>
        <form method="post" action="${path}/start"><button ${started ? "disabled" : ""}>Continue to Plaid Sandbox</button></form>
        <form method="post" action="${path}/done"><button>Check the result</button></form>
        <form method="post" action="${path}/cancel"><button>Cancel test</button></form></main>`);
      return;
    }
    if (req.method !== "POST" || req.headers.origin !== "http://" + host) return reject();
    if (req.url === path + "/start" && !started) {
      started = true;
      res.writeHead(303, { Location: providerUrl, "Referrer-Policy": "no-referrer" }).end();
      return;
    }
    const done = started && req.url === path + "/done";
    if (!done && req.url !== path + "/cancel") return reject();
    res.end(done ? "Checking with Plaid. Return to the test output." : "Test cancelled.");
    complete(done);
  });
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  const address = server.address();
  if (!address || typeof address === "string") {
    server.close();
    throw new Error("Loopback unavailable");
  }
  host = "127.0.0.1:" + address.port;
  const timer = setTimeout(() => complete(false), 600_000);
  function close() {
    clearTimeout(timer);
    server.close();
    server.closeAllConnections();
  }
  return { url: "http://" + host + path, finished, close };
}

export async function authorizeInBrowser(url: string, step: "link" | "repair") {
  const handoff = await browserHandoff(url);
  try {
    console.info("Open the local Sandbox " + step + " page in a private window:", handoff.url);
    if (!(await handoff.finished)) throw new Error("Browser cancelled or expired");
  } finally {
    handoff.close();
  }
}
