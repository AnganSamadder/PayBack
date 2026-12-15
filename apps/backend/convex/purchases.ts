import { mutation, query, type MutationCtx, type QueryCtx } from "./_generated/server";
import { v } from "convex/values";
import type { Doc, Id } from "./_generated/dataModel";
import { bankDisconnectReason, bankLinkConfig } from "./purchaseBankConfig";
import { getCurrentUserOrThrow } from "./helpers";
import { assertExpectedActor } from "./financialContract";
import { makeFunctionReference } from "convex/server";
import {
  isDuplicateCandidate,
  purchaseReviewSignature,
  unresolvedPurchaseDuplicates
} from "./purchaseDuplicates";
export { assertPurchaseDuplicatesReviewed } from "./purchaseDuplicates";

const ownerArgs = { expected_account_id: v.optional(v.string()) };
const purchaseArgs = { ...ownerArgs, purchase_id: v.id("imported_purchases") };
const receiptItemValidator = v.object({
  id: v.string(),
  name: v.string(),
  amount_minor: v.number()
});
const receiptMetadata = {
  source_kind: v.optional(v.literal("receipt")),
  receipt_text: v.optional(v.string()),
  items: v.optional(v.array(receiptItemValidator)),
  tax_minor: v.optional(v.number()),
  tip_minor: v.optional(v.number()),
  discount_minor: v.optional(v.number())
};
const purchaseValidator = v.object({
  ...receiptMetadata,
  id: v.id("imported_purchases"),
  connection_id: v.id("purchase_connections"),
  merchant: v.string(),
  description: v.string(),
  amount_minor: v.number(),
  unrounded_amount: v.optional(v.string()),
  currency_code: v.string(),
  date: v.string(),
  pending: v.boolean(),
  excluded_reason: v.optional(v.string()),
  removed: v.boolean(),
  review_status: v.union(v.literal("new"), v.literal("dismissed"), v.literal("converted")),
  revision: v.number(),
  expense_id: v.optional(v.string()),
  updated_at: v.number()
});

export async function requireOwnedPurchase(
  ctx: QueryCtx | MutationCtx,
  purchaseId: Id<"imported_purchases">,
  expectedAccountId?: string,
  allowInactiveConnection = false
) {
  const { user } = await getCurrentUserOrThrow(ctx);
  assertExpectedActor(user, { expected_account_id: expectedAccountId });
  const purchase = await ctx.db.get(purchaseId);
  if (!purchase || purchase.owner_id !== user._id) throw new Error("Purchase not found");
  const connection = await ctx.db.get(purchase.connection_id);
  if (!connection || connection.owner_id !== user._id) throw new Error("Purchase not found");
  if (connection.status !== "active" && !purchase.expense_ref && !allowInactiveConnection)
    throw new Error("Reconnect this purchase account before splitting purchases");
  return { user, purchase, connection };
}

/** Imported amounts use safe integer cents; the historical expense contract remains unchanged. */
export function assertPurchaseCanConvert(purchase: Doc<"imported_purchases">): void {
  if (purchase.expense_ref || purchase.review_status === "converted")
    throw new Error("Purchase already converted to an expense");
  if (purchase.review_status !== "new")
    throw new Error("Purchase was dismissed; choose another purchase");
  if (purchase.excluded_reason) throw new Error(purchase.excluded_reason);
  if (purchase.unrounded_amount !== undefined) throw new Error("Only whole cents can be split.");
  if (
    purchase.pending ||
    purchase.removed ||
    purchase.currency_code !== "USD" ||
    !Number.isSafeInteger(purchase.amount_minor) ||
    purchase.amount_minor <= 0 ||
    purchase.amount_minor > 100_000_000_000
  )
    throw new Error("Only a posted USD purchase with a positive amount can become an expense");
}

