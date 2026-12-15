import { assertGroupHistoryReady } from "./groupHistory";
import { validateExpenseMoney } from "./moneyValidation";
import {
  assertPurchaseCanConvert,
  assertPurchaseDuplicatesReviewed,
  cleanupPurchasesPage,
  requireOwnedPurchase
} from "./purchases";
import { findCanonicalDirectLedger } from "./directLedger";
import {
  assertFinancialContract,
  assertExpectedActor,
  assertMemberFinancialContract,
  requiresCurrentFinancialContract,
  resolveLiveAccountForMember
} from "./financialContract";
import {
  internalMutation,
  mutation,
  query,
  type MutationCtx,
  type QueryCtx
} from "./_generated/server";
import { internal } from "./_generated/api";
import { paginationOptsValidator } from "convex/server";
import { Doc, Id } from "./_generated/dataModel";
import { v, type Infer } from "convex/values";
import {
  deriveExpenseFinancialIdentityMap,
  deriveOwnerScopedFinancialIdentityMap,
  createExpenseIdentityResolutionCache,
  type ExpenseIdentityResolutionCache,
  canonicalizeExpenseParticipantLinks,
  resolveAuthoritativeExpenseOwnerAccount,
  assertAccountCanAcceptChanges,
  getCurrentUserOrThrow,
  isAccountDeletionFenced,
  resolveActiveExpenseParticipantAccounts
} from "./helpers";
import { checkRateLimit } from "./rateLimit";
import {
  findAccountByAuthIdOrDocId,
  findAccountByMemberId,
  normalizeMemberId,
  normalizeMemberIds
} from "./identity";
import { getOwnerEquivalentMemberIds } from "./aliases";
import { resolveProvenFriendLink } from "./friendLinkProvenance";
import {
  applyExpenseWriteBatch,
  deleteUserExpenseRowWithRevision,
  type ExpenseWriteOperation,
  MAX_EXPENSE_VIEWERS,
  MAX_EXPENSE_WRITE_OPERATIONS
} from "./expenseWrites";
import { insertGroupWithVisibility } from "./groupVisibility";
import {
  getAccountSyncRevision,
  MAX_SYNC_PAGE_SIZE,
  requireExpectedSyncRevision,
  requireRevisionForContinuation,
  requireSafeSyncPageSize,
  requireSyncMaterializationReady,
  syncV2NotReadyError
} from "./syncState";
import { USER_EXPENSE_REFS_MATERIALIZATION_KEY } from "./migrations/userExpenseRefs";

const financialArgs = {
  financial_contract_version: v.optional(v.number()),
  expected_account_id: v.optional(v.string()),
  expected_account_email: v.optional(v.string())
};
function assertExpenseFinancialContract(expense: Doc<"expenses">, version?: number): void {
  if ((version ?? 0) < 2 && requiresCurrentFinancialContract(expense))
    throw new Error("FINANCIAL_CONTRACT_UPGRADE_REQUIRED");
}
async function canReadExpense(
  ctx: any,
  user: Doc<"accounts">,
  expense: Doc<"expenses">,
  version?: number,
  cache: ExpenseIdentityResolutionCache = createExpenseIdentityResolutionCache()
): Promise<boolean> {
  if (expense.has_restored_history && expense.group_ref) {
    const group = await ctx.db.get(expense.group_ref);
    if (group) await assertGroupHistoryReady(ctx, group, user, undefined, expense.id);
  }
  await assertMemberFinancialContract(
    ctx,
    [
      expense.paid_by_member_id,
      ...expense.involved_member_ids,
      ...expense.splits.map((split) => split.member_id)
    ],
    version,
    expense.owner_id
  );
  if (expense.currency_code !== undefined && (version ?? 0) < 2)
    throw new Error("FINANCIAL_CONTRACT_UPGRADE_REQUIRED");
  // Check both raw identities and owner-local targets before filtering access.
  // A pending global claim may otherwise hide a row before its projection is gated.
  await deriveExpenseFinancialIdentityMap(ctx, expense, cache);
  if (await isExpenseAttachedToDeletingGroup(ctx, expense)) return false;
  const authorized = (
    await resolveActiveExpenseParticipantAccounts(ctx, expense, new Set(), cache, user._id)
  ).some((account) => account._id === user._id);
  if (authorized) assertExpenseFinancialContract(expense, version);
  return authorized;
}

type ExpenseResponse = Doc<"expenses"> & { financial_identity_map: Record<string, string> };
async function expenseResponse(
  ctx: Pick<QueryCtx, "db">,
  expense: Doc<"expenses">,
  cache?: ExpenseIdentityResolutionCache
): Promise<ExpenseResponse> {
  return {
    ...expense,
    financial_identity_map: await deriveExpenseFinancialIdentityMap(ctx, expense, cache)
  };
}

function assertExpenseArgumentBounds(args: {
  involved_member_ids: readonly string[];
  splits: readonly unknown[];
  participant_member_ids: readonly string[];
  participants: readonly unknown[];
  subexpenses?: readonly unknown[];
}): void {
  if (
    args.involved_member_ids.length > MAX_EXPENSE_VIEWERS ||
    args.splits.length > MAX_EXPENSE_VIEWERS ||
    args.participant_member_ids.length > MAX_EXPENSE_VIEWERS ||
    args.participants.length > MAX_EXPENSE_VIEWERS
  ) {
    throw new Error(`Expenses support at most ${MAX_EXPENSE_VIEWERS} participants`);
  }
  if ((args.subexpenses?.length ?? 0) > MAX_EXPENSE_WRITE_OPERATIONS) {
    throw new Error(`Expenses support at most ${MAX_EXPENSE_WRITE_OPERATIONS} subexpenses`);
  }
}

async function resolveExpenseViewerAccountIds(
  ctx: any,
  expense: Parameters<typeof resolveActiveExpenseParticipantAccounts>[1],
  excludedAccountIds: ReadonlySet<string> = new Set()
): Promise<Id<"accounts">[]> {
  const accounts = await resolveActiveExpenseParticipantAccounts(ctx, expense, excludedAccountIds);
  if (accounts.length > MAX_EXPENSE_VIEWERS) {
    throw new Error(`Expenses support at most ${MAX_EXPENSE_VIEWERS} viewers`);
  }
  return accounts.map((account) => account._id);
}

async function getCurrentUser(ctx: any) {
  return await getCurrentUserOrThrow(ctx);
}

function isEligibleDirectFriendRecord(friend: any): boolean {
  const normalizedStatus =
    typeof friend.status === "string" ? friend.status.trim().toLowerCase() : undefined;
  if (
    ["rejected", "pending", "ghost"].includes(normalizedStatus ?? "") ||
    friend.link_state === "ghost"
  )
    return false;
  // Backward-compatible acceptance:
  // - explicit friend/accepted/manual rows
  // - linked-account rows
  // - legacy rows without status (including accidental empty-string status writes)
  return (
    normalizedStatus === "friend" ||
    normalizedStatus === "accepted" ||
    normalizedStatus === "manual" ||
    !normalizedStatus
  );
}

function intersects(lhs: Set<string>, rhs: Set<string>): boolean {
  for (const value of lhs) {
    if (rhs.has(value)) return true;
  }
  return false;
}

async function buildUserEquivalentMemberIds(
  db: MutationCtx["db"],
  user: Doc<"accounts">
): Promise<Set<string>> {
  const equivalentIds = new Set<string>();
  for (const seed of [user.member_id, ...(user.alias_member_ids ?? [])]) {
    if (!seed) continue;
    const account = await resolveLiveAccountForMember({ db }, seed);
    if (account?._id === user._id) equivalentIds.add(normalizeMemberId(seed));
  }
  return equivalentIds;
}

function isGroupOwner(group: any, user: any): boolean {
  return (
    group.owner_id === user._id ||
    group.owner_email === user.email ||
    group.owner_account_id === user.id
  );
}

function isGroupMember(group: any, memberIds: Set<string>): boolean {
  return group.members.some((member: any) => memberIds.has(normalizeMemberId(member.id)));
}

function isExpenseOwner(expense: any, user: any): boolean {
  return (
    expense.owner_id === user._id ||
    expense.owner_email === user.email ||
    expense.owner_account_id === user.id
  );
}

async function requireGroupAccess(
  ctx: any,
  user: any,
  group: any,
  precomputedEquivalentIds?: Set<string>
): Promise<Set<string>> {
  await assertGroupHistoryReady(ctx, group, user);
  await resolveAuthoritativeExpenseOwnerAccount(ctx, group);
  const callerEquivalentIds =
    precomputedEquivalentIds ?? (await buildUserEquivalentMemberIds(ctx.db, user));
  for (const id of [...callerEquivalentIds])
    for (const equivalent of await getOwnerEquivalentMemberIds(ctx, group.owner_email, id))
      callerEquivalentIds.add(equivalent);
  if (!isGroupOwner(group, user) && !isGroupMember(group, callerEquivalentIds)) {
    throw new Error("Forbidden: group access denied");
  }
  return callerEquivalentIds;
}

async function requireGroupByClientIdWithAccess(
  ctx: any,
  user: any,
  groupId: string,
  precomputedEquivalentIds?: Set<string>
): Promise<{ group: any; callerEquivalentIds: Set<string> }> {
  const group = await ctx.db
    .query("groups")
    .withIndex("by_client_id", (q: any) => q.eq("id", groupId))
    .unique();
  if (!group) {
    throw new Error("Group not found");
  }
  const callerEquivalentIds = await requireGroupAccess(ctx, user, group, precomputedEquivalentIds);
  return { group, callerEquivalentIds };
}

async function isExpenseAttachedToDeletingGroup(
  ctx: any,
  expense: Doc<"expenses">
): Promise<boolean> {
  const group = expense.group_ref
    ? await ctx.db.get(expense.group_ref)
    : await ctx.db
        .query("groups")
        .withIndex("by_client_id", (query: any) => query.eq("id", expense.group_id))
        .unique();
  return group?.deletion_token !== undefined;
}

function normalizeLinkedAccountId(value: string | undefined): string | undefined {
  if (typeof value !== "string") return undefined;
  const trimmed = value.trim();
  return trimmed.length > 0 ? trimmed : undefined;
}

