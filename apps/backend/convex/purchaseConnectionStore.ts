import { ConvexError, v } from "convex/values";
import {
  internalMutation,
  internalQuery,
  type MutationCtx,
  type QueryCtx
} from "./_generated/server";
import { type Doc, type Id } from "./_generated/dataModel";
import { assertAccountCanAcceptChanges, getCurrentUserOrThrow } from "./helpers";
import { checkRateLimit } from "./rateLimit";
import { bankDisconnectReason, bankImportAllowed, bankLinkConfig } from "./purchaseBankConfig";

const environment = v.union(v.literal("sandbox"), v.literal("production"));
const transaction = v.object({
  provider_transaction_id: v.string(),
  provider_account_id: v.string(),
  merchant: v.string(),
  description: v.string(),
  amount_minor: v.number(),
  unrounded_amount: v.optional(v.string()),
  currency_code: v.string(),
  date: v.string(),
  pending: v.boolean(),
  pending_transaction_id: v.optional(v.string()),
  excluded_reason: v.optional(v.string())
});

async function activeOwner(ctx: MutationCtx, ownerId: Id<"accounts">) {
  const owner = await ctx.db.get(ownerId);
  if (!owner) throw new ConvexError("This account is no longer available.");
  assertAccountCanAcceptChanges(owner);
  return owner;
}

export const authorize = internalMutation({
  args: {
    expected_account_id: v.string(),
    operation: v.union(v.literal("connect"), v.literal("refresh"), v.literal("disconnect"))
  },
  returns: v.id("accounts"),
  handler: async (ctx, args) => {
    const { user, identity } = await getCurrentUserOrThrow(ctx);
    if (user.id !== args.expected_account_id)
      throw new ConvexError("Your account changed. Reopen Purchases and try again.");
    await checkRateLimit(
      ctx,
      identity.subject,
      `purchases:${args.operation}`,
      args.operation === "connect" ? 3 : 10
    );
    return user._id;
  }
});

// Check at issue, claim and commit. An old link must not create a real connection
// after the approved account or the consent template has changed.
function currentConsent(
  session: Pick<
    Doc<"purchase_link_sessions">,
    "owner_id" | "environment" | "link_customization_name"
  >
) {
  if (session.environment === "sandbox")
    return bankImportAllowed(session.owner_id, session.environment);
  const config = bankLinkConfig(session.owner_id, session.environment);
  return config !== undefined && config.customization === session.link_customization_name;
}

export const storeLinkSession = internalMutation({
  args: {
    owner_id: v.id("accounts"),
    link_token: v.string(),
    link_customization_name: v.optional(v.string()),
    environment,
    expires_at: v.number()
  },
  returns: v.id("purchase_link_sessions"),
  handler: async (ctx, args) => {
    await activeOwner(ctx, args.owner_id);
    if (!currentConsent(args)) throw new ConvexError("Bank setup changed. Start again.");
    const pending = await ctx.db
      .query("purchase_link_sessions")
      .withIndex("by_owner_completed", (q) =>
        q.eq("owner_id", args.owner_id).eq("completed", false)
      )
      .take(6);
    if (pending.length >= 5)
      throw new ConvexError("Finish your existing bank connection or try again after it expires.");
    const connections = await ctx.db
      .query("purchase_connections")
      .withIndex("by_owner_source", (q) =>
        q.eq("owner_id", args.owner_id).eq("source_kind", undefined)
      )
      .take(21);
    if (
      connections.filter((c) => c.status !== "disconnected").length >= 10 ||
      connections.length >= 20
    )
      throw new ConvexError("This account has reached its bank connection limit. Contact support.");
    return await ctx.db.insert("purchase_link_sessions", {
      ...args,
      completed: false,
      created_at: Date.now()
    });
  }
});

