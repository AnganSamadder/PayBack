"use node";

import { randomUUID } from "node:crypto";
import { ConvexError, v } from "convex/values";
import { action, internalAction, type ActionCtx } from "./_generated/server";
import { internal } from "./_generated/api";
import { type Doc, type Id } from "./_generated/dataModel";
import { bankLinkConfig } from "./purchaseBankConfig";
import {
  decryptProviderToken,
  encryptProviderToken,
  getPlaidConfig,
  hostedLinkResults,
  object,
  plaidRequest,
  purchaseAccountFilters,
  PurchaseProviderError,
  readTransactionUpdate,
  removePlaidItem,
  requiredString,
  type PlaidEnvironment
} from "./purchaseProvider";

const environment = v.union(v.literal("sandbox"), v.literal("production"));
type ConnectionCredential = { connection: Doc<"purchase_connections">; access_token: string };
type OwnerWork = {
  sessions: Doc<"purchase_link_sessions">[];
  connections: Doc<"purchase_connections">[];
};

function safeMessage(error: unknown) {
  return error instanceof PurchaseProviderError
    ? error.message
    : "The bank connection could not finish. Try again shortly.";
}

function publicError(error: unknown): never {
  if (error instanceof ConvexError) throw error;
  const providerCode = error instanceof PurchaseProviderError ? error.code : "UNAVAILABLE";
  const code =
    providerCode === "NOT_CONFIGURED"
      ? "PURCHASES_NOT_CONFIGURED"
      : providerCode === "ITEM_LOGIN_REQUIRED"
        ? "PURCHASES_REAUTH_REQUIRED"
        : providerCode === "SYNC_LIMIT"
          ? "PURCHASES_SYNC_LIMIT"
          : "PURCHASES_UNAVAILABLE";
  throw new ConvexError({ code, message: safeMessage(error) });
}

async function removeItem(encryptedToken: string, ownerId: string, selected: PlaidEnvironment) {
  const config = getPlaidConfig(selected);
  const token = decryptProviderToken(encryptedToken, `${ownerId}:access`);
  await removePlaidItem(config, token);
}

async function completeSession(
  ctx: ActionCtx,
  sessionId: Id<"purchase_link_sessions">
): Promise<Id<"purchase_connections"> | null> {
  const lease = randomUUID();
  const session: Doc<"purchase_link_sessions"> | null = await ctx.runMutation(
    internal.purchaseConnectionStore.claimLinkSession,
    { session_id: sessionId, lease }
  );
  if (!session) return null;
  let exchanged: string | undefined;
  let saved = false;
  try {
    const config = getPlaidConfig(session.environment);
    const linkToken = decryptProviderToken(session.link_token, `${session.owner_id}:link`);
    const results = hostedLinkResults(
      await plaidRequest(config, "/link/token/get", { link_token: linkToken })
    );
    if (!results.length) {
      // Give an expired authorization one final recovery poll, then reclaim
      // its connection slot rather than blocking new attempts for six hours.
      if (session.expires_at <= Date.now()) {
        await ctx.runMutation(internal.purchaseConnectionStore.releaseLinkSession, {
          session_id: session._id,
          lease,
          complete: true
        });
      }
      return null;
    }
    const result = results[0]!;
    // Link may have completed while the owner revoked consent or cleared their data.
    const current = await ctx.runMutation(internal.purchaseConnectionStore.claimLinkSession, {
      session_id: sessionId,
      lease,
      before_exchange: true
    });
    if (!current) return null;
    const response = await plaidRequest(config, "/item/public_token/exchange", {
      public_token: result.public_token
    });
    exchanged = encryptProviderToken(
      requiredString(response.access_token),
      `${session.owner_id}:access`
    );
    const connectionId: Id<"purchase_connections"> = await ctx.runMutation(
      internal.purchaseConnectionStore.storeConnection,
      {
        session_id: session._id,
        lease,
        item_id: requiredString(response.item_id),
        access_token: exchanged,
        institution_name: result.institution_name
      }
    );
    saved = true;
    return connectionId;
  } catch (error) {
    if (
      !exchanged &&
      error instanceof PurchaseProviderError &&
      ["INVALID_LINK_TOKEN", "INVALID_PUBLIC_TOKEN"].includes(error.code)
    ) {
      await ctx.runMutation(internal.purchaseConnectionStore.releaseLinkSession, {
        session_id: session._id,
        lease,
        complete: true
      });
    }
    if (exchanged && !saved) {
      // No account connection survived. Revoke the orphan Item even when the
      // account was deleted during the external exchange.
      await ctx.scheduler.runAfter(0, internal.purchaseConnections.revokeDetached, {
        owner_id: session.owner_id,
        encrypted_access_token: exchanged,
        environment: session.environment
      });
      await ctx.runMutation(internal.purchaseConnectionStore.releaseLinkSession, {
        session_id: session._id,
        lease,
        complete: true
      });
    }
    throw error;
  } finally {
    await ctx.runMutation(internal.purchaseConnectionStore.releaseLinkSession, {
      session_id: session._id,
      lease
    });
  }
}