function normalizeLinkedAccountEmail(value: string | undefined): string | undefined {
  if (typeof value !== "string") return undefined;
  const trimmed = value.trim().toLowerCase();
  return trimmed.length > 0 ? trimmed : undefined;
}

function canonicalizeMembers(values: string[]): string[] {
  return [...values.map((value) => normalizeMemberId(value))].sort();
}

function canonicalizeParticipantMembers(values: any[]): string[] {
  return [...values.map((value) => normalizeMemberId(String(value)))].sort();
}

function canonicalizeParticipants(values: any[]): string {
  const canonical = values
    .map((participant) => ({
      member_id: normalizeMemberId(participant.member_id),
      name: participant.name,
      linked_account_id: normalizeLinkedAccountId(participant.linked_account_id),
      linked_account_email: normalizeLinkedAccountEmail(participant.linked_account_email)
    }))
    .sort((a, b) => {
      if (a.member_id !== b.member_id) return a.member_id.localeCompare(b.member_id);
      if (a.name !== b.name) return a.name.localeCompare(b.name);
      if ((a.linked_account_id ?? "") !== (b.linked_account_id ?? "")) {
        return (a.linked_account_id ?? "").localeCompare(b.linked_account_id ?? "");
      }
      return (a.linked_account_email ?? "").localeCompare(b.linked_account_email ?? "");
    });
  return JSON.stringify(canonical);
}

function canonicalizeSubexpenses(subexpenses: any[] | undefined): string {
  if (!subexpenses || subexpenses.length === 0) return "[]";
  const canonical = [...subexpenses]
    .map((subexpense) => ({ id: subexpense.id, amount: subexpense.amount }))
    .sort((a, b) => a.id.localeCompare(b.id));
  return JSON.stringify(canonical);
}

type ExpenseContextKind = "group" | "direct" | "grouped_individual";

const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

function canonicalizeUniqueMembers(values: string[]): string[] {
  return [...new Set(canonicalizeMembers(values))];
}

function inferExpenseContextKind(expense: any, group: any | null): ExpenseContextKind {
  if (expense?.context_kind === "grouped_individual") {
    return "grouped_individual";
  }
  if (expense?.context_kind === "direct" || group?.is_direct === true) {
    return "direct";
  }
  return "group";
}

function requireMatchingMemberSets(values: {
  involvedMemberIds: string[];
  participantMemberIds: string[];
  splitMemberIds: string[];
  participantRows: { member_id: string }[];
}) {
  const allInvolved = canonicalizeMembers(values.involvedMemberIds);
  const allParticipantIds = canonicalizeMembers(values.participantMemberIds);
  const allSplitIds = canonicalizeMembers(values.splitMemberIds);
  const allParticipantRowIds = canonicalizeMembers(
    values.participantRows.map((participant) => participant.member_id)
  );

  const hasDuplicateMembers =
    allInvolved.length !== new Set(allInvolved).size ||
    allParticipantIds.length !== new Set(allParticipantIds).size ||
    allSplitIds.length !== new Set(allSplitIds).size ||
    allParticipantRowIds.length !== new Set(allParticipantRowIds).size;

  if (hasDuplicateMembers) {
    throw new Error(
      "Grouped individual expense cannot contain duplicate participant, involved member, or split rows."
    );
  }

  const involved = canonicalizeUniqueMembers(values.involvedMemberIds);
  const participantIds = canonicalizeUniqueMembers(values.participantMemberIds);
  const splitIds = canonicalizeUniqueMembers(values.splitMemberIds);
  const participantRows = canonicalizeUniqueMembers(
    values.participantRows.map((participant) => participant.member_id)
  );

  const baseline = JSON.stringify(involved);
  const allMatch =
    baseline === JSON.stringify(participantIds) &&
    baseline === JSON.stringify(splitIds) &&
    baseline === JSON.stringify(participantRows);

  if (!allMatch) {
    throw new Error(
      "Grouped individual expense participants, involved members, and splits must describe the same member set."
    );
  }
}

type ExpenseParticipant = Doc<"expenses">["participants"][number];

export function expenseMemberIds(expense: Doc<"expenses">) {
  return normalizeMemberIds([
    expense.paid_by_member_id,
    ...expense.involved_member_ids,
    ...expense.participant_member_ids,
    ...expense.splits.map((split) => split.member_id),
    ...expense.participants.map((participant) => participant.member_id)
  ]);
}

async function prepareDeletionSafeExpenseParticipants(
  ctx: any,
  values: {
    existing: Doc<"expenses"> | null;
    participants: ExpenseParticipant[];
    referencedMemberIds: string[];
    inactiveMemberIds: Set<string>;
  }
) {
  const inactiveMemberIds = new Set(Array.from(values.inactiveMemberIds, normalizeMemberId));
  const existingMemberIds = new Set(
    values.existing ? expenseMemberIds(values.existing) : ([] as string[])
  );
  const existingAccountIds = new Set<string>();
  for (const memberId of existingMemberIds) {
    const account = await findAccountByMemberId(ctx.db, memberId);
    if (account) existingAccountIds.add(account.id);
  }

  const assertCanReference = (account: any, normalizedMemberId: string) => {
    if (!isAccountDeletionFenced(account)) return;
    const existed =
      existingMemberIds.has(normalizedMemberId) || existingAccountIds.has(String(account.id));
    if (!existed) assertAccountCanAcceptChanges(account);
    inactiveMemberIds.add(normalizedMemberId);
    if (account.member_id) inactiveMemberIds.add(normalizeMemberId(account.member_id));
  };

  for (const memberId of normalizeMemberIds(values.referencedMemberIds)) {
    const account = await findAccountByMemberId(ctx.db, memberId);
    assertCanReference(account, memberId);
  }

  const participants: ExpenseParticipant[] = [];
  for (const participant of values.participants) {
    const normalizedMemberId = normalizeMemberId(participant.member_id);
    let account = participant.linked_account_id
      ? await findAccountByAuthIdOrDocId(ctx.db, participant.linked_account_id)
      : null;
    if (!account && participant.linked_account_email?.trim()) {
      account = await ctx.db
        .query("accounts")
        .withIndex("by_email", (q: any) =>
          q.eq("email", participant.linked_account_email!.trim().toLowerCase())
        )
        .unique();
    }
    account ??= await findAccountByMemberId(ctx.db, normalizedMemberId);
    assertCanReference(account, normalizedMemberId);

    if (inactiveMemberIds.has(normalizedMemberId) || isAccountDeletionFenced(account)) {
      participants.push({
        member_id: account?.member_id ? normalizeMemberId(account.member_id) : normalizedMemberId,
        name: "Deleted User"
      });
    } else {
      participants.push({ ...participant, member_id: normalizedMemberId });
    }
  }

  return { participants, inactiveMemberIds };
}

function computedSettledFromSplits(splits: { is_settled: boolean }[]) {
  return splits.length > 0 && splits.every((split) => split.is_settled);
}

async function loadExpenseByClientId(ctx: any, expenseId: string) {
  const expense = await ctx.db
    .query("expenses")
    .withIndex("by_client_id", (q: any) => q.eq("id", expenseId))
    .unique();

  if (!expense) {
    throw new Error("Expense not found");
  }

  return expense;
}

const expenseArgs = {
  financial_contract_version: v.optional(v.number()),
  expected_account_id: v.optional(v.string()),
  expected_account_email: v.optional(v.string()),
  currency_code: v.optional(v.string()),
  purchase_id: v.optional(v.id("imported_purchases")),
  purchase_revision: v.optional(v.number()),
  purchase_sources: v.optional(
    v.array(v.object({ id: v.id("imported_purchases"), revision: v.number() }))
  ),
  id: v.string(), // Client UUID
  context_kind: v.optional(
    v.union(v.literal("group"), v.literal("direct"), v.literal("grouped_individual"))
  ),
  group_id: v.string(),
  description: v.string(),
  notes: v.optional(v.union(v.string(), v.null())),
  date: v.number(),
  total_amount: v.number(),
  paid_by_member_id: v.string(),
  involved_member_ids: v.array(v.string()),
  splits: v.array(
    v.object({
      id: v.string(),
      member_id: v.string(),
      amount: v.number(),
      is_settled: v.boolean()
    })
  ),
  is_settled: v.boolean(),
  owner_email: v.optional(v.string()),
  owner_account_id: v.optional(v.string()),
  participant_member_ids: v.array(v.string()),
  participants: v.array(
    v.object({
      member_id: v.string(),
      name: v.string(),
      linked_account_id: v.optional(v.string()),
      linked_account_email: v.optional(v.string())
    })
  ),
  subexpenses: v.optional(
    v.array(
      v.object({
        id: v.string(),
        amount: v.number()
      })
    )
  ),
  is_payback_generated_mock_data: v.optional(v.boolean())
};
const expenseArgsValidator = v.object(expenseArgs);
type ExpenseCreateArgs = Infer<typeof expenseArgsValidator>;
function expenseIdentityShape(
  value: Pick<
    ExpenseCreateArgs,
    | "paid_by_member_id"
    | "involved_member_ids"
    | "participant_member_ids"
    | "participants"
    | "splits"
  >
): string {
  return JSON.stringify({
    payer: normalizeMemberId(value.paid_by_member_id),
    involved: canonicalizeMembers(value.involved_member_ids),
    participantIds: canonicalizeMembers(value.participant_member_ids),
    participants: canonicalizeMembers(value.participants.map((row) => row.member_id)),
    splits: value.splits
      .map((row) => ({ id: row.id, member_id: normalizeMemberId(row.member_id) }))
      .sort((a, b) => a.id.localeCompare(b.id))
  });
}