export const listOwnerWork = internalQuery({
  args: { owner_id: v.id("accounts") },
  returns: v.any(),
  handler: async (ctx, args) => ({
    sessions: await ctx.db
      .query("purchase_link_sessions")
      .withIndex("by_owner_completed", (q) =>
        q.eq("owner_id", args.owner_id).eq("completed", false)
      )
      .take(5),
    connections: await ctx.db
      .query("purchase_connections")
      .withIndex("by_owner_source", (q) =>
        q.eq("owner_id", args.owner_id).eq("source_kind", undefined)
      )
      .take(21)
  })
});

export const claimLinkSession = internalMutation({
  args: {
    session_id: v.id("purchase_link_sessions"),
    lease: v.string(),
    before_exchange: v.optional(v.boolean())
  },
  returns: v.any(),
  handler: async (ctx, args) => {
    const session = await ctx.db.get(args.session_id);
    if (!session || session.completed) return null;
    const leased = (session.lease_expires_at ?? 0) > Date.now();
    if (args.before_exchange ? !leased || session.lease !== args.lease : leased) return null;
    const owner = await ctx.db.get(session.owner_id);
    if (
      !owner ||
      owner.status === "deleting" ||
      owner.status === "deleted" ||
      !currentConsent(session) ||
      session.expires_at + 6 * 60 * 60 * 1000 < Date.now()
    ) {
      await ctx.db.patch(session._id, {
        completed: true,
        link_token: "",
        lease: undefined,
        lease_expires_at: undefined
      });
      return null;
    }
    if (args.before_exchange) return session;
    await ctx.db.patch(session._id, {
      lease: args.lease,
      lease_expires_at: Date.now() + 120_000,
      last_polled_at: Date.now()
    });
    return session;
  }
});

export const releaseLinkSession = internalMutation({
  args: {
    session_id: v.id("purchase_link_sessions"),
    lease: v.string(),
    complete: v.optional(v.boolean())
  },
  returns: v.null(),
  handler: async (ctx, args) => {
    const session = await ctx.db.get(args.session_id);
    if (session?.lease === args.lease)
      await ctx.db.patch(session._id, {
        lease: undefined,
        lease_expires_at: undefined,
        ...(args.complete ? { completed: true, link_token: "" } : {})
      });
    return null;
  }
});

export const storeConnection = internalMutation({
  args: {
    session_id: v.id("purchase_link_sessions"),
    lease: v.string(),
    item_id: v.string(),
    access_token: v.string(),
    institution_name: v.string()
  },
  returns: v.id("purchase_connections"),
  handler: async (ctx, args) => {
    const session = await ctx.db.get(args.session_id);
    if (
      !session ||
      session.completed ||
      !currentConsent(session) ||
      session.lease !== args.lease ||
      (session.lease_expires_at ?? 0) <= Date.now()
    )
      throw new ConvexError("Bank connection expired. Start again.");
    await activeOwner(ctx, session.owner_id);
    const existingConnections = await ctx.db
      .query("purchase_connections")
      .withIndex("by_owner_source", (q) =>
        q.eq("owner_id", session.owner_id).eq("source_kind", undefined)
      )
      .take(21);
    if (
      existingConnections.length >= 20 ||
      existingConnections.filter((c) => c.status !== "disconnected").length >= 10
    ) {
      throw new ConvexError("This account has reached its bank connection limit. Contact support.");
    }
    const duplicate = await ctx.db
      .query("purchase_connections")
      .withIndex("by_item", (q) => q.eq("item_id", args.item_id))
      .take(2);
    if (duplicate.length) throw new ConvexError("This bank connection is already saved.");
    const now = Date.now();
    const connectionId = await ctx.db.insert("purchase_connections", {
      owner_id: session.owner_id,
      item_id: args.item_id,
      institution_name: args.institution_name,
      environment: session.environment,
      status: "active",
      generation: 1,
      created_at: session.created_at,
      updated_at: now
    });
    await ctx.db.insert("purchase_connection_secrets", {
      connection_id: connectionId,
      access_token: args.access_token
    });
    await ctx.db.patch(session._id, {
      completed: true,
      link_token: "",
      lease: undefined,
      lease_expires_at: undefined
    });
    return connectionId;
  }
});