// Plaid can omit disclosure fields for clients without that capability. The
// published account picker still needs a visual check before enabling live Link.
function conflictingConsent(item: Record<string, unknown>): boolean {
  const purposes = item.consented_use_cases;
  if (
    purposes != null &&
    (!Array.isArray(purposes) ||
      purposes.length !== 1 ||
      purposes[0] !== "Track and manage your finances")
  )
    return true;
  return [item.consented_products, item.consented_data_scopes].some(
    (values) => values != null && (!Array.isArray(values) || !values.includes("transactions"))
  );
}

async function syncConnection(
  ctx: ActionCtx,
  connectionId: Id<"purchase_connections">
): Promise<boolean> {
  const lease = randomUUID();
  const work: ConnectionCredential | null = await ctx.runMutation(
    internal.purchaseConnectionStore.claimSync,
    { connection_id: connectionId, lease }
  );
  if (!work) return false;
  const scope = { connection_id: connectionId, generation: work.connection.generation, lease };
  try {
    const config = getPlaidConfig(work.connection.environment);
    const token = decryptProviderToken(work.access_token, `${work.connection.owner_id}:access`);
    if (config.environment === "production" && !work.connection.cursor) {
      const { item: data } = await plaidRequest(config, "/item/get", { access_token: token });
      const item = object(data);
      if (item.item_id !== work.connection.item_id) throw new Error("Unexpected bank connection");
      if (item.error !== null)
        throw new PurchaseProviderError(
          requiredString(object(item.error).error_code),
          "PayBack could not verify bank permissions. Refresh and try again."
        );
      if (conflictingConsent(item)) {
        const stopped = await ctx.runMutation(internal.purchaseConnectionStore.finishSync, {
          ...scope,
          disconnect_reason: "consent"
        });
        if (stopped) await retryRevocation(ctx, connectionId);
        return false;
      }
      if (!(await ctx.runQuery(internal.purchaseConnectionStore.syncStillCurrent, scope)))
        return false;
    }
    const update = await readTransactionUpdate(config, token, work.connection.cursor);
    if (!update.cursor) {
      // Plaid is still preparing the first window. Release the lease without
      // claiming a completed sync or erasing a previously committed cursor.
      await ctx.runMutation(internal.purchaseConnectionStore.finishSync, scope);
      return false;
    }
    // Fetch all pages first; retain the original cursor until every bounded
    // write succeeds. Replaying after interruption does not duplicate rows.
    for (let offset = 0; offset < update.removed.length; offset += 100) {
      const accepted = await ctx.runMutation(internal.purchaseConnectionStore.applySyncChunk, {
        ...scope,
        transactions: [],
        removed: update.removed.slice(offset, offset + 100)
      });
      if (!accepted) return false;
    }
    // Pending rows precede posted replacements, irrespective of provider order.
    const rows = update.transactions.sort((a, b) => Number(b.pending) - Number(a.pending));
    for (let offset = 0; offset < rows.length; offset += 100) {
      const accepted = await ctx.runMutation(internal.purchaseConnectionStore.applySyncChunk, {
        ...scope,
        transactions: rows.slice(offset, offset + 100),
        removed: []
      });
      if (!accepted) return false;
    }
    return await ctx.runMutation(internal.purchaseConnectionStore.finishSync, {
      ...scope,
      cursor: update.cursor
    });
  } catch (error) {
    const code = error instanceof PurchaseProviderError ? error.code : undefined;
    const unsupported = code === "ITEM_NOT_SUPPORTED";
    if (code === "ITEM_NOT_FOUND" || (unsupported && !work.connection.cursor)) {
      const stopped = await ctx.runMutation(internal.purchaseConnectionStore.finishSync, {
        ...scope,
        disconnect_reason: unsupported ? "unsupported" : "revoked"
      });
      // An unsupported first import must not leave a subscription running.
      if (stopped && unsupported) await retryRevocation(ctx, connectionId);
      return false;
    }
    const failure = unsupported
      ? new PurchaseProviderError("ITEM_LOGIN_REQUIRED", "Reconnect this account in Bank accounts.")
      : error;
    const accepted = await ctx.runMutation(internal.purchaseConnectionStore.finishSync, {
      ...scope,
      error: safeMessage(failure),
      reauth: failure instanceof PurchaseProviderError && failure.code === "ITEM_LOGIN_REQUIRED"
    });
    if (!accepted) return false;
    throw failure;
  }
}