// Keep the single-source wire format. Combining is an explicit, bounded operation.
// All source checks, ledger creation and consumption share one Convex transaction.
async function reviewedPurchaseSources(
  ctx: MutationCtx,
  user: Doc<"accounts">,
  args: ExpenseCreateArgs
) {
  if (args.purchase_sources !== undefined) {
    if (
      args.purchase_id !== undefined ||
      args.purchase_revision !== undefined ||
      args.purchase_sources.length < 2 ||
      args.purchase_sources.length > 8
    )
      throw new Error("Choose between two and eight purchases to combine");
  } else if ((args.purchase_id === undefined) !== (args.purchase_revision === undefined)) {
    throw new Error("Refresh the purchase before saving");
  }
  const refs =
    args.purchase_sources ??
    (args.purchase_id ? [{ id: args.purchase_id, revision: args.purchase_revision! }] : []);
  const sources: Doc<"imported_purchases">[] = [];
  if (!refs.length) return sources;
  if (new Set(refs.map((ref) => ref.id)).size !== refs.length)
    throw new Error("Choose each purchase only once");
  for (const ref of refs) {
    const { purchase } = await requireOwnedPurchase(ctx, ref.id, args.expected_account_id);
    sources.push(purchase);
  }
  const saved = sources.find((row) => row.expense_ref)?.expense_ref;
  if (saved) {
    // An interrupted confirmation may retry the exact set in a different order. A
    // partial overlap must never look like a successful confirmation of new money.
    const prior = await ctx.db.get(saved);
    if (
      !prior ||
      prior.id !== args.id ||
      prior.owner_id !== user._id ||
      sources.some((row) => row.expense_ref !== saved)
    )
      throw new Error("Purchase already converted to an expense");
    const linked = await ctx.db
      .query("imported_purchases")
      .withIndex("by_owner_expense", (q) => q.eq("owner_id", user._id).eq("expense_ref", saved))
      .take(sources.length + 1);
    if (linked.length !== sources.length)
      throw new Error("Purchase already converted to an expense");
    return sources;
  }

  const transactions = new Set<string>();
  let total = 0;
  for (const [index, purchase] of sources.entries()) {
    assertPurchaseCanConvert(purchase);
    if (!Number.isSafeInteger(refs[index].revision) || refs[index].revision !== purchase.revision)
      throw new Error("Purchase changed; review the latest purchase before saving");
    if (transactions.has(purchase.provider_transaction_id))
      throw new Error("The same transaction cannot be included twice");
    transactions.add(purchase.provider_transaction_id);
    const related = await ctx.db
      .query("imported_purchases")
      .withIndex("by_owner_transaction", (q) =>
        q.eq("owner_id", user._id).eq("provider_transaction_id", purchase.provider_transaction_id)
      )
      .take(33);
    if (related.length > 32)
      throw new Error("Purchase identity requires maintenance before conversion");
    if (related.some((other) => other.expense_ref || other.review_status === "converted"))
      throw new Error("Purchase already converted to an expense");
    await assertPurchaseDuplicatesReviewed(ctx, purchase);
    total += purchase.amount_minor;
  }
  if (args.currency_code !== "USD" || args.total_amount !== total / 100)
    throw new Error("Purchase amount or currency changed; review it before saving");
  if ((await resolveLiveAccountForMember(ctx, args.paid_by_member_id))?._id !== user._id)
    throw new Error("Imported purchase payer must be the current account");
  return sources;
}