/** Bounded private-data cleanup shared by clear-all and account deletion. */
export async function cleanupPurchasesPage(
  ctx: MutationCtx,
  ownerId: Id<"accounts">,
  cutoff = Number.MAX_SAFE_INTEGER
): Promise<number> {
  // Fence every pre-clear connection before any paginated cleanup can return.
  // Another device may still hold provider responses or a purchase review.
  const connectionsToFence = await ctx.db
    .query("purchase_connections")
    .withIndex("by_owner_created", (q) => q.eq("owner_id", ownerId).lte("created_at", cutoff))
    .take(23);
  // Twenty banks, one active receipt container, and at most one receipt container
  // already draining from an earlier clear operation.
  if (connectionsToFence.length > 22)
    throw new Error("Purchase connection cleanup requires maintenance");
  for (const connection of connectionsToFence) {
    if (connection.status !== "disconnected")
      await ctx.db.patch(connection._id, {
        status: "disconnected",
        generation: connection.generation + 1,
        sync_lease: undefined,
        sync_lease_expires_at: undefined,
        updated_at: Date.now()
      });
  }
  // At most five Hosted Link sessions can be pending. Fence all pre-cutoff authorizations
  // together so a held provider response cannot reconnect during a later cleanup page.
  const pendingSessions = await ctx.db
    .query("purchase_link_sessions")
    .withIndex("by_owner_completed_created", (q) =>
      q.eq("owner_id", ownerId).eq("completed", false).lte("created_at", cutoff)
    )
    .take(6);
  if (pendingSessions.length > 5)
    throw new Error("Purchase connection cleanup requires maintenance");
  for (const session of pendingSessions) await ctx.db.delete(session._id);
  if (pendingSessions.length) return pendingSessions.length;
  const sessions = await ctx.db
    .query("purchase_link_sessions")
    .withIndex("by_owner_created", (q) => q.eq("owner_id", ownerId).lte("created_at", cutoff))
    .take(4);
  for (const session of sessions) await ctx.db.delete(session._id);
  if (sessions.length) return sessions.length;
  const connection = await ctx.db
    .query("purchase_connections")
    .withIndex("by_owner_created", (q) => q.eq("owner_id", ownerId).lte("created_at", cutoff))
    .first();
  if (connection) {
    if (connection.status !== "disconnected")
      await ctx.db.patch(connection._id, {
        status: "disconnected",
        generation: connection.generation + 1,
        sync_lease: undefined,
        sync_lease_expires_at: undefined,
        updated_at: Date.now()
      });
    const purchases = await ctx.db
      .query("imported_purchases")
      .withIndex("by_connection", (q) => q.eq("connection_id", connection._id))
      .take(4);
    for (const purchase of purchases) await ctx.db.delete(purchase._id);
    if (purchases.length) return purchases.length;
    const secrets = await ctx.db
      .query("purchase_connection_secrets")
      .withIndex("by_connection", (q) => q.eq("connection_id", connection._id))
      .take(4);
    for (const secret of secrets) {
      // The encrypted token survives in the durable scheduled action until provider revocation.
      await ctx.scheduler.runAfter(
        0,
        makeFunctionReference<"action">("purchaseConnections:revokeDetached"),
        {
          owner_id: ownerId,
          encrypted_access_token: secret.access_token,
          environment: connection.environment
        }
      );
      await ctx.db.delete(secret._id);
    }
    if (secrets.length) return secrets.length;
    await ctx.db.delete(connection._id);
    return 1;
  }
  // Also drain orphaned rows left by an interrupted or historical disconnect.
  const purchases = await ctx.db
    .query("imported_purchases")
    .withIndex("by_owner_created", (q) => q.eq("owner_id", ownerId).lte("created_at", cutoff))
    .take(4);
  for (const purchase of purchases) await ctx.db.delete(purchase._id);
  return purchases.length;
}

async function purchaseResponse(ctx: QueryCtx, purchase: Doc<"imported_purchases">) {
  const expense = purchase.expense_ref ? await ctx.db.get(purchase.expense_ref) : null;
  return {
    source_kind: purchase.source_kind,
    receipt_text: purchase.receipt_text,
    items: purchase.items,
    tax_minor: purchase.tax_minor,
    tip_minor: purchase.tip_minor,
    discount_minor: purchase.discount_minor,
    id: purchase._id,
    connection_id: purchase.connection_id,
    merchant: purchase.merchant,
    description: purchase.description,
    amount_minor: purchase.amount_minor,
    unrounded_amount: purchase.unrounded_amount,
    currency_code: purchase.currency_code,
    date: purchase.date,
    pending: purchase.pending,
    excluded_reason: purchase.excluded_reason,
    removed: purchase.removed,
    review_status: purchase.review_status,
    revision: purchase.revision,
    expense_id: expense?.id,
    updated_at: purchase.updated_at
  };
}