const repairArgs = { owner_id: v.id("accounts"), connection_id: v.id("purchase_connections") };

export const repairCredential = internalQuery({
  args: repairArgs,
  returns: v.any(),
  handler: async (ctx, args) => {
    const connection = await ctx.db.get(args.connection_id);
    if (
      !connection ||
      connection.owner_id !== args.owner_id ||
      !bankImportAllowed(connection.owner_id, connection.environment) ||
      connection.source_kind === "receipt" ||
      connection.status !== "reauth_required"
    )
      return null;
    const owner = await ctx.db.get(connection.owner_id);
    if (!owner) return null;
    assertAccountCanAcceptChanges(owner);
    const secret = await ctx.db
      .query("purchase_connection_secrets")
      .withIndex("by_connection", (q) => q.eq("connection_id", connection._id))
      .unique();
    return secret ? { connection, access_token: secret.access_token } : null;
  }
});

export const finishRepair = internalMutation({
  args: {
    ...repairArgs,
    generation: v.number(),
    item_id: v.string(),
    disconnect_reason: v.optional(v.union(v.literal("revoked"), v.literal("consent")))
  },
  returns: v.boolean(),
  handler: async (ctx, args) => {
    await activeOwner(ctx, args.owner_id);
    const connection = await ctx.db.get(args.connection_id);
    if (
      !connection ||
      connection.owner_id !== args.owner_id ||
      !bankImportAllowed(connection.owner_id, connection.environment) ||
      connection.source_kind === "receipt" ||
      connection.status !== "reauth_required" ||
      connection.generation !== args.generation ||
      connection.item_id !== args.item_id
    )
      return false;
    if (args.disconnect_reason) {
      await disconnectBank(ctx, connection, args.disconnect_reason);
      return true;
    }
    await ctx.db.patch(connection._id, {
      status: "active",
      generation: connection.generation + 1,
      last_error: undefined,
      updated_at: Date.now()
    });
    return true;
  }
});

export const claimSync = internalMutation({
  args: { connection_id: v.id("purchase_connections"), lease: v.string() },
  returns: v.any(),
  handler: async (ctx, args) => {
    const connection = await ctx.db.get(args.connection_id);
    if (
      !connection ||
      connection.source_kind === "receipt" ||
      !bankImportAllowed(connection.owner_id, connection.environment) ||
      connection.status !== "active" ||
      (connection.sync_lease_expires_at ?? 0) > Date.now()
    )
      return null;
    const owner = await ctx.db.get(connection.owner_id);
    if (!owner || owner.status === "deleting" || owner.status === "deleted") return null;
    const secret = await ctx.db
      .query("purchase_connection_secrets")
      .withIndex("by_connection", (q) => q.eq("connection_id", connection._id))
      .unique();
    if (!secret) return null;
    await ctx.db.patch(connection._id, {
      sync_lease: args.lease,
      sync_lease_expires_at: Date.now() + 180_000,
      updated_at: Date.now()
    });
    return { connection, access_token: secret.access_token };
  }
});

async function fencedConnection(
  ctx: QueryCtx,
  args: { connection_id: Id<"purchase_connections">; generation: number; lease: string }
) {
  const connection = await ctx.db.get(args.connection_id);
  if (
    !connection ||
    connection.status !== "active" ||
    !bankImportAllowed(connection.owner_id, connection.environment) ||
    connection.generation !== args.generation ||
    connection.sync_lease !== args.lease ||
    (connection.sync_lease_expires_at ?? 0) <= Date.now()
  )
    return null;
  const owner = await ctx.db.get(connection.owner_id);
  if (!owner || owner.status === "deleting" || owner.status === "deleted") return null;
  return connection;
}

export const syncStillCurrent = internalQuery({
  args: { connection_id: v.id("purchase_connections"), generation: v.number(), lease: v.string() },
  returns: v.boolean(),
  handler: async (ctx, args) => (await fencedConnection(ctx, args)) !== null
});