const expenseMutationDefinition = {
  args: expenseArgsValidator,
  handler: async (ctx: MutationCtx, args: Infer<typeof expenseArgsValidator>) => {
    const { identity, user } = await getCurrentUser(ctx);
    if (!user) throw new Error("User not found");

    assertExpectedActor(user, args);
    await assertFinancialContract(ctx, user, args.financial_contract_version);
    assertExpenseArgumentBounds(args);
    const sources = await reviewedPurchaseSources(ctx, user, args);
    if (sources[0]?.expense_ref) return sources[0].expense_ref;
    await checkRateLimit(ctx, identity.subject, "expenses:create", 10);
    const notesWereProvided = args.notes !== undefined;
    const trimmedNotes = args.notes?.trim();
    if (trimmedNotes && trimmedNotes.length > 2000) {
      throw new Error("Notes must be 2000 characters or fewer");
    }
    const normalizedNotes = trimmedNotes && trimmedNotes.length > 0 ? trimmedNotes : undefined;

    const existing = await ctx.db
      .query("expenses")
      .withIndex("by_client_id", (q) => q.eq("id", args.id))
      .unique();

    if (sources.length && existing) throw new Error("Expense already exists; use a new expense ID");

    if (existing) {
      if (
        (args.financial_contract_version ?? 0) < 2 &&
        requiresCurrentFinancialContract(existing) &&
        !(await canReadExpense(ctx, user, existing, 2))
      )
        throw new Error("Forbidden: expense access denied");
      assertExpenseFinancialContract(existing, args.financial_contract_version);
      await deriveExpenseFinancialIdentityMap(ctx, existing);
      if (
        existing.has_restored_history &&
        existing.owner_id !== user._id &&
        !(await canReadExpense(ctx, user, existing, args.financial_contract_version))
      )
        throw new Error("Forbidden: expense access denied");
    }
    if (!existing) validateExpenseMoney(args, "authoring");
    if (!existing && (args.financial_contract_version ?? 0) < 2)
      throw new Error("FINANCIAL_CONTRACT_UPGRADE_REQUIRED");
    // A borrowed group's local aliases belong to its owner. Resolve new authored rows
    // before they become the caller's expense; never rewrite existing historical rows.
    if (
      args.context_kind !== "grouped_individual" &&
      (!existing || expenseIdentityShape(args) !== expenseIdentityShape(existing))
    ) {
      const authoringGroup = await ctx.db
        .query("groups")
        .withIndex("by_client_id", (q) => q.eq("id", args.group_id))
        .unique();
      if (authoringGroup) {
        await requireGroupAccess(ctx, user, authoringGroup);
        const map = await deriveOwnerScopedFinancialIdentityMap(ctx, authoringGroup, [
          args.paid_by_member_id,
          ...args.involved_member_ids,
          ...args.participant_member_ids,
          ...args.participants.map((row) => row.member_id),
          ...args.splits.map((row) => row.member_id)
        ]);
        const member = (id: string) => map[normalizeMemberId(id)] ?? normalizeMemberId(id);
        const mapped = {
          ...args,
          paid_by_member_id: member(args.paid_by_member_id),
          involved_member_ids: args.involved_member_ids.map(member),
          participant_member_ids: args.participant_member_ids.map(member),
          participants: args.participants.map((row) => ({
            ...row,
            member_id: member(row.member_id)
          })),
          splits: args.splits.map((row) => ({ ...row, member_id: member(row.member_id) }))
        };
        // A retry may carry the original raw group IDs after its first write succeeded.
        // Accept that projection only if it exactly matches the already persisted identities.
        if (!existing || expenseIdentityShape(mapped) === expenseIdentityShape(existing))
          args = mapped;
      }
    }
    if (existing) validateExpenseMoney(args, "metadata", existing);
    await assertMemberFinancialContract(
      ctx,
      [...args.involved_member_ids, args.paid_by_member_id],
      args.financial_contract_version
    );
    if (!existing && (args.financial_contract_version ?? 0) < 2)
      throw new Error("FINANCIAL_CONTRACT_UPGRADE_REQUIRED");
    if (args.owner_account_id && args.owner_account_id !== user.id && !existing)
      throw new Error("Owner identity mismatch");
    if (
      args.owner_email &&
      args.owner_email.toLowerCase() !== user.email.toLowerCase() &&
      !existing
    )
      throw new Error("Owner identity mismatch");
    const normalizedPaidBy = normalizeMemberId(args.paid_by_member_id);
    const normalizedInvolved = normalizeMemberIds(args.involved_member_ids);
    const normalizedSplits = args.splits.map((split: any) => ({
      ...split,
      member_id: normalizeMemberId(split.member_id)
    }));
    const normalizedParticipantMemberIds = normalizeMemberIds(args.participant_member_ids);
    const normalizedParticipantInput = args.participants.map((participant: any) => ({
      ...participant,
      member_id: normalizeMemberId(participant.member_id)
    }));
    const existingInactiveParticipantMemberIds = new Set(
      (existing?.inactive_participant_member_ids ?? []).map(normalizeMemberId)
    );
    const preparedParticipants = await prepareDeletionSafeExpenseParticipants(ctx, {
      existing,
      participants: await canonicalizeExpenseParticipantLinks(ctx, normalizedParticipantInput),
      referencedMemberIds: [
        normalizedPaidBy,
        ...normalizedInvolved,
        ...normalizedParticipantMemberIds,
        ...normalizedSplits.map((split: any) => split.member_id)
      ],
      inactiveMemberIds: existingInactiveParticipantMemberIds
    });
    const normalizedParticipants = await canonicalizeExpenseParticipantLinks(
      ctx,
      preparedParticipants.participants
    );
    if (!existing)
      requireMatchingMemberSets({
        involvedMemberIds: normalizedInvolved,
        participantMemberIds: normalizedParticipantMemberIds,
        splitMemberIds: normalizedSplits.map((split: any) => split.member_id),
        participantRows: normalizedParticipants
      });
    if (!existing && !normalizedInvolved.includes(normalizedPaidBy))
      throw new Error("Expense payer must be one of the involved member IDs");
    const inactiveParticipantMemberIds = preparedParticipants.inactiveMemberIds;
    const requestedContextKind = args.context_kind;
    const existingGroup = existing?.group_ref ? await ctx.db.get(existing.group_ref) : null;
    const inferredExistingContextKind = existing
      ? inferExpenseContextKind(existing, existingGroup)
      : null;
    const requestedOrExistingContextKind =
      requestedContextKind ?? inferredExistingContextKind ?? null;
    const callerOwnsExistingExpense = existing ? isExpenseOwner(existing, user) : false;

    const linkedAccountCache = new Map<string, any | null>();
    const resolveLinkedAccount = async ({
      linkedAccountEmail,
      linkedAccountId,
      memberSeeds
    }: {
      linkedAccountEmail?: string;
      linkedAccountId?: string;
      memberSeeds: string[];
    }) => {
      const emailKey =
        typeof linkedAccountEmail === "string" && linkedAccountEmail.trim().length > 0
          ? linkedAccountEmail.trim().toLowerCase()
          : undefined;
      const authKey =
        typeof linkedAccountId === "string" && linkedAccountId.trim().length > 0
          ? linkedAccountId.trim()
          : undefined;
      const normalizedMemberSeeds = memberSeeds
        .filter((value): value is string => typeof value === "string" && value.trim().length > 0)
        .map((value) => normalizeMemberId(value));
      const memberSeedForCache = normalizedMemberSeeds[0];
      const cacheKey = emailKey
        ? `email:${emailKey}`
        : authKey
          ? `auth:${authKey}`
          : memberSeedForCache
            ? `member:${memberSeedForCache}`
            : undefined;

      if (cacheKey && linkedAccountCache.has(cacheKey)) {
        return linkedAccountCache.get(cacheKey) ?? null;
      }

      let linkedAccount: any = null;
      for (const seed of normalizedMemberSeeds) {
        linkedAccount = await findAccountByMemberId(ctx.db, seed);
        if (linkedAccount) break;
      }

      assertAccountCanAcceptChanges(linkedAccount);

      if (cacheKey) {
        linkedAccountCache.set(cacheKey, linkedAccount ?? null);
      }
      return linkedAccount;
    };

    const buildParticipantEmails = async ({
      participants,
      involvedMemberIds,
      inactiveMemberIds = new Set()
    }: {
      participants: {
        member_id: string;
        name: string;
        linked_account_id?: string;
        linked_account_email?: string;
      }[];
      involvedMemberIds: string[];
      inactiveMemberIds?: ReadonlySet<string>;
    }): Promise<string[]> => {
      const participantEmailSet = new Set<string>([user.email.toLowerCase()]);
      for (const participant of participants) {
        if (inactiveMemberIds.has(normalizeMemberId(participant.member_id))) continue;
        const participantAccount = await resolveLinkedAccount({
          linkedAccountEmail: participant.linked_account_email,
          linkedAccountId: participant.linked_account_id,
          memberSeeds: [participant.member_id]
        });
        if (participantAccount?.email) {
          participantEmailSet.add(String(participantAccount.email).trim().toLowerCase());
        }
      }
      for (const memberId of involvedMemberIds) {
        if (inactiveMemberIds.has(normalizeMemberId(memberId))) continue;
        const account = await findAccountByMemberId(ctx.db, memberId);
        assertAccountCanAcceptChanges(account);
        if (account?.email) {
          participantEmailSet.add(String(account.email).trim().toLowerCase());
        }
      }
      return Array.from(participantEmailSet);
    };

    const equivalentIdCache = new Map<string, Set<string>>();
    const getEquivalentIdSet = async (memberId: string): Promise<Set<string>> => {
      const normalized = normalizeMemberId(memberId);
      const cached = equivalentIdCache.get(normalized);
      if (cached) return cached;

      const ids = await getOwnerEquivalentMemberIds(
        ctx,
        existing?.owner_email ?? user.email,
        normalized
      );
      const set = new Set(ids.map((id) => normalizeMemberId(id)));
      set.add(normalized);
      equivalentIdCache.set(normalized, set);
      return set;
    };
    const getLinkedAccountForFriend = async (friend: any) => {
      return (await resolveProvenFriendLink(ctx, friend))?.account ?? null;
    };
    const buildCurrentUserEquivalentIds = async (callerEquivalentIds: Set<string>) => {
      const currentUserEquivalentIds = new Set<string>();
      for (const selfId of callerEquivalentIds) {
        const selfEquivalentIds = await getEquivalentIdSet(selfId);
        for (const id of selfEquivalentIds) {
          currentUserEquivalentIds.add(id);
        }
      }
      return currentUserEquivalentIds;
    };
    const buildOwnerFriendIdentityRows = async () => {
      const ownerFriendRows = await ctx.db
        .query("account_friends")
        .withIndex("by_account_email", (q) =>
          q.eq("account_email", user.email.trim().toLowerCase())
        )
        .take(MAX_EXPENSE_WRITE_OPERATIONS + 1);
      if (ownerFriendRows.length > MAX_EXPENSE_WRITE_OPERATIONS) {
        throw new Error(
          `Direct expense validation supports at most ${MAX_EXPENSE_WRITE_OPERATIONS} friends`
        );
      }

      const ownerFriendIdentityRows: { friend: any; identityIds: Set<string> }[] = [];
      for (const friend of ownerFriendRows) {
        const identityIds = new Set<string>();
        const friendIdentitySeeds = [
          friend.member_id,
          ...(friend.local_alias_member_ids || [])
        ].filter((value): value is string => typeof value === "string" && value.length > 0);

        for (const seedId of friendIdentitySeeds) {
          const equivalentIds = await getEquivalentIdSet(seedId);
          for (const id of equivalentIds) {
            identityIds.add(id);
          }
        }

        const linkedAccount = await getLinkedAccountForFriend(friend);
        const linkedAccountSeeds = [
          linkedAccount?.member_id,
          ...(linkedAccount?.alias_member_ids || [])
        ].filter((value): value is string => typeof value === "string" && value.length > 0);

        for (const seedId of linkedAccountSeeds) {
          const equivalentIds = await getEquivalentIdSet(seedId);
          for (const id of equivalentIds) {
            identityIds.add(id);
          }
        }

        ownerFriendIdentityRows.push({ friend, identityIds });
      }

      return ownerFriendIdentityRows;
    };
    const validateGroupedIndividualParticipants = async ({
      participants,
      currentUserEquivalentIds
    }: {
      participants: {
        member_id: string;
        name: string;
        linked_account_id?: string;
        linked_account_email?: string;
      }[];
      currentUserEquivalentIds: Set<string>;
    }) => {
      if (participants.length === 0) {
        return;
      }

      const ownerFriendIdentityRows = await buildOwnerFriendIdentityRows();
      for (const participant of participants) {
        const memberEquivalentIds = await getEquivalentIdSet(participant.member_id);
        if (intersects(memberEquivalentIds, currentUserEquivalentIds)) {
          continue;
        }

        const matchingFriend = ownerFriendIdentityRows.find(
          ({ friend, identityIds }) =>
            isEligibleDirectFriendRecord(friend) && intersects(identityIds, memberEquivalentIds)
        );
        if (matchingFriend) {
          const registered = await findAccountByMemberId(ctx.db, participant.member_id);
          if (
            !registered ||
            (await resolveProvenFriendLink(ctx, matchingFriend.friend))?.account._id ===
              registered._id
          )
            continue;
        }

        throw new Error(
          `Cannot create grouped individual expense: Member ${participant.name || participant.member_id} is not a confirmed friend.`
        );
      }
    };

    let group: any = null;
    let callerEquivalentIds = await buildUserEquivalentMemberIds(ctx.db, user);
    let contextKind: ExpenseContextKind;

    if (requestedOrExistingContextKind === "grouped_individual") {
      contextKind = "grouped_individual";

      if (!UUID_PATTERN.test(args.group_id)) {
        throw new Error("Grouped individual expense group_id must be a UUID.");
      }
      if (!existing || existing.group_id !== args.group_id) {
        const collidingGroup = await ctx.db
          .query("groups")
          .withIndex("by_client_id", (q) => q.eq("id", args.group_id))
          .unique();
        if (collidingGroup) {
          throw new Error("Grouped individual expense group_id cannot match an existing group.");
        }
      }

      if (!existing)
        requireMatchingMemberSets({
          involvedMemberIds: normalizedInvolved,
          participantMemberIds: normalizedParticipantMemberIds,
          splitMemberIds: normalizedSplits.map((split: any) => split.member_id),
          participantRows: normalizedParticipants
        });

      if (
        !existing &&
        !normalizedInvolved.some((memberId: string) => callerEquivalentIds.has(memberId))
      ) {
        throw new Error("Grouped individual expense must include the current user.");
      }
      if (!existing && normalizedInvolved.length < 2) {
        throw new Error("Grouped individual expense must include at least two participants.");
      }

      const currentUserEquivalentIds = await buildCurrentUserEquivalentIds(callerEquivalentIds);
      const nonSelfParticipants = normalizedParticipants.filter(
        (participant) => !intersects(currentUserEquivalentIds, new Set([participant.member_id]))
      );
      if (!existing && nonSelfParticipants.length < 1) {
        throw new Error(
          "Grouped individual expense must include at least one non-self participant."
        );
      }
      if (!existing && !normalizedInvolved.includes(normalizedPaidBy)) {
        throw new Error("Expense payer must be one of the involved member IDs.");
      }

      if (!existing) {
        await validateGroupedIndividualParticipants({
          participants: nonSelfParticipants,
          currentUserEquivalentIds
        });
      } else if (callerOwnsExistingExpense) {
        const existingParticipantIds = canonicalizeUniqueMembers(
          existing.participant_member_ids ?? existing.involved_member_ids
        );
        const existingParticipantEquivalentSets = await Promise.all(
          existingParticipantIds.map((memberId) => getEquivalentIdSet(memberId))
        );
        const participantsNeedingValidation: typeof nonSelfParticipants = [];

        for (const participant of nonSelfParticipants) {
          const participantEquivalentIds = await getEquivalentIdSet(participant.member_id);
          const existedPreviously = existingParticipantEquivalentSets.some((equivalentIds) =>
            intersects(equivalentIds, participantEquivalentIds)
          );
          if (!existedPreviously) {
            participantsNeedingValidation.push(participant);
          }
        }

        await validateGroupedIndividualParticipants({
          participants: participantsNeedingValidation,
          currentUserEquivalentIds
        });
      }
    } else {
      const suppliedGroup = await ctx.db
        .query("groups")
        .withIndex("by_client_id", (q) => q.eq("id", args.group_id))
        .unique();
      if (suppliedGroup) await assertGroupHistoryReady(ctx, suppliedGroup, user);
      if (requestedContextKind === "direct" && suppliedGroup && !suppliedGroup.is_direct)
        throw new Error("Direct expenses require a direct group");
      const isDirectWrite =
        requestedContextKind === "direct" ||
        (!requestedContextKind && suppliedGroup?.is_direct === true);
      const directSelection =
        !existing && isDirectWrite
          ? await findCanonicalDirectLedger(ctx, user, normalizedInvolved)
          : null;
      if (directSelection?.group) await assertGroupHistoryReady(ctx, directSelection.group, user);
      if (directSelection?.group) args = { ...args, group_id: directSelection.group.id };
      if (
        existing &&
        requestedContextKind === "direct" &&
        existing.group_ref &&
        args.group_id !== existing.group_id
      ) {
        const requestedGroup = await ctx.db
          .query("groups")
          .withIndex("by_client_id", (q) => q.eq("id", args.group_id))
          .unique();
        if (requestedGroup) throw new Error("Expense group mismatch");
        args = { ...args, group_id: existing.group_id };
      }
      const existingGroupByClientId = await ctx.db
        .query("groups")
        .withIndex("by_client_id", (q) => q.eq("id", args.group_id))
        .unique();

      if (!existingGroupByClientId && !existing && requestedContextKind === "direct") {
        if (!UUID_PATTERN.test(args.group_id)) {
          throw new Error("Direct expense group_id must be a UUID.");
        }
        requireMatchingMemberSets({
          involvedMemberIds: normalizedInvolved,
          participantMemberIds: normalizedParticipantMemberIds,
          splitMemberIds: normalizedSplits.map((split: any) => split.member_id),
          participantRows: normalizedParticipants
        });
        if (normalizedInvolved.length !== 2 || normalizedParticipants.length !== 2) {
          throw new Error("Direct expenses must include exactly two participants.");
        }

        const currentUserEquivalentIds = await buildCurrentUserEquivalentIds(callerEquivalentIds);
        const participantIdentityRows = await Promise.all(
          normalizedParticipants.map(async (participant) => ({
            participant,
            identityIds: await getEquivalentIdSet(participant.member_id)
          }))
        );
        const currentUserRows = participantIdentityRows.filter(({ identityIds }) =>
          intersects(identityIds, currentUserEquivalentIds)
        );
        const counterpartyRows = participantIdentityRows.filter(
          ({ identityIds }) => !intersects(identityIds, currentUserEquivalentIds)
        );
        if (currentUserRows.length !== 1 || counterpartyRows.length !== 1) {
          throw new Error("Direct expenses must include the current user and one friend.");
        }

        const now = Date.now();
        const groupDocumentId = await insertGroupWithVisibility(ctx, {
          id: args.group_id,
          name: counterpartyRows[0].participant.name.trim() || "Direct expense",
          members: participantIdentityRows.map(({ participant, identityIds }) => ({
            id: participant.member_id,
            name: participant.name.trim() || "Unknown",
            is_current_user: intersects(identityIds, currentUserEquivalentIds) || undefined
          })),
          owner_email: user.email.trim().toLowerCase(),
          owner_account_id: user.id,
          owner_id: user._id,
          is_direct: true,
          is_payback_generated_mock_data: false,
          created_at: now,
          updated_at: now
        });
        group = await ctx.db.get(groupDocumentId);
        if (directSelection)
          await ctx.db.insert("direct_ledger_pairs", {
            pair_key: directSelection.pairKey,
            group_ref: groupDocumentId,
            created_at: now
          });
      } else {
        const groupAccess = await requireGroupByClientIdWithAccess(
          ctx,
          user,
          args.group_id,
          callerEquivalentIds
        );
        group = groupAccess.group;
        callerEquivalentIds = groupAccess.callerEquivalentIds;
      }

      if (!group) throw new Error("Group not found");
      if (group.deletion_token) throw new Error("Group deletion is in progress");
      assertAccountCanAcceptChanges(await ctx.db.get(group.owner_id as Id<"accounts">));
      contextKind =
        requestedContextKind === "grouped_individual"
          ? "grouped_individual"
          : requestedContextKind === "direct"
            ? "direct"
            : requestedContextKind === "group"
              ? "group"
              : group.is_direct
                ? "direct"
                : "group";

      if (contextKind === "direct" && !group.is_direct) {
        throw new Error("Direct expenses require a direct group.");
      }
      if (contextKind === "group" && group.is_direct) {
        throw new Error("Group expenses cannot target a direct group.");
      }

      for (const memberId of normalizedInvolved) {
        const ids = await getEquivalentIdSet(memberId);
        let allowed = false;
        for (const member of group.members)
          if (
            intersects(
              ids,
              new Set(await getOwnerEquivalentMemberIds(ctx, group.owner_email, member.id))
            )
          )
            allowed = true;
        if (!allowed && !existing)
          throw new Error("Expense participant is not a member of this group");
      }

      if (group.is_direct && !existing) {
        const currentUserEquivalentIds = await buildCurrentUserEquivalentIds(callerEquivalentIds);
        if (normalizedInvolved.length !== 2 || normalizedParticipants.length !== 2)
          throw new Error("Direct expenses must include exactly two participants");
        if (!normalizedInvolved.some((id) => currentUserEquivalentIds.has(id)))
          throw new Error("Direct expenses must include the current user and one friend");
        const groupMemberIdentityRows = await Promise.all(
          group.members.map(async (member: any) => ({
            member,
            identityIds: new Set(
              await getOwnerEquivalentMemberIds(ctx, group.owner_email, member.id)
            )
          }))
        );

        const currentUserGroupRows = groupMemberIdentityRows.filter(({ identityIds }) =>
          intersects(identityIds, currentUserEquivalentIds)
        );
        if (currentUserGroupRows.length === 0) {
          throw new Error("Not authorized for direct group");
        }

        const ownerFriendIdentityRows = await buildOwnerFriendIdentityRows();

        for (const memberId of normalizedInvolved) {
          const groupMember = group.members.find((m: any) => normalizeMemberId(m.id) === memberId);

          const memberEquivalentIds = await getEquivalentIdSet(memberId);
          if (intersects(memberEquivalentIds, currentUserEquivalentIds)) {
            continue;
          }

          const registeredMemberAccount = await findAccountByMemberId(ctx.db, memberId);
          assertAccountCanAcceptChanges(registeredMemberAccount);
          const candidateFriendRows = ownerFriendIdentityRows.filter(({ identityIds }: any) =>
            intersects(identityIds, memberEquivalentIds)
          );
          let matchingFriend: (typeof ownerFriendIdentityRows)[number] | undefined;

          if (registeredMemberAccount) {
            for (const candidate of candidateFriendRows) {
              if (!isEligibleDirectFriendRecord(candidate.friend)) continue;
              const provenLink = await resolveProvenFriendLink(ctx, candidate.friend);
              if (provenLink?.account._id === registeredMemberAccount._id) {
                matchingFriend = candidate;
                break;
              }
            }
          } else {
            matchingFriend = candidateFriendRows.find(({ friend }: any) =>
              isEligibleDirectFriendRecord(friend)
            );
          }

          if (!matchingFriend) {
            throw new Error(
              `Cannot create direct expense: Member ${groupMember?.name ?? memberId} is not a confirmed friend.`
            );
          }
        }
      }
    }

    if (existing) {
      const existingContextKind = inferExpenseContextKind(existing, existingGroup);
      const existingGroupRef = existing.group_ref ? String(existing.group_ref) : undefined;
      const nextGroupRef = group?._id ? String(group._id) : undefined;

      if (
        existing.group_id !== args.group_id ||
        existingContextKind !== contextKind ||
        existingGroupRef !== nextGroupRef
      ) {
        throw new Error("Expense group mismatch");
      }

      if (
        normalizedPaidBy !== normalizeMemberId(existing.paid_by_member_id) ||
        JSON.stringify(canonicalizeUniqueMembers(normalizedInvolved)) !==
          JSON.stringify(canonicalizeUniqueMembers(existing.involved_member_ids))
      ) {
        throw new Error("Historical financial participants and payer are immutable");
      }
      if (
        JSON.stringify(canonicalizeUniqueMembers(normalizedParticipantMemberIds)) !==
          JSON.stringify(canonicalizeUniqueMembers(existing.participant_member_ids)) ||
        JSON.stringify(
          canonicalizeUniqueMembers(normalizedParticipants.map((row) => row.member_id))
        ) !==
          JSON.stringify(
            canonicalizeUniqueMembers(existing.participants.map((row) => row.member_id))
          )
      ) {
        throw new Error("Forbidden: historical participant identities are immutable");
      }
      const callerOwnsExpense = isExpenseOwner(existing, user);
      const isStructuralChange =
        args.description !== existing.description ||
        args.date !== existing.date ||
        args.total_amount !== existing.total_amount ||
        normalizedPaidBy !== normalizeMemberId(existing.paid_by_member_id) ||
        JSON.stringify(canonicalizeMembers(normalizedInvolved)) !==
          JSON.stringify(canonicalizeMembers(existing.involved_member_ids)) ||
        JSON.stringify(canonicalizeParticipantMembers(normalizedParticipantMemberIds)) !==
          JSON.stringify(canonicalizeParticipantMembers(existing.participant_member_ids)) ||
        canonicalizeParticipants(normalizedParticipants) !==
          canonicalizeParticipants(
            await canonicalizeExpenseParticipantLinks(ctx, existing.participants)
          ) ||
        canonicalizeSubexpenses(args.subexpenses) !==
          canonicalizeSubexpenses(existing.subexpenses) ||
        (args.is_payback_generated_mock_data ?? false) !==
          (existing.is_payback_generated_mock_data ?? false);

      if (!callerOwnsExpense) {
        const callerTouchesExpense = existing.splits.some((split: any) => {
          const memberId = normalizeMemberId(split.member_id);
          return !inactiveParticipantMemberIds.has(memberId) && callerEquivalentIds.has(memberId);
        });
        if (!callerTouchesExpense) {
          throw new Error("Forbidden: expense access denied");
        }
      }

      const existingSplitById = new Map(existing.splits.map((split: any) => [split.id, split]));
      if (existingSplitById.size !== normalizedSplits.length) {
        throw new Error("Split structure mismatch");
      }

      const validatedSplits = normalizedSplits.map((incomingSplit: any) => {
        const existingSplit = existingSplitById.get(incomingSplit.id);
        if (!existingSplit) {
          throw new Error("Split structure mismatch");
        }

        const existingMemberId = normalizeMemberId(existingSplit.member_id);
        if (
          existingMemberId !== incomingSplit.member_id ||
          existingSplit.amount !== incomingSplit.amount
        ) {
          throw new Error("Split structure mismatch");
        }

        if (existingSplit.is_settled && !incomingSplit.is_settled) {
          throw new Error("Cannot unsettle a settled split");
        }

        const callerOwnsSplit =
          !inactiveParticipantMemberIds.has(existingMemberId) &&
          callerEquivalentIds.has(existingMemberId);
        if (!callerOwnsExpense) {
          if (isStructuralChange) {
            throw new Error("Forbidden: only owner can edit expense structure");
          }

          if (!callerOwnsSplit) {
            if (incomingSplit.is_settled !== existingSplit.is_settled) {
              throw new Error("Forbidden: cannot settle another member's split");
            }
            return existingSplit;
          }

          // Non-owner callers can only transition their own split false -> true.
          if (!existingSplit.is_settled && incomingSplit.is_settled) {
            return { ...incomingSplit, is_settled: true };
          }

          return { ...incomingSplit, is_settled: existingSplit.is_settled };
        }

        return incomingSplit;
      });

      const nextParticipants = callerOwnsExpense ? normalizedParticipants : existing.participants;
      const nextParticipantMemberIds = callerOwnsExpense
        ? normalizedParticipantMemberIds
        : existing.participant_member_ids;
      const nextInvolvedMemberIds = callerOwnsExpense
        ? normalizedInvolved
        : existing.involved_member_ids;
      const nextSubexpenses = callerOwnsExpense
        ? args.subexpenses && args.subexpenses.length >= 1
          ? args.subexpenses
          : undefined
        : existing.subexpenses;
      const nextMockData = callerOwnsExpense
        ? (args.is_payback_generated_mock_data ?? existing.is_payback_generated_mock_data)
        : existing.is_payback_generated_mock_data;
      const participantEmails = await buildParticipantEmails({
        participants: nextParticipants,
        involvedMemberIds: nextInvolvedMemberIds,
        inactiveMemberIds: inactiveParticipantMemberIds
      });
      const isSettled = computedSettledFromSplits(validatedSplits);
      const expensePatch = {
        context_kind: contextKind,
        description: callerOwnsExpense ? args.description : existing.description,
        notes: callerOwnsExpense && notesWereProvided ? normalizedNotes : existing.notes,
        date: callerOwnsExpense ? args.date : existing.date,
        total_amount: callerOwnsExpense ? args.total_amount : existing.total_amount,
        paid_by_member_id: callerOwnsExpense ? normalizedPaidBy : existing.paid_by_member_id,
        involved_member_ids: nextInvolvedMemberIds,
        splits: validatedSplits,
        is_settled: isSettled,
        group_ref: existing.group_ref,
        participants: nextParticipants,
        participant_member_ids: nextParticipantMemberIds,
        participant_emails: participantEmails,
        linked_participants: undefined,
        subexpenses: nextSubexpenses,
        is_payback_generated_mock_data: nextMockData,
        updated_at: Date.now()
      };
      const viewerAccountIds = await resolveExpenseViewerAccountIds(ctx, {
        ...existing,
        ...expensePatch
      });
      await applyExpenseWriteBatch(ctx, [
        { kind: "patch", expense: existing, patch: expensePatch, viewerAccountIds }
      ]);

      return existing._id;
    }

    const participantEmails = await buildParticipantEmails({
      participants: normalizedParticipants,
      involvedMemberIds: normalizedInvolved
    });
    const isSettled = computedSettledFromSplits(normalizedSplits);
    const expenseInsert = {
      id: args.id,
      group_id: args.group_id,
      context_kind: contextKind,
      group_ref: group?._id,
      description: args.description,
      notes: normalizedNotes,
      date: args.date,
      total_amount: args.total_amount,
      currency_code: args.currency_code,
      paid_by_member_id: normalizedPaidBy,
      involved_member_ids: normalizedInvolved,
      splits: normalizedSplits,
      is_settled: isSettled,
      owner_email: user.email.trim().toLowerCase(),
      owner_account_id: user.id,
      owner_id: user._id,
      participant_member_ids: normalizedParticipantMemberIds,
      participants: normalizedParticipants,
      participant_emails: participantEmails,
      subexpenses: args.subexpenses && args.subexpenses.length >= 1 ? args.subexpenses : undefined,
      is_payback_generated_mock_data: args.is_payback_generated_mock_data ?? false,
      created_at: Date.now(),
      updated_at: Date.now()
    };
    const viewerAccountIds = await resolveExpenseViewerAccountIds(ctx, expenseInsert);
    const result = await applyExpenseWriteBatch(ctx, [
      { kind: "insert", expense: expenseInsert, viewerAccountIds }
    ]);
    for (const source of sources)
      await ctx.db.patch(source._id, {
        expense_ref: result.operations[0].expenseId,
        review_status: "converted",
        updated_at: Date.now()
      });
    return result.operations[0].expenseId;
  }
};
export const create = mutation(expenseMutationDefinition);
export const createV2 = mutation({
  args: expenseArgs,
  handler: async (ctx, args) => {
    const id = await expenseMutationDefinition.handler(ctx, args);
    const expense = await ctx.db.get(id);
    if (!expense) throw new Error("Saved expense missing");
    const group = expense.group_ref ? await ctx.db.get(expense.group_ref) : null;
    return {
      expense: await expenseResponse(ctx, expense),
      group: group
        ? {
            ...group,
            member_identity_map: await deriveOwnerScopedFinancialIdentityMap(
              ctx,
              group,
              group.members.map((member) => member.id)
            )
          }
        : null
    };
  }
});