export const list = query({
  args: { ...ownerArgs, cursor: v.optional(v.string()) },
  returns: v.object({
    bank_configured: v.boolean(),
    bank_environment: v.optional(v.union(v.literal("sandbox"), v.literal("production"))),
    connections: v.array(
      v.object({
        id: v.id("purchase_connections"),
        institution_name: v.string(),
        status: v.union(
          v.literal("active"),
          v.literal("reauth_required"),
          v.literal("disconnected")
        ),
        last_synced_at: v.optional(v.number()),
        disconnect_reason: v.optional(bankDisconnectReason),
        revocation_pending: v.optional(v.boolean())
      })
    ),
    purchases: v.array(purchaseValidator),
    has_more: v.boolean(),
    next_cursor: v.optional(v.string())
  }),
  handler: async (ctx, args) => {
    const { user } = await getCurrentUserOrThrow(ctx);
    assertExpectedActor(user, args);
    const connections = await ctx.db
      .query("purchase_connections")
      .withIndex("by_owner_source", (q) => q.eq("owner_id", user._id).eq("source_kind", undefined))
      .take(21);
    if (connections.length > 20) throw new Error("Purchase account limit exceeded");
    const purchases = await ctx.db
      .query("imported_purchases")
      .withIndex("by_owner_date", (q) => q.eq("owner_id", user._id))
      .order("desc")
      .paginate({ numItems: 200, cursor: args.cursor ?? null });
    const environment = bankLinkConfig(user._id)?.environment;
    return {
      bank_configured: environment !== undefined,
      bank_environment: environment,
      connections: connections.map((connection) => ({
        id: connection._id,
        institution_name: connection.institution_name,
        status: connection.status,
        last_synced_at: connection.last_synced_at,
        disconnect_reason: connection.disconnect_reason,
        revocation_pending:
          connection.status === "disconnected" && !connection.revocation_complete ? true : undefined
      })),
      purchases: await Promise.all(
        purchases.page.map((purchase) => purchaseResponse(ctx, purchase))
      ),
      has_more: !purchases.isDone,
      next_cursor: purchases.isDone ? undefined : purchases.continueCursor
    };
  }
});

export const get = query({
  args: purchaseArgs,
  returns: purchaseValidator,
  handler: async (ctx, args) => {
    const { purchase } = await requireOwnedPurchase(
      ctx,
      args.purchase_id,
      args.expected_account_id
    );
    return await purchaseResponse(ctx, purchase);
  }
});

export const dismiss = mutation({
  args: purchaseArgs,
  returns: v.null(),
  handler: async (ctx, args) => {
    const { purchase } = await requireOwnedPurchase(
      ctx,
      args.purchase_id,
      args.expected_account_id,
      true // Private dismissal is safe after disconnect; debt creation still requires active authorization.
    );
    if (!purchase.expense_ref && purchase.review_status !== "dismissed")
      await ctx.db.patch(purchase._id, {
        review_status: "dismissed",
        revision: purchase.revision + 1,
        updated_at: Date.now()
      });
    return null;
  }
});

