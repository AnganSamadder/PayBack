import { createServer, type IncomingMessage } from "node:http";
import { randomUUID } from "node:crypto";
import { once } from "node:events";

// The simulator has one disposable identity. Never turn this test port into
// a general Convex proxy or allow a browser visiting localhost to use it.
const methods = new Set([
  "purchases:list",
  "purchases:duplicateCandidates",
  "purchaseConnections:createHostedLink",
  "purchaseConnections:refresh",
  "purchaseConnections:disconnect",
  "expenses:createV2"
]);

const publicErrors = new Set([
  "PURCHASES_NOT_CONFIGURED",
  "PURCHASES_REAUTH_REQUIRED",
  "PURCHASES_SYNC_LIMIT",
  "PURCHASES_UNAVAILABLE"
]);

// Convex serializes action error data to a JSON string before it crosses the
// function boundary. Send only the codes the iOS purchase adapter understands.
function purchaseErrorCode(error: unknown) {
  const data = (error as { data?: unknown })?.data;
  try {
    const payload = typeof data === "string" ? JSON.parse(data) : data;
    return publicErrors.has(payload?.code) ? payload.code : "FAILED";
  } catch {
    return "FAILED";
  }
}

async function readCall(req: IncomingMessage) {
  let body = "";
  for await (const chunk of req.setEncoding("utf8")) {
    body += chunk;
    if (body.length > 65_536) throw new Error();
  }
  const { name, arguments: encoded } = JSON.parse(body);
  if (!methods.has(name) || typeof encoded !== "object" || !encoded) throw new Error();
  const args = Object.fromEntries(
    Object.entries(encoded).map(([key, value]) => {
      if (typeof value !== "string") throw new Error();
      return [key, JSON.parse(value)];
    })
  );
  if (args.expected_account_id !== "purchase-fixture") throw new Error();
  return { name: name as string, args };
}

export async function simulatorSession(
  invoke: (name: string, args: Record<string, unknown>) => Promise<unknown>
) {
  const id = randomUUID();
  const server = createServer(async (req, res) => {
    res.setHeader("Cache-Control", "no-store");
    res.setHeader("Content-Type", "application/json");
    if (
      req.socket.remoteAddress !== "127.0.0.1" ||
      req.headers.host !== "127.0.0.1:" + req.socket.localPort ||
      req.headers.origin !== undefined ||
      req.method !== "POST" ||
      req.url !== "/call" ||
      req.headers["content-type"] !== "application/json" ||
      req.headers["x-payback-test"] !== id
    ) {
      res.writeHead(403).end("{}");
      return;
    }
    const call = await readCall(req).catch(() => undefined);
    if (!call) {
      res.writeHead(400).end("{}");
      return;
    }
    try {
      const result = await invoke(call.name, call.args);
      res.end(JSON.stringify(result ?? null));
    } catch (error) {
      res.writeHead(409).end(JSON.stringify({ code: purchaseErrorCode(error) }));
    }
  });
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  const address = server.address();
  if (!address || typeof address === "string") throw new Error("No Simulator test port");
  return {
    config: { port: address.port, id },
    close: () => new Promise<void>((resolve) => server.close(() => resolve()))
  };
}