export const setSettlementState = mutation({
  args: {
    ...financialArgs,
    expenseId: v.string(),
    memberIds: v.optional(v.array(v.string())),
    splitIds: v.optional(v.array(v.string())),
    settled: v.boolean()
  },
  handler: async (ctx, args) => {
    const { identity, user } = await getCurrentUser(ctx);
    assertExpectedActor(user, args);
    await assertFinancialContract(ctx, user, args.financial_contract_version);
    if (!user) throw new Error("User not found");

    await checkRateLimit(ctx, identity.subject, "expenses:setSettlementState", 20);
    if (args.splitIds !== undefined && args.memberIds !== undefined)
      throw new Error("Choose splitIds or legacy memberIds, not both");
    if ((args.financial_contract_version ?? 0) >= 2 && args.splitIds === undefined)
      throw new Error(
        "SETTLEMENT_SELECTION_REQUIRED: Select the exact expense split rows and retry"
      );
    if (
      (args.splitIds?.length ?? 0) > MAX_EXPENSE_VIEWERS ||
      (args.memberIds?.length ?? 0) > MAX_EXPENSE_VIEWERS
    ) {
      throw new Error(`Settlement supports at most ${MAX_EXPENSE_VIEWERS} members`);
    }

    const expense = await loadExpenseByClientId(ctx, args.expenseId);
    if (!(await canReadExpense(ctx, user, expense, args.financial_contract_version)))
      throw new Error("Forbidden: expense access denied");
    validateExpenseMoney(expense, "metadata", expense);
    const callerEquivalentIds = await buildUserEquivalentMemberIds(ctx.db, user);
    for (const id of [...callerEquivalentIds])
      for (const equivalent of await getOwnerEquivalentMemberIds(ctx, expense.owner_email, id))
        callerEquivalentIds.add(equivalent);
    const callerOwnsExpense = isExpenseOwner(expense, user);
    const inactiveParticipantMemberIds = new Set(
      (expense.inactive_participant_member_ids ?? []).map(normalizeMemberId)
    );
    const normalizedPaidByMemberId = normalizeMemberId(expense.paid_by_member_id);
    const callerIsPayer =
      !inactiveParticipantMemberIds.has(normalizedPaidByMemberId) &&
      callerEquivalentIds.has(normalizedPaidByMemberId);

    // Access gate: reject non-participants before revealing any split-level details.
    if (!callerOwnsExpense && !callerIsPayer) {
      const callerHasSplit = expense.splits.some((split: any) => {
        const memberId = normalizeMemberId(split.member_id);
        return !inactiveParticipantMemberIds.has(memberId) && callerEquivalentIds.has(memberId);
      });
      if (!callerHasSplit) {
        throw new Error("Forbidden: not a participant in this expense");
      }
    }

    // Selection is a set of persisted financial rows. Identity equivalence authorizes
    // the actor; it must never broaden the amount the client explicitly selected.
    const normalizeSplitId = (id: string) => (UUID_PATTERN.test(id) ? id.toLowerCase() : id);
    const requestedSplitIds = new Set<string>();
    if (args.splitIds !== undefined) {
      if (!args.splitIds.length) throw new Error("No matching splits to update");
      for (const id of args.splitIds) requestedSplitIds.add(normalizeSplitId(id));
      if (requestedSplitIds.size !== args.splitIds.length)
        throw new Error("Duplicate split selection");
      const persistedIds = expense.splits.map((split) => normalizeSplitId(split.id));
      if (new Set(persistedIds).size !== persistedIds.length)
        throw new Error("Ambiguous historical split IDs require maintenance");
      for (const id of requestedSplitIds)
        if (!persistedIds.includes(id)) throw new Error(`Split not found: ${id}`);
    } else {
      const splitMemberIds = expense.splits.map((split: any) => normalizeMemberId(split.member_id));
      const requestedMemberIds = new Set(
        (args.memberIds ?? []).map((memberId) => normalizeMemberId(memberId))
      );

      if (requestedMemberIds.size > 0) {
        const expanded = new Set<string>();
        for (const id of requestedMemberIds) {
          if (!callerOwnsExpense && inactiveParticipantMemberIds.has(id))
            throw new Error("Forbidden: cannot settle an inactive participant split");
          const equivalents = await getOwnerEquivalentMemberIds(ctx, expense.owner_email, id);
          const matches = splitMemberIds.filter(
            (member) =>
              equivalents.includes(member) &&
              (callerOwnsExpense || !inactiveParticipantMemberIds.has(member))
          );
          if (!matches.length) throw new Error(`Split not found for member ${id}`);
          for (const match of matches) expanded.add(match);
        }
        requestedMemberIds.clear();
        for (const id of expanded) requestedMemberIds.add(id);
      }
      if (requestedMemberIds.size === 0) {
        if (callerOwnsExpense) {
          for (const memberId of splitMemberIds) {
            requestedMemberIds.add(memberId);
          }
        } else if (callerIsPayer) {
          for (const memberId of splitMemberIds) {
            if (!inactiveParticipantMemberIds.has(memberId)) {
              requestedMemberIds.add(memberId);
            }
          }
        } else {
          for (const memberId of splitMemberIds) {
            if (!inactiveParticipantMemberIds.has(memberId) && callerEquivalentIds.has(memberId)) {
              requestedMemberIds.add(memberId);
            }
          }
        }
      }

      if (requestedMemberIds.size === 0) {
        throw new Error("No matching splits to update");
      }

      for (const split of expense.splits)
        if (requestedMemberIds.has(normalizeMemberId(split.member_id)))
          requestedSplitIds.add(normalizeSplitId(split.id));
    }
    for (const split of expense.splits) {
      if (!requestedSplitIds.has(normalizeSplitId(split.id))) continue;
      const memberId = normalizeMemberId(split.member_id);
      if (!callerOwnsExpense) {
        if (inactiveParticipantMemberIds.has(memberId))
          throw new Error("Forbidden: cannot settle an inactive participant split");
        if (!callerIsPayer && !callerEquivalentIds.has(memberId))
          throw new Error("Forbidden: cannot settle another member's split");
      }
    }

    if (await isExpenseAttachedToDeletingGroup(ctx, expense)) {
      throw new Error("Group deletion is in progress");
    }

    const nextSplits = expense.splits.map((split: any) => {
      if (!requestedSplitIds.has(normalizeSplitId(split.id))) {
        return split;
      }

      return {
        ...split,
        is_settled: args.settled
      };
    });
    const nextIsSettled = computedSettledFromSplits(nextSplits);
    const updatedAt = Date.now();

    const patch = {
      splits: nextSplits,
      is_settled: nextIsSettled,
      updated_at: updatedAt
    };
    const viewerAccountIds = await resolveExpenseViewerAccountIds(ctx, expense);
    await applyExpenseWriteBatch(ctx, [{ kind: "patch", expense, patch, viewerAccountIds }]);

    return await expenseResponse(ctx, {
      ...expense,
      splits: nextSplits,
      is_settled: nextIsSettled,
      updated_at: updatedAt
    });
  }
});