export const applySyncChunk = internalMutation({
  args: {
    connection_id: v.id("purchase_connections"),
    generation: v.number(),
    lease: v.string(),
    transactions: v.array(transaction),
    removed: v.array(v.string())
  },
  returns: v.boolean(),
  handler: async (ctx, args) => {
    if (args.transactions.length + args.removed.length > 100)
      throw new Error("Purchase sync chunk limit exceeded");
    const connection = await fencedConnection(ctx, args);
    if (!connection) return false;
    const now = Date.now();
    for (const id of args.removed) {
      const existing = await ctx.db
        .query("imported_purchases")
        .withIndex("by_connection_transaction", (q) =>
          q.eq("connection_id", connection._id).eq("provider_transaction_id", id)
        )
        .unique();
      if (existing && !existing.removed)
        await ctx.db.patch(existing._id, {
          removed: true,
          revision: existing.revision + 1,
          updated_at: now
        });
    }
    for (const value of args.transactions) {
      if (
        !Number.isSafeInteger(value.amount_minor) ||
        (value.unrounded_amount !== undefined &&
          (!value.excluded_reason || value.amount_minor !== 0)) ||
        Math.abs(value.amount_minor) > 100_000_000_000 ||
        value.merchant.length > 200 ||
        value.description.length > 200
      )
        throw new Error("Invalid purchase");
      const existing = await ctx.db
        .query("imported_purchases")
        .withIndex("by_connection_transaction", (q) =>
          q
            .eq("connection_id", connection._id)
            .eq("provider_transaction_id", value.provider_transaction_id)
        )
        .unique();
      if (existing) {
        const fields = {
          ...value,
          unrounded_amount: value.unrounded_amount,
          excluded_reason: value.excluded_reason,
          pending_transaction_id: value.pending_transaction_id
        };
        const changed =
          existing.removed ||
          Object.entries(fields).some(
            ([key, entry]) => existing[key as keyof Doc<"imported_purchases">] !== entry
          );
        if (changed)
          await ctx.db.patch(existing._id, {
            ...fields,
            removed: false,
            revision: existing.revision + 1,
            updated_at: now
          });
      } else {
        await ctx.db.insert("imported_purchases", {
          ...value,
          owner_id: connection.owner_id,
          connection_id: connection._id,
          removed: false,
          review_status: "new",
          revision: 1,
          created_at: now,
          updated_at: now
        });
      }
      // Posted transactions replace their pending predecessor even when the
      // provider's corresponding removed row arrives on a later page.
      if (value.pending_transaction_id && !value.pending) {
        const pending = await ctx.db
          .query("imported_purchases")
          .withIndex("by_connection_transaction", (q) =>
            q
              .eq("connection_id", connection._id)
              .eq("provider_transaction_id", value.pending_transaction_id!)
          )
          .unique();
        if (pending && !pending.removed)
          await ctx.db.patch(pending._id, {
            removed: true,
            revision: pending.revision + 1,
            updated_at: now
          });
      }
    }
    await ctx.db.patch(connection._id, { sync_lease_expires_at: now + 180_000 });
    return true;
  }
});

export const finishSync = internalMutation({
  args: {
    connection_id: v.id("purchase_connections"),
    generation: v.number(),
    lease: v.string(),
    cursor: v.optional(v.string()),
    error: v.optional(v.string()),
    disconnect_reason: v.optional(bankDisconnectReason),
    reauth: v.optional(v.boolean())
  },
  returns: v.boolean(),
  handler: async (ctx, args) => {
    const connection = await fencedConnection(ctx, args);
    if (!connection) return false;
    if (args.disconnect_reason) {
      await disconnectBank(ctx, connection, args.disconnect_reason);
      return true;
    }
    await ctx.db.patch(connection._id, {
      sync_lease: undefined,
      sync_lease_expires_at: undefined,
      updated_at: Date.now(),
      ...(args.cursor !== undefined
        ? { cursor: args.cursor, last_synced_at: Date.now(), last_error: undefined }
        : {}),
      ...(args.error ? { last_error: args.error.slice(0, 250) } : {}),
      ...(args.reauth ? { status: "reauth_required" as const } : {})
    });
    return true;
  }
});