async function finishRepair(
  ctx: ActionCtx,
  connection: Doc<"purchase_connections">,
  reason?: "revoked" | "consent"
): Promise<boolean> {
  const accepted = await ctx.runMutation(internal.purchaseConnectionStore.finishRepair, {
    owner_id: connection.owner_id,
    connection_id: connection._id,
    disconnect_reason: reason,
    generation: connection.generation,
    item_id: connection.item_id
  });
  if (accepted && reason === "consent") await retryRevocation(ctx, connection._id);
  return accepted && !reason;
}

// Link update mode retains the Item and cursor. Returning to the app alone isn't proof of repair.
async function checkRepair(
  ctx: ActionCtx,
  owner_id: Id<"accounts">,
  connection_id: Id<"purchase_connections">
): Promise<boolean> {
  const work: ConnectionCredential | null = await ctx.runQuery(
    internal.purchaseConnectionStore.repairCredential,
    { owner_id, connection_id }
  );
  if (!work) return false;
  const config = getPlaidConfig(work.connection.environment);
  try {
    const response = await plaidRequest(config, "/item/get", {
      access_token: decryptProviderToken(work.access_token, owner_id + ":access")
    });
    const item = object(response.item);
    if (item.item_id !== work.connection.item_id) return false;
    if (item.error === null) {
      const conflict = config.environment === "production" && conflictingConsent(item);
      return await finishRepair(ctx, work.connection, conflict ? "consent" : undefined);
    }
    if (object(item.error).error_code !== "ITEM_NOT_FOUND") return false;
  } catch (error) {
    if (!(error instanceof PurchaseProviderError) || error.code !== "ITEM_NOT_FOUND") throw error;
  }
  return await finishRepair(ctx, work.connection, "revoked");
}