export const listByGroup = query({
  args: { ...financialArgs, group_id: v.string() },
  handler: async (ctx, args) => {
    const visibilityCache = createExpenseIdentityResolutionCache();
    const { user } = await getCurrentUser(ctx);
    assertExpectedActor(user, args);
    await assertFinancialContract(ctx, user, args.financial_contract_version);
    if (!user) return [];

    const { group } = await requireGroupByClientIdWithAccess(ctx, user, args.group_id);
    if (group.deletion_token) return [];

    const expenses = await ctx.db
      .query("expenses")
      .withIndex("by_group_ref", (q) => q.eq("group_ref", group._id))
      .collect();

    return (
      await Promise.all(
        expenses.map(async (expense) =>
          (await canReadExpense(
            ctx,
            user,
            expense,
            args.financial_contract_version,
            visibilityCache
          ))
            ? await expenseResponse(ctx, expense, visibilityCache)
            : null
        )
      )
    ).filter((expense) => expense !== null);
  }
});

export const listByGroupPaginated = query({
  args: {
    ...financialArgs,
    groupId: v.id("groups"),
    cursor: v.optional(v.string()),
    limit: v.optional(v.number())
  },
  handler: async (ctx, args) => {
    const visibilityCache = createExpenseIdentityResolutionCache();
    const { user } = await getCurrentUser(ctx);
    assertExpectedActor(user, args);
    await assertFinancialContract(ctx, user, args.financial_contract_version);
    if (!user) {
      return { items: [], nextCursor: null };
    }

    const group = await ctx.db.get(args.groupId);
    if (!group) {
      return { items: [], nextCursor: null };
    }
    await requireGroupAccess(ctx, user, group);
    if (group.deletion_token) {
      return { items: [], nextCursor: null };
    }

    const result = await ctx.db
      .query("expenses")
      .withIndex("by_group_ref", (q) => q.eq("group_ref", args.groupId))
      .order("desc")
      .paginate({
        cursor: args.cursor ?? null,
        numItems: args.limit ?? 50
      });

    return {
      items: (
        await Promise.all(
          result.page.map(async (expense) =>
            (await canReadExpense(
              ctx,
              user,
              expense,
              args.financial_contract_version,
              visibilityCache
            ))
              ? await expenseResponse(ctx, expense, visibilityCache)
              : null
          )
        )
      ).filter((expense) => expense !== null),
      nextCursor: result.isDone ? null : result.continueCursor
    };
  }
});