// Revocation outside PayBack can surface while syncing or checking a repair.
// Call only after fencing that response against the current connection.
async function disconnectBank(
  ctx: MutationCtx,
  connection: Doc<"purchase_connections">,
  reason?: Doc<"purchase_connections">["disconnect_reason"]
) {
  const removedByProvider = reason === "revoked";
  const secret = await ctx.db
    .query("purchase_connection_secrets")
    .withIndex("by_connection", (q) => q.eq("connection_id", connection._id))
    .unique();
  if (removedByProvider && secret) await ctx.db.delete(secret._id);
  await ctx.db.patch(connection._id, {
    status: "disconnected",
    disconnect_reason: reason ?? connection.disconnect_reason,
    revocation_complete: removedByProvider || !secret ? true : undefined,
    generation: connection.generation + 1,
    sync_lease: undefined,
    sync_lease_expires_at: undefined,
    updated_at: Date.now(),
    last_error: undefined
  });
  return removedByProvider ? undefined : secret?.access_token;
}

export const beginDisconnect = internalMutation({
  args: { owner_id: v.id("accounts"), connection_id: v.id("purchase_connections") },
  returns: v.any(),
  handler: async (ctx, args) => {
    await activeOwner(ctx, args.owner_id);
    const connection = await ctx.db.get(args.connection_id);
    if (
      !connection ||
      connection.source_kind === "receipt" ||
      connection.owner_id !== args.owner_id
    )
      throw new ConvexError("Bank connection not found.");
    return { connection, access_token: await disconnectBank(ctx, connection) };
  }
});

export const getRevocation = internalMutation({
  args: { connection_id: v.id("purchase_connections") },
  returns: v.any(),
  handler: async (ctx, args) => {
    const connection = await ctx.db.get(args.connection_id);
    if (!connection || connection.status !== "disconnected" || connection.revocation_complete)
      return null;
    const secret = await ctx.db
      .query("purchase_connection_secrets")
      .withIndex("by_connection", (q) => q.eq("connection_id", connection._id))
      .unique();
    // Legacy disconnects have no completion marker. Retire them in the same bounded pass.
    await ctx.db.patch(connection._id, {
      updated_at: Date.now(),
      revocation_complete: secret ? undefined : true
    });
    return secret ? { connection, access_token: secret.access_token } : null;
  }
});

export const finishRevocation = internalMutation({
  args: { connection_id: v.id("purchase_connections"), access_token: v.string() },
  returns: v.null(),
  handler: async (ctx, args) => {
    const connection = await ctx.db.get(args.connection_id);
    if (connection?.status !== "disconnected") return null;
    const secret = await ctx.db
      .query("purchase_connection_secrets")
      .withIndex("by_connection", (q) => q.eq("connection_id", connection._id))
      .unique();
    if (secret && secret.access_token !== args.access_token) return null;
    if (secret) await ctx.db.delete(secret._id);
    await ctx.db.patch(connection._id, { revocation_complete: true });
    return null;
  }
});

export const backgroundWork = internalQuery({
  args: {},
  returns: v.any(),
  handler: async (ctx) => ({
    sessions: await ctx.db
      .query("purchase_link_sessions")
      .withIndex("by_completed_polled", (q) => q.eq("completed", false))
      .take(20),
    connections: await ctx.db
      .query("purchase_connections")
      .withIndex("by_source_status_updated", (q) =>
        q
          .eq("source_kind", undefined)
          .eq("status", "active")
          .lt("updated_at", Date.now() - 15 * 60_000)
      )
      .take(20),
    revocations: await ctx.db
      .query("purchase_connections")
      .withIndex("by_revocation", (q) =>
        q
          .eq("source_kind", undefined)
          .eq("status", "disconnected")
          .eq("revocation_complete", undefined)
          .lt("updated_at", Date.now() - 5 * 60_000)
      )
      .take(20)
  })
});