export const createHostedLink = action({
  args: {
    expected_account_id: v.string(),
    connection_id: v.optional(v.id("purchase_connections"))
  },
  returns: v.object({ url: v.string() }),
  handler: async (ctx, args): Promise<{ url: string }> => {
    try {
      const ownerId: Id<"accounts"> = await ctx.runMutation(
        internal.purchaseConnectionStore.authorize,
        { expected_account_id: args.expected_account_id, operation: "connect" }
      );
      const repairArgs = args.connection_id
        ? { owner_id: ownerId, connection_id: args.connection_id }
        : undefined;
      const repair: ConnectionCredential | null = repairArgs
        ? await ctx.runQuery(internal.purchaseConnectionStore.repairCredential, repairArgs)
        : null;
      if (repairArgs && !repair) throw new ConvexError("This bank is not awaiting reconnection.");
      const config = bankLinkConfig(ownerId, repair?.connection.environment);
      if (!config)
        throw new PurchaseProviderError("NOT_CONFIGURED", "Bank linking is not configured.");
      if (!repair) {
        const existingWork: OwnerWork = await ctx.runQuery(
          internal.purchaseConnectionStore.listOwnerWork,
          { owner_id: ownerId }
        );
        for (const session of existingWork.sessions) {
          if (session.expires_at <= Date.now()) {
            const recoveredConnection = await completeSession(ctx, session._id);
            if (recoveredConnection) await syncConnection(ctx, recoveredConnection);
          }
        }
      }
      const completion = process.env.PLAID_COMPLETION_REDIRECT_URI;
      const response = await plaidRequest(config, "/link/token/create", {
        client_name: "PayBack",
        language: "en",
        country_codes: ["US"],
        ...(config.customization ? { link_customization_name: config.customization } : {}),
        user: { client_user_id: ownerId },
        ...(repair
          ? { access_token: decryptProviderToken(repair.access_token, ownerId + ":access") }
          : {
              products: ["transactions"],
              transactions: { days_requested: 30 },
              account_filters: purchaseAccountFilters
            }),
        hosted_link: {
          url_lifetime_seconds: 1800,
          ...(completion ? { completion_redirect_uri: completion } : {})
        }
      }).catch(async (error) => {
        if (repair && error instanceof PurchaseProviderError && error.code === "ITEM_NOT_FOUND")
          await finishRepair(ctx, repair.connection, "revoked");
        throw error;
      });
      const url = requiredString(response.hosted_link_url, 4000);
      const parsed = new URL(url);
      if (
        parsed.protocol !== "https:" ||
        parsed.username ||
        parsed.password ||
        parsed.port ||
        !(parsed.hostname === "plaid.com" || parsed.hostname.endsWith(".plaid.com"))
      )
        throw new Error("Unexpected bank connection URL");
      const expiration = Date.parse(requiredString(response.expiration));
      if (!Number.isFinite(expiration) || expiration <= Date.now())
        throw new Error("Expired bank connection");
      if (repair && repairArgs) {
        const current: ConnectionCredential | null = await ctx.runQuery(
          internal.purchaseConnectionStore.repairCredential,
          repairArgs
        );
        if (
          current?.connection.generation !== repair.connection.generation ||
          bankLinkConfig(ownerId, config.environment)?.customization !== config.customization
        )
          throw new ConvexError("Bank connection changed. Refresh before reconnecting.");
        return { url };
      }
      await ctx.runMutation(internal.purchaseConnectionStore.storeLinkSession, {
        owner_id: ownerId,
        link_token: encryptProviderToken(requiredString(response.link_token), `${ownerId}:link`),
        environment: config.environment,
        link_customization_name: config.customization,
        expires_at: Math.min(expiration, Date.now() + 1800_000)
      });
      return { url };
    } catch (error) {
      return publicError(error);
    }
  }
});

export const refresh = action({
  args: { expected_account_id: v.string() },
  returns: v.object({ synced: v.number() }),
  handler: async (ctx, args): Promise<{ synced: number }> => {
    try {
      const ownerId: Id<"accounts"> = await ctx.runMutation(
        internal.purchaseConnectionStore.authorize,
        { ...args, operation: "refresh" }
      );
      const initial: OwnerWork = await ctx.runQuery(
        internal.purchaseConnectionStore.listOwnerWork,
        { owner_id: ownerId }
      );
      let firstError: unknown;
      for (const session of initial.sessions) {
        try {
          await completeSession(ctx, session._id);
        } catch (error) {
          firstError ??= error;
        }
      }
      const work: OwnerWork = await ctx.runQuery(internal.purchaseConnectionStore.listOwnerWork, {
        owner_id: ownerId
      });
      let synced = 0;
      for (const connection of work.connections) {
        if (connection.status === "disconnected") continue;
        try {
          if (
            connection.status === "reauth_required" &&
            !(await checkRepair(ctx, ownerId, connection._id))
          )
            continue;
          if (await syncConnection(ctx, connection._id)) synced += 1;
        } catch (error) {
          firstError ??= error;
        }
      }
      if (firstError) throw firstError;
      return { synced };
    } catch (error) {
      return publicError(error);
    }
  }
});