export const list = query({
  args: { ...financialArgs },
  handler: async (ctx, args) => {
    const visibilityCache = createExpenseIdentityResolutionCache();
    const { user } = await getCurrentUser(ctx);
    assertExpectedActor(user, args);
    await assertFinancialContract(ctx, user, args.financial_contract_version);
    if (!user) return [];

    const userExpenses = await ctx.db
      .query("user_expenses")
      .withIndex("by_user_id_and_updated_at", (q) => q.eq("user_id", user.id))
      .order("desc")
      .collect();

    const expenses = await Promise.all(
      userExpenses.map(async (ue) => {
        return await ctx.db
          .query("expenses")
          .withIndex("by_client_id", (q) => q.eq("id", ue.expense_id))
          .unique();
      })
    );

    const visibleExpenses = await Promise.all(
      expenses.map(async (expense) => {
        if (
          !expense ||
          !(await canReadExpense(
            ctx,
            user,
            expense,
            args.financial_contract_version,
            visibilityCache
          ))
        )
          return null;
        return await expenseResponse(ctx, expense, visibilityCache);
      })
    );
    return visibleExpenses.filter((expense) => expense !== null);
  }
});

export const listLegacyPage = query({
  args: { ...financialArgs, paginationOpts: paginationOptsValidator },
  handler: async (ctx, args) => {
    const visibilityCache = createExpenseIdentityResolutionCache();
    const { user } = await getCurrentUser(ctx);
    assertExpectedActor(user, args);
    await assertFinancialContract(ctx, user, args.financial_contract_version);
    if (!user) throw new Error("User not found");
    requireSafeSyncPageSize(args.paginationOpts.numItems);

    const visibilityPage = await ctx.db
      .query("user_expenses")
      .withIndex("by_user_id_and_updated_at", (query) => query.eq("user_id", user.id))
      .order("desc")
      .paginate({
        ...args.paginationOpts,
        maximumRowsRead: MAX_SYNC_PAGE_SIZE,
        maximumBytesRead: 1024 * 1024
      } as typeof args.paginationOpts);
    const expenseByDocumentId = new Map<string, ExpenseResponse>();

    for (const visibility of visibilityPage.page) {
      let expense = visibility.expense_ref ? await ctx.db.get(visibility.expense_ref) : null;
      if (!expense || expense.id !== visibility.expense_id) {
        const matches = await ctx.db
          .query("expenses")
          .withIndex("by_client_id", (query) => query.eq("id", visibility.expense_id))
          .take(2);
        if (matches.length > 1) {
          throw new Error(`Expense ${visibility.expense_id} is not unique`);
        }
        expense = matches[0] ?? null;
      }
      if (
        !expense ||
        !(await canReadExpense(
          ctx,
          user,
          expense,
          args.financial_contract_version,
          visibilityCache
        ))
      )
        continue;
      expenseByDocumentId.set(
        String(expense._id),
        await expenseResponse(ctx, expense, visibilityCache)
      );
    }

    return {
      page: Array.from(expenseByDocumentId.values()),
      continueCursor: visibilityPage.continueCursor,
      isDone: visibilityPage.isDone
    };
  }
});

export const listV2 = query({
  args: {
    ...financialArgs,
    paginationOpts: paginationOptsValidator,
    expectedRevision: v.optional(v.number())
  },
  handler: async (ctx, args) => {
    const visibilityCache = createExpenseIdentityResolutionCache();
    const { user } = await getCurrentUser(ctx);
    assertExpectedActor(user, args);
    await assertFinancialContract(ctx, user, args.financial_contract_version);
    if (!user) throw new Error("User not found");
    requireSafeSyncPageSize(args.paginationOpts.numItems);
    requireRevisionForContinuation(args.paginationOpts.cursor, args.expectedRevision);
    await requireSyncMaterializationReady(ctx.db, USER_EXPENSE_REFS_MATERIALIZATION_KEY);
    const revision = await getAccountSyncRevision(ctx.db, user._id, "expenses");
    requireExpectedSyncRevision(revision, args.expectedRevision);

    const visibilityPage = await ctx.db
      .query("user_expenses")
      .withIndex("by_account_ref_and_updated_at", (query) => query.eq("account_ref", user._id))
      .order("desc")
      .paginate({
        ...args.paginationOpts,
        maximumRowsRead: MAX_SYNC_PAGE_SIZE,
        maximumBytesRead: 1024 * 1024
      } as typeof args.paginationOpts);
    const page: ExpenseResponse[] = [];
    for (const visibility of visibilityPage.page) {
      if (!visibility.expense_ref) {
        throw syncV2NotReadyError("expense visibility is missing its canonical reference");
      }
      const expense = await ctx.db.get(visibility.expense_ref);
      if (!expense || expense.id !== visibility.expense_id) {
        throw syncV2NotReadyError("expense visibility is inconsistent");
      }
      if (
        !(await canReadExpense(
          ctx,
          user,
          expense,
          args.financial_contract_version,
          visibilityCache
        ))
      )
        continue;
      page.push(await expenseResponse(ctx, expense, visibilityCache));
    }
    return {
      page,
      continueCursor: visibilityPage.continueCursor,
      isDone: visibilityPage.isDone,
      revision
    };
  }
});

