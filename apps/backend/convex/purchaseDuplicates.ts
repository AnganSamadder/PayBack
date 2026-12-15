import type { Doc } from "./_generated/dataModel";
import type { QueryCtx } from "./_generated/server";

type Purchase = Doc<"imported_purchases">;

// Deliberately narrow: matching merchant/date/cents is a review signal, never proof
// that two transactions are one. Accounts exposed by a reconnected Item can change IDs.
function normalizedMerchant(purchase: Purchase) {
  return purchase.merchant.normalize("NFKC").trim().replace(/\s+/g, " ").toLowerCase();
}
export function purchaseReviewSignature(purchase: Purchase): string {
  return JSON.stringify([
    purchase.provider_transaction_id,
    purchase.provider_account_id,
    purchase.merchant,
    purchase.description,
    purchase.date,
    purchase.amount_minor,
    purchase.currency_code,
    purchase.pending,
    purchase.removed,
    purchase.excluded_reason ?? null
  ]);
}
function explicitlyDistinct(source: Purchase, candidate: Purchase) {
  const sourceSignature = purchaseReviewSignature(source);
  const candidateSignature = purchaseReviewSignature(candidate);
  return (
    source.distinct_reviews?.some(
      (review) =>
        review.purchase_id === candidate._id &&
        review.source_signature === sourceSignature &&
        review.candidate_signature === candidateSignature
    ) ||
    candidate.distinct_reviews?.some(
      (review) =>
        review.purchase_id === source._id &&
        review.source_signature === candidateSignature &&
        review.candidate_signature === sourceSignature
    )
  );
}
export function isDuplicateCandidate(source: Purchase, candidate: Purchase): boolean {
  return (
    source._id !== candidate._id &&
    source.owner_id === candidate.owner_id &&
    (source.connection_id !== candidate.connection_id ||
      source.source_kind === "receipt" ||
      candidate.source_kind === "receipt") &&
    !candidate.pending &&
    ((!candidate.removed && candidate.review_status === "new") ||
      candidate.review_status === "converted") &&
    !candidate.excluded_reason &&
    source.date === candidate.date &&
    source.amount_minor === candidate.amount_minor &&
    source.currency_code === candidate.currency_code &&
    normalizedMerchant(source).length > 0 &&
    normalizedMerchant(source) === normalizedMerchant(candidate)
  );
}
export async function unresolvedPurchaseDuplicates(ctx: QueryCtx, purchase: Purchase) {
  const rows = await ctx.db
    .query("imported_purchases")
    .withIndex("by_owner_date_amount", (q) =>
      q
        .eq("owner_id", purchase.owner_id)
        .eq("date", purchase.date)
        .eq("amount_minor", purchase.amount_minor)
        .eq("currency_code", purchase.currency_code)
    )
    .take(102);
  return {
    candidates: rows
      .slice(0, 101)
      .filter(
        (candidate) =>
          isDuplicateCandidate(purchase, candidate) && !explicitlyDistinct(purchase, candidate)
      ),
    has_more: rows.length > 101
  };
}
export async function assertPurchaseDuplicatesReviewed(ctx: QueryCtx, purchase: Purchase) {
  const review = await unresolvedPurchaseDuplicates(ctx, purchase);
  if (review.has_more)
    throw new Error(
      "Too many possible duplicates to review. Contact support before splitting this purchase."
    );
  if (review.candidates.length)
    throw new Error("Review possible duplicates before splitting this purchase.");
}