export const disconnect = action({
  args: { expected_account_id: v.string(), connection_id: v.id("purchase_connections") },
  returns: v.object({ success: v.boolean() }),
  handler: async (ctx, args): Promise<{ success: boolean }> => {
    try {
      const ownerId: Id<"accounts"> = await ctx.runMutation(
        internal.purchaseConnectionStore.authorize,
        { expected_account_id: args.expected_account_id, operation: "disconnect" }
      );
      const work: { connection: Doc<"purchase_connections">; access_token?: string } =
        await ctx.runMutation(internal.purchaseConnectionStore.beginDisconnect, {
          owner_id: ownerId,
          connection_id: args.connection_id
        });
      if (work.access_token) {
        await removeItem(work.access_token, ownerId, work.connection.environment);
        await ctx.runMutation(internal.purchaseConnectionStore.finishRevocation, {
          connection_id: args.connection_id,
          access_token: work.access_token
        });
      }
      return { success: true };
    } catch (error) {
      return publicError(error);
    }
  }
});

export const pollSession = internalAction({
  args: { session_id: v.id("purchase_link_sessions") },
  returns: v.null(),
  handler: async (ctx, args) => {
    try {
      const connectionId = await completeSession(ctx, args.session_id);
      if (connectionId) await syncConnection(ctx, connectionId);
    } catch {
      /* next bounded poll retries */
    }
    return null;
  }
});

export const sync = internalAction({
  args: { connection_id: v.id("purchase_connections") },
  returns: v.null(),
  handler: async (ctx, args) => {
    try {
      await syncConnection(ctx, args.connection_id);
    } catch {
      /* safe error saved on connection */
    }
    return null;
  }
});

async function retryRevocation(ctx: ActionCtx, connection_id: Id<"purchase_connections">) {
  const work: ConnectionCredential | null = await ctx.runMutation(
    internal.purchaseConnectionStore.getRevocation,
    { connection_id }
  );
  if (!work) return;
  try {
    await removeItem(work.access_token, work.connection.owner_id, work.connection.environment);
    await ctx.runMutation(internal.purchaseConnectionStore.finishRevocation, {
      connection_id,
      access_token: work.access_token
    });
  } catch {
    /* credential stays private for scheduled retry */
  }
}

export const revoke = internalAction({
  args: { connection_id: v.id("purchase_connections") },
  returns: v.null(),
  handler: async (ctx, args) => {
    await retryRevocation(ctx, args.connection_id);
    return null;
  }
});

export const revokeDetached = internalAction({
  args: {
    owner_id: v.id("accounts"),
    encrypted_access_token: v.string(),
    environment,
    attempt: v.optional(v.number())
  },
  returns: v.null(),
  handler: async (ctx, args) => {
    try {
      await removeItem(args.encrypted_access_token, args.owner_id, args.environment);
    } catch {
      const attempt = (args.attempt ?? 0) + 1;
      // Encrypted scheduled arguments survive source/account deletion. Retry
      // daily after the initial backoff; no plaintext credential is logged.
      await ctx.scheduler.runAfter(
        Math.min(24 * 60 * 60_000, 60_000 * 2 ** Math.min(attempt, 10)),
        internal.purchaseConnections.revokeDetached,
        { ...args, attempt }
      );
    }
    return null;
  }
});

export const tick = internalAction({
  args: {},
  returns: v.null(),
  handler: async (ctx) => {
    const work: {
      sessions: Doc<"purchase_link_sessions">[];
      connections: Doc<"purchase_connections">[];
      revocations: Doc<"purchase_connections">[];
    } = await ctx.runQuery(internal.purchaseConnectionStore.backgroundWork, {});
    for (const session of work.sessions)
      await ctx.scheduler.runAfter(0, internal.purchaseConnections.pollSession, {
        session_id: session._id
      });
    for (const connection of work.connections)
      await ctx.scheduler.runAfter(0, internal.purchaseConnections.sync, {
        connection_id: connection._id
      });
    for (const connection of work.revocations)
      await ctx.scheduler.runAfter(0, internal.purchaseConnections.revoke, {
        connection_id: connection._id
      });
    return null;
  }
});