// Delete a single expense by client UUID
export const deleteExpense = mutation({
  args: { ...financialArgs, id: v.string() },
  handler: async (ctx, args) => {
    const { user } = await getCurrentUser(ctx);
    assertExpectedActor(user, args);
    await assertFinancialContract(ctx, user, args.financial_contract_version);
    if (!user) throw new Error("User not found");

    const expense = await ctx.db
      .query("expenses")
      .withIndex("by_client_id", (q) => q.eq("id", args.id))
      .unique();

    if (!expense) return;

    await deriveExpenseFinancialIdentityMap(ctx, expense);
    if (
      expense.has_restored_history &&
      expense.owner_id !== user._id &&
      !(await canReadExpense(ctx, user, expense, args.financial_contract_version))
    )
      throw new Error("Not authorized to delete this expense");

    const isCreator =
      (await resolveAuthoritativeExpenseOwnerAccount(ctx, expense))?._id === user._id;
    await assertMemberFinancialContract(
      ctx,
      [expense.paid_by_member_id, ...expense.involved_member_ids],
      args.financial_contract_version,
      expense.owner_id
    );

    const userMemberIds = await buildUserEquivalentMemberIds(ctx.db, user);
    const payerIds = await getOwnerEquivalentMemberIds(
      ctx,
      expense.owner_email,
      expense.paid_by_member_id
    );
    const isPayer =
      payerIds.some((id) => userMemberIds.has(id)) &&
      !normalizeMemberIds(expense.inactive_participant_member_ids).includes(
        normalizeMemberId(expense.paid_by_member_id)
      );

    if (!isCreator && !isPayer) {
      throw new Error("Not authorized to delete this expense");
    }

    assertExpenseFinancialContract(expense, args.financial_contract_version);
    await applyExpenseWriteBatch(ctx, [{ kind: "delete", expense }]);
  }
});

// Delete multiple expenses by client UUIDs
export const deleteExpenses = mutation({
  args: { ...financialArgs, ids: v.array(v.string()) },
  handler: async (ctx, args) => {
    const { user } = await getCurrentUser(ctx);
    assertExpectedActor(user, args);
    await assertFinancialContract(ctx, user, args.financial_contract_version);
    if (!user) throw new Error("User not found");
    if (args.ids.length > MAX_EXPENSE_WRITE_OPERATIONS) {
      throw new Error(`Expense deletion supports at most ${MAX_EXPENSE_WRITE_OPERATIONS} IDs`);
    }

    const userMemberIds = await buildUserEquivalentMemberIds(ctx.db, user);

    const operations: ExpenseWriteOperation[] = [];
    const identityCache = createExpenseIdentityResolutionCache();
    for (const id of new Set(args.ids)) {
      const expense = await ctx.db
        .query("expenses")
        .withIndex("by_client_id", (q) => q.eq("id", id))
        .unique();

      if (!expense) continue;

      await deriveExpenseFinancialIdentityMap(ctx, expense, identityCache);
      if (
        expense.has_restored_history &&
        expense.owner_id !== user._id &&
        !(await canReadExpense(ctx, user, expense, args.financial_contract_version, identityCache))
      )
        continue;

      const isCreator =
        (await resolveAuthoritativeExpenseOwnerAccount(ctx, expense))?._id === user._id;
      await assertMemberFinancialContract(
        ctx,
        [expense.paid_by_member_id, ...expense.involved_member_ids],
        args.financial_contract_version,
        expense.owner_id
      );
      const payerIds = await getOwnerEquivalentMemberIds(
        ctx,
        expense.owner_email,
        expense.paid_by_member_id
      );
      const isPayer =
        payerIds.some((id) => userMemberIds.has(id)) &&
        !normalizeMemberIds(expense.inactive_participant_member_ids).includes(
          normalizeMemberId(expense.paid_by_member_id)
        );

      if (!isCreator && !isPayer) {
        continue;
      }

      assertExpenseFinancialContract(expense, args.financial_contract_version);
      operations.push({ kind: "delete" as const, expense });
    }
    await applyExpenseWriteBatch(ctx, operations);
  }
});

// Clear ALL expenses for the current user
const clearAllProgressValidator = v.object({
  inProgress: v.boolean(),
  processed: v.number(),
  cutoff: v.number()
});

type ClearAllProgress = {
  inProgress: boolean;
  processed: number;
  cutoff: number;
};

function assertConsistentExpenseOwner(expense: Doc<"expenses">, user: Doc<"accounts">): void {
  if (
    expense.owner_id !== user._id ||
    expense.owner_account_id !== user.id ||
    expense.owner_email.trim().toLowerCase() !== user.email.trim().toLowerCase()
  ) {
    throw new Error(`Expense ${expense.id} has conflicting ownership metadata`);
  }
}

async function processClearAllExpenseStep(
  ctx: any,
  user: Doc<"accounts">,
  cutoff: number
): Promise<ClearAllProgress> {
  const purchasesProcessed = await cleanupPurchasesPage(ctx, user._id, cutoff);
  if (purchasesProcessed) return { inProgress: true, processed: purchasesProcessed, cutoff };
  const ownedExpense = await ctx.db
    .query("expenses")
    .withIndex("by_owner_id", (q: any) => q.eq("owner_id", user._id))
    .filter((q: any) => q.lte(q.field("created_at"), cutoff))
    .first();
  if (ownedExpense) {
    assertConsistentExpenseOwner(ownedExpense, user);
    await applyExpenseWriteBatch(ctx, [{ kind: "delete", expense: ownedExpense }]);
    return { inProgress: true, processed: 1, cutoff };
  }

  const visibilityRow = await ctx.db
    .query("user_expenses")
    .withIndex("by_user_id", (q: any) => q.eq("user_id", user.id))
    .filter((q: any) => q.lt(q.field("_creationTime"), cutoff + 1))
    .first();
  if (!visibilityRow) return { inProgress: false, processed: 0, cutoff };

  let expense = visibilityRow.expense_ref ? await ctx.db.get(visibilityRow.expense_ref) : null;
  if (!expense) {
    const matches = await ctx.db
      .query("expenses")
      .withIndex("by_client_id", (query: any) => query.eq("id", visibilityRow.expense_id))
      .take(2);
    if (matches.length > 1) throw new Error(`Expense ${visibilityRow.expense_id} is not unique`);
    expense = matches[0] ?? null;
  }
  if (!expense) {
    await deleteUserExpenseRowWithRevision(ctx, visibilityRow, user._id);
    return { inProgress: true, processed: 1, cutoff };
  }

  if (expense.owner_id === user._id) assertConsistentExpenseOwner(expense, user);
  const suppression = await ctx.db
    .query("expense_visibility_suppressions")
    .withIndex("by_account_expense", (q: any) =>
      q.eq("account_ref", user._id).eq("expense_id", expense.id)
    )
    .first();
  if (!suppression)
    await ctx.db.insert("expense_visibility_suppressions", {
      account_ref: user._id,
      expense_id: expense.id,
      created_at: Date.now()
    });
  await applyExpenseWriteBatch(ctx, [
    {
      kind: "visibility",
      expense,
      viewerAccountIds: await resolveExpenseViewerAccountIds(ctx, expense, new Set([user.id]))
    }
  ]);
  return { inProgress: true, processed: 1, cutoff };
}

async function scheduleExpenseClearContinuation(
  ctx: any,
  user: Doc<"accounts">,
  result: ClearAllProgress
): Promise<void> {
  if (!result.inProgress) return;
  await ctx.scheduler.runAfter(0, internal.expenses.clearAllForUserBatch, {
    accountId: user._id,
    cutoff: result.cutoff
  });
}

// Compatibility endpoint for deployed clients that decode a null mutation result.
export const clearAllForUser = mutation({
  args: { ...financialArgs },
  returns: v.null(),
  handler: async (ctx, args) => {
    const { user } = await getCurrentUser(ctx);
    assertExpectedActor(user, args);
    await assertFinancialContract(ctx, user, args.financial_contract_version);
    if (!user) throw new Error("User not found");
    const result = await processClearAllExpenseStep(ctx, user, Date.now());
    await scheduleExpenseClearContinuation(ctx, user, result);
    return null;
  }
});

export const clearAllForUserV2 = mutation({
  args: { ...financialArgs, cutoff: v.optional(v.number()) },
  returns: clearAllProgressValidator,
  handler: async (ctx, args) => {
    const { user } = await getCurrentUser(ctx);
    assertExpectedActor(user, args);
    await assertFinancialContract(ctx, user, args.financial_contract_version);
    if (!user) throw new Error("User not found");
    return await processClearAllExpenseStep(ctx, user, args.cutoff ?? Date.now());
  }
});

export const clearAllForUserBatch = internalMutation({
  args: { accountId: v.id("accounts"), cutoff: v.number() },
  handler: async (ctx, args) => {
    const user = await ctx.db.get(args.accountId);
    if (!user) return null;
    const result = await processClearAllExpenseStep(ctx, user, args.cutoff);
    await scheduleExpenseClearContinuation(ctx, user, result);
    return null;
  }
});

export const clearDebugDataForUser = mutation({
  args: { ...financialArgs },
  handler: async (ctx, args) => {
    const { user } = await getCurrentUser(ctx);
    assertExpectedActor(user, args);
    await assertFinancialContract(ctx, user, args.financial_contract_version);
    if (!user) throw new Error("User not found");

    const debugExpenses = await ctx.db
      .query("expenses")
      .withIndex("by_owner_id_and_is_payback_generated_mock_data", (q) =>
        q.eq("owner_id", user._id).eq("is_payback_generated_mock_data", true)
      )
      .take(MAX_EXPENSE_WRITE_OPERATIONS + 1);
    if (debugExpenses.length > MAX_EXPENSE_WRITE_OPERATIONS) {
      throw new Error(
        `Debug cleanup requires resumable processing above ${MAX_EXPENSE_WRITE_OPERATIONS} expenses`
      );
    }

    let deleted = 0;
    const operations: ExpenseWriteOperation[] = [];
    for (const expense of debugExpenses) {
      if (!isExpenseOwner(expense, user)) continue;

      operations.push({ kind: "delete" as const, expense });
      deleted += 1;
    }
    await applyExpenseWriteBatch(ctx, operations);

    return null;
  }
});