/** Manual receipts share the private source and atomic expense-conversion lifecycle. */
export const createReceipt = mutation({
  args: {
    ...ownerArgs,
    request_id: v.string(),
    merchant: v.string(),
    date: v.string(),
    amount_minor: v.number(),
    receipt_text: v.string(),
    items: v.array(receiptItemValidator),
    tax_minor: v.number(),
    tip_minor: v.number(),
    discount_minor: v.number()
  },
  returns: purchaseValidator,
  handler: async (ctx, args) => {
    const { user } = await getCurrentUserOrThrow(ctx);
    assertExpectedActor(user, args);
    const boundedText = (value: string, max: number) =>
      value.trim().length > 0 && value.length <= max;
    const cents = (value: number, positive = false) =>
      Number.isSafeInteger(value) && value >= (positive ? 1 : 0) && value <= 100_000_000_000;
    const date = new Date(`${args.date}T00:00:00.000Z`);
    if (
      !boundedText(args.request_id, 200) ||
      !boundedText(args.merchant, 200) ||
      !/^\d{4}-\d{2}-\d{2}$/.test(args.date) ||
      !Number.isFinite(date.getTime()) ||
      date.toISOString().slice(0, 10) !== args.date ||
      args.receipt_text.length > 20_000 ||
      args.items.length < 1 ||
      args.items.length > 100 ||
      !cents(args.amount_minor, true) ||
      !cents(args.tax_minor) ||
      !cents(args.tip_minor) ||
      !cents(args.discount_minor) ||
      args.items.some(
        (item) =>
          !boundedText(item.id, 100) ||
          !boundedText(item.name, 200) ||
          !cents(item.amount_minor, true)
      ) ||
      new Set(args.items.map((item) => item.id)).size !== args.items.length
    )
      throw new Error("Invalid receipt. Check its date, items, and whole-cent amounts.");
    const total =
      args.items.reduce((sum, item) => sum + item.amount_minor, 0) +
      args.tax_minor +
      args.tip_minor -
      args.discount_minor;
    if (!Number.isSafeInteger(total) || total !== args.amount_minor)
      throw new Error("Receipt items and adjustments must equal its total.");
    const fields = {
      merchant: args.merchant.trim(),
      date: args.date,
      amount_minor: args.amount_minor,
      receipt_text: args.receipt_text,
      items: args.items.map((item) => ({
        id: item.id,
        name: item.name.trim(),
        amount_minor: item.amount_minor
      })),
      tax_minor: args.tax_minor,
      tip_minor: args.tip_minor,
      discount_minor: args.discount_minor
    };
    const previous = await ctx.db
      .query("imported_purchases")
      .withIndex("by_owner_receipt_request", (q) =>
        q.eq("owner_id", user._id).eq("receipt_request_id", args.request_id)
      )
      .unique();
    if (previous) {
      const previousItems = previous.items?.map((item) => [item.id, item.name, item.amount_minor]);
      const nextItems = fields.items.map((item) => [item.id, item.name, item.amount_minor]);
      if (
        JSON.stringify(previousItems) !== JSON.stringify(nextItems) ||
        Object.entries(fields).some(
          ([key, value]) => key !== "items" && previous[key as keyof typeof previous] !== value
        )
      )
        throw new Error("This receipt request was already used. Start a new receipt to change it.");
      return await purchaseResponse(ctx, previous);
    }
    const receiptConnections = await ctx.db
      .query("purchase_connections")
      .withIndex("by_owner_source", (q) => q.eq("owner_id", user._id).eq("source_kind", "receipt"))
      .take(3);
    let connection = receiptConnections.find((row) => row.status === "active");
    if (receiptConnections.length > 2)
      throw new Error("Receipt cleanup is in progress. Try again when it finishes.");
    const now = Date.now();
    if (!connection) {
      if (receiptConnections.length >= 2)
        throw new Error("Receipt cleanup is in progress. Try again when it finishes.");
      const id = await ctx.db.insert("purchase_connections", {
        owner_id: user._id,
        item_id: `receipt:${user._id}`,
        source_kind: "receipt",
        institution_name: "Receipts",
        environment: "sandbox",
        status: "active",
        generation: 1,
        created_at: now,
        updated_at: now
      });
      connection = (await ctx.db.get(id))!;
    }
    if (connection.status !== "active")
      throw new Error("Receipt cleanup is in progress. Try again when it finishes.");
    const id = await ctx.db.insert("imported_purchases", {
      ...fields,
      owner_id: user._id,
      connection_id: connection._id,
      source_kind: "receipt",
      receipt_request_id: args.request_id,
      provider_transaction_id: `receipt:${args.request_id}`,
      provider_account_id: "receipt",
      description: fields.merchant,
      currency_code: "USD",
      pending: false,
      removed: false,
      review_status: "new",
      revision: 1,
      created_at: now,
      updated_at: now
    });
    return await purchaseResponse(ctx, (await ctx.db.get(id))!);
  }
});

function sameBankTransaction(a: Doc<"imported_purchases">, b: Doc<"imported_purchases">) {
  return (
    a.source_kind !== "receipt" &&
    b.source_kind !== "receipt" &&
    a.provider_transaction_id === b.provider_transaction_id
  );
}

async function duplicateSource(ctx: QueryCtx, purchase: Doc<"imported_purchases">) {
  if (purchase.source_kind === "receipt") return "receipt" as const;
  const connection = await ctx.db.get(purchase.connection_id);
  if (connection?.owner_id !== purchase.owner_id || connection.status !== "active")
    return "inactive_bank" as const;
  return "bank" as const;
}

export const duplicateCandidates = query({
  args: purchaseArgs,
  returns: v.object({
    purchase_revision: v.number(),
    candidates: v.array(
      v.object({
        id: v.id("imported_purchases"),
        source: v.union(v.literal("receipt"), v.literal("bank"), v.literal("inactive_bank")),
        same_transaction: v.boolean(),
        merchant: v.string(),
        amount_minor: v.number(),
        currency_code: v.string(),
        date: v.string(),
        review_status: v.union(v.literal("new"), v.literal("dismissed"), v.literal("converted")),
        revision: v.number(),
        expense_id: v.optional(v.string())
      })
    ),
    has_more: v.boolean()
  }),
  handler: async (ctx, args) => {
    const { purchase } = await requireOwnedPurchase(
      ctx,
      args.purchase_id,
      args.expected_account_id
    );
    const review = await unresolvedPurchaseDuplicates(ctx, purchase);
    return {
      purchase_revision: purchase.revision,
      has_more: review.has_more,
      candidates: await Promise.all(
        review.candidates.map(async (candidate) => ({
          id: candidate._id,
          source: await duplicateSource(ctx, candidate),
          same_transaction: sameBankTransaction(purchase, candidate),
          merchant: candidate.merchant,
          amount_minor: candidate.amount_minor,
          currency_code: candidate.currency_code,
          date: candidate.date,
          review_status: candidate.review_status,
          revision: candidate.revision,
          expense_id: candidate.expense_ref
            ? (await ctx.db.get(candidate.expense_ref))?.id
            : undefined
        }))
      )
    };
  }
});

export const resolveDuplicate = mutation({
  args: {
    ...purchaseArgs,
    purchase_revision: v.number(),
    candidate_id: v.id("imported_purchases"),
    candidate_revision: v.number(),
    resolution: v.union(v.literal("distinct"), v.literal("duplicate"), v.literal("keep_selected"))
  },
  returns: purchaseValidator,
  handler: async (ctx, args) => {
    const { purchase } = await requireOwnedPurchase(
      ctx,
      args.purchase_id,
      args.expected_account_id
    );
    const candidate = await ctx.db.get(args.candidate_id);
    if (!candidate || candidate.owner_id !== purchase.owner_id)
      throw new Error("Purchase not found");
    if (
      purchase.revision !== args.purchase_revision ||
      candidate.revision !== args.candidate_revision
    )
      throw new Error("Purchase changed. Review it again before deciding.");
    assertPurchaseCanConvert(purchase);
    if (!isDuplicateCandidate(purchase, candidate))
      throw new Error("These purchases are no longer duplicate candidates.");
    if (args.resolution !== "distinct") {
      const discard = args.resolution === "keep_selected" ? candidate : purchase;
      if (discard === candidate) {
        assertPurchaseCanConvert(candidate);
      } else if (
        candidate.review_status === "new" &&
        (await duplicateSource(ctx, candidate)) === "inactive_bank"
      ) {
        throw new Error(
          "The matching bank account is inactive. Keep your selected purchase instead."
        );
      }
      await ctx.db.patch(discard._id, {
        review_status: "dismissed",
        revision: discard.revision + 1,
        updated_at: Date.now()
      });
    } else {
      if (sameBankTransaction(purchase, candidate))
        throw new Error(
          "The bank identifies these as the same transaction. Dismiss the duplicate instead."
        );
      const reviews = (purchase.distinct_reviews ?? []).filter(
        (review) => review.purchase_id !== candidate._id
      );
      if (reviews.length >= 100) throw new Error("Too many duplicate decisions. Contact support.");
      await ctx.db.patch(purchase._id, {
        distinct_reviews: [
          ...reviews,
          {
            purchase_id: candidate._id,
            source_signature: purchaseReviewSignature(purchase),
            candidate_signature: purchaseReviewSignature(candidate)
          }
        ]
      });
    }
    return await purchaseResponse(ctx, (await ctx.db.get(purchase._id))!);
  }
});
