import { convexTest } from "convex-test";
import { makeFunctionReference } from "convex/server";
import { describe, expect, test, vi } from "vitest";
import { api } from "../_generated/api";
import type { Id } from "../_generated/dataModel";
import schema from "../schema";
import { modules } from "../test.setup";

const listPurchases = makeFunctionReference<"query">("purchases:list");
const dismissPurchase = makeFunctionReference<"mutation">("purchases:dismiss");
const groupID = "86630375-2f21-4c43-aed2-bd81c7f2c490";

async function setup() {
  const t = convexTest(schema, modules);
  const source = await t.run(async (ctx) => {
    const owner = await ctx.db.insert("accounts", {
      id: "purchase_owner",
      email: "purchase@example.com",
      display_name: "Owner",
      member_id: "owner_member",
      created_at: 1
    });
    await ctx.db.insert("accounts", {
      id: "other_owner",
      email: "other@example.com",
      display_name: "Other",
      member_id: "other_member",
      created_at: 1
    });
    await ctx.db.insert("account_friends", {
      account_email: "purchase@example.com",
      member_id: "friend_member",
      name: "Friend",
      profile_avatar_color: "#000000",
      has_linked_account: false,
      link_state: "unlinked",
      status: "manual",
      updated_at: 1
    });
    const connection = await ctx.db.insert("purchase_connections", {
      owner_id: owner,
      item_id: "item_private",
      institution_name: "Bank",
      environment: "sandbox",
      status: "active",
      generation: 1,
      created_at: 1,
      updated_at: 1
    });
    await ctx.db.insert("purchase_connection_secrets", {
      connection_id: connection,
      access_token: "encrypted-private-token"
    });
    const purchase = await ctx.db.insert("imported_purchases", {
      owner_id: owner,
      connection_id: connection,
      provider_transaction_id: "transaction_private",
      provider_account_id: "account_private",
      merchant: "Coffee",
      description: "Coffee shop",
      amount_minor: 2001,
      currency_code: "USD",
      date: "2026-11-01",
      pending: false,
      removed: false,
      review_status: "new",
      revision: 1,
      created_at: 1,
      updated_at: 1
    });
    return { owner, connection, purchase };
  });
  const owner = t.withIdentity({ subject: "purchase_owner", email: "purchase@example.com" });
  const stranger = t.withIdentity({ subject: "other_owner", email: "other@example.com" });
  const args = {
    financial_contract_version: 2,
    expected_account_id: "purchase_owner",
    currency_code: "USD",
    purchase_id: source.purchase,
    purchase_revision: 1,
    id: "purchase_expense",
    group_id: groupID,
    context_kind: "direct" as const,
    description: "Coffee",
    date: 1,
    total_amount: 20.01,
    paid_by_member_id: "owner_member",
    involved_member_ids: ["owner_member", "friend_member"],
    splits: [
      { id: "split_owner", member_id: "owner_member", amount: 10.01, is_settled: false },
      { id: "split_friend", member_id: "friend_member", amount: 10, is_settled: false }
    ],
    is_settled: false,
    participant_member_ids: ["owner_member", "friend_member"],
    participants: [
      { member_id: "owner_member", name: "Owner" },
      { member_id: "friend_member", name: "Friend" }
    ]
  };
  return { t, owner, stranger, source, args };
}

test("the inbox advertises only a usable bank connection and never a split service", async () => {
  const { owner } = await setup();
  try {
    vi.stubEnv("PLAID_ENV", "sandbox");
    vi.stubEnv("PLAID_CLIENT_ID", "fixture-only-client");
    vi.stubEnv("PLAID_SANDBOX_SECRET", "fixture-only-bank");
    for (const invalid of ["", "invalid", Buffer.alloc(31, 4).toString("base64")]) {
      vi.stubEnv("PURCHASE_TOKEN_ENCRYPTION_KEY", invalid);
      expect(await owner.query(listPurchases, {})).toMatchObject({ bank_configured: false });
    }
    vi.stubEnv("PURCHASE_TOKEN_ENCRYPTION_KEY", Buffer.alloc(32, 4).toString("base64"));
    const available = await owner.query(listPurchases, {});
    expect(available).toMatchObject({ bank_configured: true, bank_environment: "sandbox" });
    expect(Object.keys(available).sort()).toEqual([
      "bank_configured",
      "bank_environment",
      "connections",
      "has_more",
      "purchases"
    ]);
    expect(JSON.stringify(available)).not.toMatch(/fixture-only|secret|token|PLAID_/i);
  } finally {
    vi.unstubAllEnvs();
  }
});

describe("imported purchase conversion", () => {
  test("saves and consumes the source atomically, and a lost-response retry preserves the result", async () => {
    const { t, owner, source, args } = await setup();
    const saved = await owner.mutation(api.expenses.createV2, args);
    const retry = await owner.mutation(api.expenses.createV2, {
      ...args,
      description: "Retry must not edit"
    });
    expect(retry.expense._id).toBe(saved.expense._id);
    expect(retry.expense.description).toBe("Coffee");
    const state = await t.run(async (ctx) => ({
      purchase: await ctx.db.get(source.purchase),
      expenses: await ctx.db.query("expenses").collect(),
      groups: await ctx.db.query("groups").collect()
    }));
    expect(state.purchase?.expense_ref).toBe(saved.expense._id);
    expect(state.purchase?.review_status).toBe("converted");
    expect(state.expenses).toHaveLength(1);
    expect(state.groups).toHaveLength(1);
    await expect(
      owner.mutation(api.expenses.createV2, { ...args, id: "duplicate_expense" })
    ).rejects.toThrow("already converted");
  });

  test("rejects a changed purchase total without creating a ledger or consuming the source", async () => {
    const { t, owner, source, args } = await setup();
    await t.run((ctx) => ctx.db.patch(source.purchase, { amount_minor: 2100 }));
    await expect(owner.mutation(api.expenses.createV2, args)).rejects.toThrow(
      "Purchase amount or currency changed"
    );
    expect(await t.run((ctx) => ctx.db.query("groups").collect())).toEqual([]);
    expect((await t.run((ctx) => ctx.db.get(source.purchase)))?.expense_ref).toBeUndefined();
  });

  test("friendship failure rolls back the source and transient ledger together", async () => {
    const { t, owner, source, args } = await setup();
    await t.run(async (ctx) => {
      const friend = await ctx.db.query("account_friends").first();
      await ctx.db.delete(friend!._id);
    });
    await expect(owner.mutation(api.expenses.createV2, args)).rejects.toThrow(
      "not a confirmed friend"
    );
    expect(await t.run((ctx) => ctx.db.query("groups").collect())).toEqual([]);
    expect((await t.run((ctx) => ctx.db.get(source.purchase)))?.review_status).toBe("new");
  });

  test.each([
    { pending: true },
    { removed: true },
    { amount_minor: -100 },
    { currency_code: "CAD" }
  ])("rejects nonconvertible purchase %j", async (patch) => {
    const { t, owner, source, args } = await setup();
    await t.run((ctx) => ctx.db.patch(source.purchase, patch));
    await expect(owner.mutation(api.expenses.createV2, args)).rejects.toThrow(
      "posted USD purchase"
    );
    expect(await t.run((ctx) => ctx.db.query("expenses").collect())).toEqual([]);
  });

  test("an existing expense cannot be reused to consume a second source", async () => {
    const { t, owner, source, args } = await setup();
    const { purchase_id: _purchaseID, purchase_revision: _purchaseRevision, ...manualArgs } = args;
    await owner.mutation(api.expenses.createV2, manualArgs);
    await expect(owner.mutation(api.expenses.createV2, args)).rejects.toThrow("already exists");
    expect((await t.run((ctx) => ctx.db.get(source.purchase)))?.expense_ref).toBeUndefined();
  });

  test("owner-only queries and mutations never expose provider credentials", async () => {
    const { owner, stranger, source, args } = await setup();
    const list = await owner.query(listPurchases, {});
    expect(list.purchases).toHaveLength(1);
    expect(JSON.stringify(list)).not.toMatch(/private|access_token|item_id|owner_id/);
    expect((await stranger.query(listPurchases, {})).purchases).toEqual([]);
    await expect(
      stranger.mutation(dismissPurchase, { purchase_id: source.purchase })
    ).rejects.toThrow("Purchase not found");
    await expect(
      stranger.mutation(api.expenses.createV2, { ...args, expected_account_id: "other_owner" })
    ).rejects.toThrow("Purchase not found");
    await expect(
      owner.query(listPurchases, { expected_account_id: "other_owner" })
    ).rejects.toThrow("account changed");
    await owner.mutation(dismissPurchase, { purchase_id: source.purchase });
    expect((await owner.query(listPurchases, {})).purchases[0].review_status).toBe("dismissed");
  });
});

test("rejects stale revisions even when a modified purchase amount returns to its original value", async () => {
  const { t, owner, source, args } = await setup();
  await t.run((ctx) => ctx.db.patch(source.purchase, { revision: 3 }));
  await expect(owner.mutation(api.expenses.createV2, args)).rejects.toThrow("Purchase changed");
});

test("deleting a converted expense does not make its purchase reusable", async () => {
  const { t, owner, source, args } = await setup();
  const saved = await owner.mutation(api.expenses.createV2, args);
  await owner.mutation(api.expenses.deleteExpense, { id: args.id, financial_contract_version: 2 });
  expect(await t.run((ctx) => ctx.db.get(saved.expense._id))).toBeNull();
  await expect(owner.mutation(api.expenses.createV2, args)).rejects.toThrow("already converted");
  expect((await t.run((ctx) => ctx.db.get(source.purchase)))?.review_status).toBe("converted");
});

test("a disconnected account, dismissed purchase, or foreign payer cannot be confirmed", async () => {
  const { t, owner, source, args } = await setup();
  await expect(
    owner.mutation(api.expenses.createV2, { ...args, paid_by_member_id: "friend_member" })
  ).rejects.toThrow("payer must be the current account");
  await t.run((ctx) => ctx.db.patch(source.connection, { status: "disconnected" }));
  await expect(owner.mutation(api.expenses.createV2, args)).rejects.toThrow("Reconnect");
  await t.run((ctx) => ctx.db.patch(source.connection, { status: "active" }));
  await owner.mutation(dismissPurchase, { purchase_id: source.purchase });
  await expect(owner.mutation(api.expenses.createV2, args)).rejects.toThrow("dismissed");
});

test("unauthenticated clients cannot read or consume purchases", async () => {
  const { t, args } = await setup();
  await expect(t.query(listPurchases, {})).rejects.toThrow("Unauthenticated");
  await expect(t.mutation(api.expenses.createV2, args)).rejects.toThrow("Unauthenticated");
});

test("clear-all drains private imports and schedules credential revocation before completion", async () => {
  vi.useFakeTimers();
  try {
    const { t, owner, source } = await setup();
    await t.run((ctx) =>
      ctx.db.insert("purchase_link_sessions", {
        owner_id: source.owner,
        link_token: "encrypted-link-token",
        environment: "sandbox",
        created_at: 1,
        expires_at: 100,
        completed: false
      })
    );
    let result = await owner.mutation(api.expenses.clearAllForUserV2, {
      financial_contract_version: 2
    });
    let steps = 0;
    while (result.inProgress && steps++ < 12)
      result = await owner.mutation(api.expenses.clearAllForUserV2, {
        financial_contract_version: 2,
        cutoff: result.cutoff
      });
    expect(result.inProgress).toBe(false);
    expect(await t.run((ctx) => ctx.db.query("imported_purchases").collect())).toEqual([]);
    expect(await t.run((ctx) => ctx.db.query("purchase_connections").collect())).toEqual([]);
    expect(await t.run((ctx) => ctx.db.query("purchase_connection_secrets").collect())).toEqual([]);
    expect(await t.run((ctx) => ctx.db.query("purchase_link_sessions").collect())).toEqual([]);
    const jobs = await t.run((ctx) => ctx.db.system.query("_scheduled_functions").collect());
    expect(jobs.some((job) => job.name === "purchaseConnections:revokeDetached")).toBe(true);
  } finally {
    vi.clearAllTimers();
    vi.useRealTimers();
  }
});

test("account deletion drains source data and credentials before completing", async () => {
  vi.useFakeTimers();
  try {
    const { t, owner, source } = await setup();
    await t.run(async (ctx) => {
      await ctx.db.patch(source.owner, { status: "deleting" });
      await ctx.db.insert("sync_materialization_state", {
        key: "group_visibility_v1",
        status: "ready",
        processed: 0,
        updated_at: 1
      });
      await ctx.db.insert("cleanup_email_materialization_state", {
        key: "cleanup_email_canonicalization_v1",
        status: "ready",
        phase: "complete",
        processed: 0,
        retry_count: 0,
        updated_at: 1
      });
      await ctx.db.insert("account_deletion_progress", {
        auth_subject: "purchase_owner",
        account_id: source.owner,
        account_auth_id: "purchase_owner",
        account_email: "purchase@example.com",
        member_ids: ["owner_member"],
        request_id: "purchase_owner",
        tombstone_email: `deleted+${source.owner}@payback.invalid`,
        phase: "finalize",
        fence_activated: true,
        group_visibility_ready_at_fence: true,
        shared_group_scan_completed: true,
        friendships_unlinked: 0,
        processed_count: 0,
        started_at: 1,
        updated_at: 1
      });
    });
    let result = await owner.mutation(api.cleanup.selfDeleteAccount, {
      clientCapability: "bounded_progress_v1"
    });
    for (let i = 0; result.inProgress && i < 80; i++)
      result = await owner.mutation(api.cleanup.selfDeleteAccount, {
        clientCapability: "bounded_progress_v1"
      });
    expect(result.success).toBe(true);
    expect(await t.run((ctx) => ctx.db.query("imported_purchases").collect())).toEqual([]);
    expect(await t.run((ctx) => ctx.db.query("purchase_connections").collect())).toEqual([]);
    expect(await t.run((ctx) => ctx.db.query("purchase_connection_secrets").collect())).toEqual([]);
    expect((await t.run((ctx) => ctx.db.get(source.owner)))?.status).toBe("deleted");
  } finally {
    vi.clearAllTimers();
    vi.useRealTimers();
  }
});

test("concurrent confirmation retries create one expense and one ledger", async () => {
  const { t, owner, args } = await setup();
  const [first, second] = await Promise.all([
    owner.mutation(api.expenses.createV2, args),
    owner.mutation(api.expenses.createV2, args)
  ]);
  expect(first.expense._id).toBe(second.expense._id);
  expect(await t.run((ctx) => ctx.db.query("expenses").collect())).toHaveLength(1);
  expect(await t.run((ctx) => ctx.db.query("groups").collect())).toHaveLength(1);
});

test("the exact provider transaction cannot be converted again through another connection", async () => {
  const { t, owner, source, args } = await setup();
  await owner.mutation(api.expenses.createV2, args);
  const otherPurchase = await t.run(async (ctx) => {
    const original = await ctx.db.get(source.purchase);
    const connection = await ctx.db.insert("purchase_connections", {
      owner_id: source.owner,
      item_id: "relinked_item",
      institution_name: "Bank",
      environment: "sandbox",
      status: "active",
      generation: 1,
      created_at: 2,
      updated_at: 2
    });
    const {
      _id: _purchaseId,
      _creationTime: _creationTime,
      expense_ref: _expenseRef,
      ...data
    } = original!;
    return await ctx.db.insert("imported_purchases", {
      ...data,
      connection_id: connection,
      review_status: "new",
      revision: 1
    });
  });
  await expect(
    owner.mutation(api.expenses.createV2, {
      ...args,
      id: "relinked_expense",
      purchase_id: otherPurchase
    })
  ).rejects.toThrow("already converted");
  expect(await t.run((ctx) => ctx.db.query("expenses").collect())).toHaveLength(1);
});

test("an unrounded bank amount blocks a save even if the exclusion text is missing", async () => {
  const { t, owner, source, args } = await setup();
  await t.run((ctx) => ctx.db.patch(source.purchase, { unrounded_amount: "20.012" }));
  await expect(owner.mutation(api.expenses.createV2, args)).rejects.toThrow("whole cents");
  expect(await t.run((ctx) => ctx.db.query("expenses").first())).toBeNull();
  expect(await t.run((ctx) => ctx.db.query("groups").first())).toBeNull();
});

test("transfer and credit-card payment sources cannot become expenses", async () => {
  const { t, owner, source, args } = await setup();
  await t.run((ctx) =>
    ctx.db.patch(source.purchase, {
      excluded_reason: "Transfers and payments cannot become shared expenses."
    })
  );
  await expect(owner.mutation(api.expenses.createV2, args)).rejects.toThrow(
    "Transfers and payments"
  );
  expect(await t.run((ctx) => ctx.db.query("expenses").collect())).toEqual([]);
});

test("the first clear-all batch fences every earlier in-flight bank connection", async () => {
  vi.useFakeTimers();
  try {
    const { t, owner, source } = await setup();
    const sessions = await t.run(async (ctx) => {
      const ids: Id<"purchase_link_sessions">[] = [];
      for (let i = 0; i < 5; i++)
        ids.push(
          await ctx.db.insert("purchase_link_sessions", {
            owner_id: source.owner,
            link_token: "encrypted-link-token",
            environment: "sandbox",
            lease: `lease_${i}`,
            lease_expires_at: Date.now() + 100_000,
            created_at: 1,
            expires_at: Date.now() + 100_000,
            completed: false
          })
        );
      return ids;
    });
    await owner.mutation(api.expenses.clearAllForUserV2, { financial_contract_version: 2 });
    await expect(
      t.mutation(makeFunctionReference<"mutation">("purchaseConnectionStore:storeConnection"), {
        session_id: sessions[4],
        lease: "lease_4",
        item_id: "late-item",
        access_token: "encrypted-late-token",
        institution_name: "Bank"
      })
    ).rejects.toThrow("expired");
    expect(await t.run((ctx) => ctx.db.query("purchase_link_sessions").collect())).toEqual([]);
  } finally {
    vi.clearAllTimers();
    vi.useRealTimers();
  }
});

const duplicateCandidates = makeFunctionReference<"query">("purchases:duplicateCandidates");
const resolveDuplicate = makeFunctionReference<"mutation">("purchases:resolveDuplicate");
async function reconnectCandidate(f: Awaited<ReturnType<typeof setup>>) {
  return await f.t.run(async (ctx) => {
    const original = (await ctx.db.get(f.source.purchase))!;
    const connection = await ctx.db.insert("purchase_connections", {
      owner_id: f.source.owner,
      item_id: "new-item",
      institution_name: "Bank",
      environment: "sandbox",
      status: "active",
      generation: 1,
      created_at: 2,
      updated_at: 2
    });
    const { _id, _creationTime, ...data } = original;
    return await ctx.db.insert("imported_purchases", {
      ...data,
      connection_id: connection,
      provider_transaction_id: "new-provider-id",
      provider_account_id: "new-account-id"
    });
  });
}

test("reconnected candidates require explicit review without silently merging equal purchases", async () => {
  const f = await setup();
  const candidate = await reconnectCandidate(f);
  const review = await f.owner.query(duplicateCandidates, { purchase_id: f.source.purchase });
  expect(review.candidates.map((row: { id: string }) => row.id)).toEqual([candidate]);
  expect(review.has_more).toBe(false);
  await expect(f.owner.mutation(api.expenses.createV2, f.args)).rejects.toThrow(
    "Review possible duplicates"
  );
  expect(await f.t.run((ctx) => ctx.db.query("expenses").collect())).toEqual([]);
  await f.owner.mutation(resolveDuplicate, {
    purchase_id: f.source.purchase,
    purchase_revision: 1,
    candidate_id: candidate,
    candidate_revision: 1,
    resolution: "distinct"
  });
  expect(
    (await f.owner.query(duplicateCandidates, { purchase_id: f.source.purchase })).candidates
  ).toEqual([]);
  expect((await f.owner.query(duplicateCandidates, { purchase_id: candidate })).candidates).toEqual(
    []
  );
  await f.owner.mutation(api.expenses.createV2, f.args);
  // A status transition does not revoke the explicit decision about identical source content.
  expect((await f.owner.query(duplicateCandidates, { purchase_id: candidate })).candidates).toEqual(
    []
  );
  await f.owner.mutation(api.expenses.createV2, {
    ...f.args,
    id: "second-actual-purchase",
    purchase_id: candidate
  });
  expect(await f.t.run((ctx) => ctx.db.query("expenses").collect())).toHaveLength(2);
});

test("reconnecting can keep the active copy of the same bank transaction", async () => {
  const f = await setup();
  const candidate = await reconnectCandidate(f);
  await f.t.run(async (ctx) => {
    const old = (await ctx.db.get(candidate))!;
    await ctx.db.patch(old.connection_id, { status: "disconnected" });
    await ctx.db.patch(candidate, { provider_transaction_id: "transaction_private" });
  });
  const review = await f.owner.query(duplicateCandidates, { purchase_id: f.source.purchase });
  expect(review.candidates[0]).toMatchObject({
    id: candidate,
    same_transaction: true,
    source: "inactive_bank"
  });
  const decision = {
    purchase_id: f.source.purchase,
    purchase_revision: 1,
    candidate_id: candidate,
    candidate_revision: 1,
    resolution: "keep_selected"
  };
  await expect(f.stranger.mutation(resolveDuplicate, decision)).rejects.toThrow();
  await expect(
    f.owner.mutation(resolveDuplicate, { ...decision, candidate_revision: 0 })
  ).rejects.toThrow("changed");
  await expect(
    f.owner.mutation(resolveDuplicate, { ...decision, resolution: "distinct" })
  ).rejects.toThrow("same transaction");
  await expect(
    f.owner.mutation(resolveDuplicate, { ...decision, resolution: "duplicate" })
  ).rejects.toThrow("inactive");
  const result = await f.owner.mutation(resolveDuplicate, decision);
  expect(result).toMatchObject({ id: f.source.purchase, review_status: "new", revision: 1 });
  expect(await f.t.run((ctx) => ctx.db.get(candidate))).toMatchObject({
    review_status: "dismissed",
    revision: 2
  });
  await f.owner.mutation(api.expenses.createV2, f.args);
  expect(await f.t.run((ctx) => ctx.db.query("expenses").collect())).toHaveLength(1);
});

test("keeping a selected purchase cannot dismiss a converted candidate or keep an inactive source", async () => {
  const f = await setup();
  await f.owner.mutation(api.expenses.createV2, f.args);
  const candidate = await reconnectCandidate(f);
  await f.t.run((ctx) =>
    ctx.db.patch(candidate, {
      review_status: "new",
      expense_ref: undefined,
      revision: 1
    })
  );
  const previous = (await f.t.run((ctx) => ctx.db.get(f.source.purchase)))!;
  const decision = {
    purchase_id: candidate,
    purchase_revision: 1,
    candidate_id: f.source.purchase,
    candidate_revision: previous.revision,
    resolution: "keep_selected"
  };
  await expect(f.owner.mutation(resolveDuplicate, decision)).rejects.toThrow("already converted");
  expect(await f.t.run((ctx) => ctx.db.get(f.source.purchase))).toMatchObject({
    review_status: "converted"
  });
  const other = await setup();
  const active = await reconnectCandidate(other);
  await other.t.run((ctx) => ctx.db.patch(other.source.connection, { status: "disconnected" }));
  await expect(
    other.owner.mutation(resolveDuplicate, {
      ...decision,
      purchase_id: other.source.purchase,
      candidate_id: active,
      candidate_revision: 1
    })
  ).rejects.toThrow(/Reconnect/);
  expect((await other.t.run((ctx) => ctx.db.get(active)))?.review_status).toBe("new");
});

test("duplicate dismissal never consumes the candidate and rejects stale or foreign decisions", async () => {
  const f = await setup();
  const candidate = await reconnectCandidate(f);
  const decision = {
    purchase_id: f.source.purchase,
    purchase_revision: 1,
    candidate_id: candidate,
    candidate_revision: 1,
    resolution: "duplicate"
  };
  await expect(
    f.stranger.query(duplicateCandidates, { purchase_id: f.source.purchase })
  ).rejects.toThrow("not found");
  await expect(f.stranger.mutation(resolveDuplicate, decision)).rejects.toThrow("not found");
  await expect(
    f.owner.mutation(resolveDuplicate, { ...decision, candidate_revision: 99 })
  ).rejects.toThrow("changed");
  const result = await f.owner.mutation(resolveDuplicate, decision);
  expect(result.review_status).toBe("dismissed");
  expect((await f.t.run((ctx) => ctx.db.get(candidate)))?.review_status).toBe("new");
  expect(await f.t.run((ctx) => ctx.db.query("expenses").collect())).toEqual([]);
});

test("a corrected provider source invalidates duplicate decisions", async () => {
  const f = await setup();
  const candidate = await reconnectCandidate(f);
  await f.owner.mutation(resolveDuplicate, {
    purchase_id: f.source.purchase,
    purchase_revision: 1,
    candidate_id: candidate,
    candidate_revision: 1,
    resolution: "distinct"
  });
  await f.t.run((ctx) => ctx.db.patch(candidate, { description: "Corrected source", revision: 2 }));
  expect(
    (await f.owner.query(duplicateCandidates, { purchase_id: f.source.purchase })).candidates
  ).toHaveLength(1);
  await expect(f.owner.mutation(api.expenses.createV2, f.args)).rejects.toThrow(
    "Review possible duplicates"
  );
});

test("same-connection and different-merchant purchases are not conflated; exact IDs cannot be overridden", async () => {
  const f = await setup();
  const candidate = await reconnectCandidate(f);
  await f.t.run((ctx) => ctx.db.patch(candidate, { merchant: "Different store" }));
  expect(
    (await f.owner.query(duplicateCandidates, { purchase_id: f.source.purchase })).candidates
  ).toEqual([]);
  await f.t.run((ctx) =>
    ctx.db.patch(candidate, { merchant: "Coffee", connection_id: f.source.connection })
  );
  expect(
    (await f.owner.query(duplicateCandidates, { purchase_id: f.source.purchase })).candidates
  ).toEqual([]);
});

test("older actionable purchases remain reachable after a full page of dismissed sources", async () => {
  const f = await setup();
  await f.t.run(async (ctx) => {
    const original = (await ctx.db.get(f.source.purchase))!;
    const { _id, _creationTime, ...data } = original;
    for (let i = 0; i < 205; i++)
      await ctx.db.insert("imported_purchases", {
        ...data,
        date: "2026-11-02",
        provider_transaction_id: `dismissed-${i}`,
        review_status: "dismissed"
      });
  });
  const first = await f.owner.query(listPurchases, {});
  expect(first.purchases).toHaveLength(200);
  expect(first.has_more).toBe(true);
  expect(first.next_cursor).toBeTypeOf("string");
  const second = await f.owner.query(listPurchases, { cursor: first.next_cursor });
  expect(second.purchases.some((row: { id: string }) => row.id === f.source.purchase)).toBe(true);
  expect(second.has_more).toBe(false);
  expect((await f.stranger.query(listPurchases, { cursor: first.next_cursor })).purchases).toEqual(
    []
  );
});

test("the first clear batch fences sync and confirmation on every connection even while sessions drain", async () => {
  const f = await setup();
  const candidate = await reconnectCandidate(f);
  const connection = await f.t.run(async (ctx) => {
    const row = (await ctx.db.get(candidate))!;
    await ctx.db.insert("purchase_connection_secrets", {
      connection_id: row.connection_id,
      access_token: "encrypted"
    });
    await ctx.db.insert("purchase_link_sessions", {
      owner_id: f.source.owner,
      link_token: "encrypted",
      environment: "sandbox",
      completed: false,
      created_at: 1,
      expires_at: Date.now() + 10000
    });
    return row.connection_id;
  });
  await f.t.mutation(makeFunctionReference<"mutation">("purchaseConnectionStore:claimSync"), {
    connection_id: connection,
    lease: "pending-sync"
  });
  await f.owner.mutation(api.expenses.clearAllForUserV2, { financial_contract_version: 2 });
  expect(
    await f.t.mutation(
      makeFunctionReference<"mutation">("purchaseConnectionStore:applySyncChunk"),
      {
        connection_id: connection,
        generation: 1,
        lease: "pending-sync",
        transactions: [],
        removed: ["new-provider-id"]
      }
    )
  ).toBe(false);
  await expect(
    f.owner.mutation(api.expenses.createV2, { ...f.args, purchase_id: candidate })
  ).rejects.toThrow("Reconnect");
  expect((await f.t.run((ctx) => ctx.db.get(candidate)))?.removed).toBe(false);
});

test("an exact provider transaction cannot be declared distinct to bypass deduplication", async () => {
  const f = await setup();
  const candidate = await reconnectCandidate(f);
  await f.t.run((ctx) =>
    ctx.db.patch(candidate, { provider_transaction_id: "transaction_private" })
  );
  await expect(
    f.owner.mutation(resolveDuplicate, {
      purchase_id: f.source.purchase,
      purchase_revision: 1,
      candidate_id: candidate,
      candidate_revision: 1,
      resolution: "distinct"
    })
  ).rejects.toThrow("same transaction");
  expect(
    (await f.owner.query(duplicateCandidates, { purchase_id: f.source.purchase })).candidates
  ).toHaveLength(1);
  expect((await f.t.run((ctx) => ctx.db.get(f.source.purchase)))?.distinct_reviews).toBeUndefined();
});

test("a receipt converts through the atomic source path without publishing private receipt details", async () => {
  const f = await setup();
  const receipt = await f.owner.mutation(api.purchases.createReceipt, {
    expected_account_id: "purchase_owner",
    request_id: "receipt-conversion",
    merchant: "Receipt Coffee",
    date: "2026-11-01",
    amount_minor: 2001,
    receipt_text: "PRIVATE-RECEIPT-TEXT",
    items: [{ id: "item", name: "PRIVATE-ITEM-NAME", amount_minor: 1801 }],
    tax_minor: 100,
    tip_minor: 100,
    discount_minor: 0
  });
  const args = { ...f.args, purchase_id: receipt.id, purchase_revision: receipt.revision };
  const saved = await f.owner.mutation(api.expenses.createV2, args);
  const retry = await f.owner.mutation(api.expenses.createV2, args);
  expect(retry.expense._id).toBe(saved.expense._id);
  expect((await f.t.run((ctx) => ctx.db.get(receipt.id)))?.expense_ref).toBe(saved.expense._id);
  expect(JSON.stringify(saved.expense)).not.toMatch(/PRIVATE|receipt_text|source_kind|items/);
  expect(await f.t.run((ctx) => ctx.db.query("expenses").collect())).toHaveLength(1);
  expect(await f.t.run((ctx) => ctx.db.query("groups").collect())).toHaveLength(1);
});

test("re-entering the same receipt under a new request requires review even in the shared receipt container", async () => {
  const f = await setup();
  const receiptInput = {
    expected_account_id: "purchase_owner",
    request_id: "first-copy",
    merchant: "Receipt Dinner",
    date: "2026-11-01",
    amount_minor: 2001,
    receipt_text: "Dinner 20.01",
    items: [{ id: "dinner", name: "Dinner", amount_minor: 2001 }],
    tax_minor: 0,
    tip_minor: 0,
    discount_minor: 0
  };
  const first = await f.owner.mutation(api.purchases.createReceipt, receiptInput);
  const second = await f.owner.mutation(api.purchases.createReceipt, {
    ...receiptInput,
    request_id: "second-copy"
  });
  expect(first.connection_id).toBe(second.connection_id);
  expect(
    (await f.owner.query(duplicateCandidates, { purchase_id: first.id })).candidates.map(
      (row: { id: string }) => row.id
    )
  ).toEqual([second.id]);
  await expect(
    f.owner.mutation(api.expenses.createV2, { ...f.args, purchase_id: first.id })
  ).rejects.toThrow("Review possible duplicates");
  await f.owner.mutation(resolveDuplicate, {
    purchase_id: first.id,
    purchase_revision: 1,
    candidate_id: second.id,
    candidate_revision: 1,
    resolution: "distinct"
  });
  await f.owner.mutation(api.expenses.createV2, { ...f.args, purchase_id: first.id });
  await f.owner.mutation(api.expenses.createV2, {
    ...f.args,
    purchase_id: second.id,
    id: "second-distinct-receipt"
  });
  expect(await f.t.run((ctx) => ctx.db.query("expenses").collect())).toHaveLength(2);
});

test("an owner can dismiss an inactive bank source while confirmation stays fenced", async () => {
  const { t, owner, stranger, source, args } = await setup();
  await t.run((ctx) => ctx.db.patch(source.connection, { status: "disconnected" }));
  await expect(
    stranger.mutation(dismissPurchase, { purchase_id: source.purchase })
  ).rejects.toThrow("Purchase not found");
  await expect(owner.mutation(api.expenses.createV2, args)).rejects.toThrow("Reconnect");
  await owner.mutation(dismissPurchase, { purchase_id: source.purchase });
  expect((await t.run((ctx) => ctx.db.get(source.purchase)))?.review_status).toBe("dismissed");
  expect(await t.run((ctx) => ctx.db.query("expenses").collect())).toEqual([]);
});

async function combinedPurchases() {
  const f = await setup();
  const second = await reconnectCandidate(f);
  await f.t.run((ctx) =>
    ctx.db.patch(second, {
      amount_minor: 1254,
      merchant: "Private cab",
      description: "Private pickup"
    })
  );
  const { purchase_id, purchase_revision, ...expense } = f.args;
  const args = {
    ...expense,
    description: "Sunday outing",
    total_amount: 32.55,
    splits: expense.splits.map((split, i) => ({ ...split, amount: i === 0 ? 20.01 : 12.54 })),
    purchase_sources: [
      { id: purchase_id, revision: purchase_revision },
      { id: second, revision: 1 }
    ]
  };
  return { ...f, second, combined: args };
}

describe("combined private purchases", () => {
  test("eight distinct charges can be combined, a ninth valid charge must wait", async () => {
    const f = await combinedPurchases();
    const extra = await f.t.run(async (ctx) => {
      const { _id, _creationTime, ...first } = (await ctx.db.get(f.source.purchase))!;
      const refs: Array<{ id: Id<"imported_purchases">; revision: number }> = [];
      for (let i = 0; i < 7; i++) {
        const id = await ctx.db.insert("imported_purchases", {
          ...first,
          merchant: "Stop " + i,
          provider_transaction_id: "topup-" + i,
          amount_minor: 100
        });
        refs.push({ id, revision: 1 });
      }
      return refs;
    });
    const args = (n: number) => ({
      ...f.combined,
      total_amount: (3255 + 100 * n) / 100,
      splits: f.combined.splits.map((row, i) =>
        i ? row : { ...row, amount: (2001 + 100 * n) / 100 }
      ),
      purchase_sources: [...f.combined.purchase_sources, ...extra.slice(0, n)]
    });
    await expect(f.owner.mutation(api.expenses.createV2, args(7))).rejects.toThrow("two and eight");
    const result = await f.owner.mutation(api.expenses.createV2, args(6));
    expect(result.expense.total_amount).toBe(38.55);
    await f.t.run(async (ctx) => {
      const purchases = await ctx.db.query("imported_purchases").collect();
      expect(purchases.filter((row) => row.expense_ref === result.expense._id)).toHaveLength(8);
      expect((await ctx.db.get(extra[6].id))?.review_status).toBe("new");
    });
  });

  test("one confirmed expense consumes all sources together and can be retried in either order", async () => {
    const f = await combinedPurchases();
    const [one, two] = await Promise.all([
      f.owner.mutation(api.expenses.createV2, f.combined),
      f.owner.mutation(api.expenses.createV2, {
        ...f.combined,
        purchase_sources: [...f.combined.purchase_sources].reverse()
      })
    ]);
    expect(one.expense._id).toBe(two.expense._id);
    expect(one.expense.total_amount).toBe(32.55);
    expect(JSON.stringify(one)).not.toMatch(
      /Private pickup|Private cab|purchase_sources|transaction_private/
    );
    await f.t.run(async (ctx) => {
      expect(await ctx.db.query("expenses").collect()).toHaveLength(1);
      expect(await ctx.db.query("groups").collect()).toHaveLength(1);
      for (const ref of f.combined.purchase_sources) {
        const row = await ctx.db.get(ref.id);
        expect(row?.review_status).toBe("converted");
        expect(row?.expense_ref).toEqual(one.expense._id);
      }
    });
    await expect(f.owner.mutation(api.expenses.createV2, f.args)).rejects.toThrow();
    await expect(
      f.owner.mutation(api.expenses.createV2, { ...f.combined, id: "another_expense" })
    ).rejects.toThrow();
  });

  test.each([
    "foreign",
    "stale",
    "pending",
    "deleted",
    "disconnected",
    "same_transaction",
    "duplicate_review",
    "dismissed",
    "wrong_sum",
    "repeated",
    "mixed",
    "unbounded"
  ] as const)(
    "rejects %s sources without consuming the first purchase or creating a ledger",
    async (reason) => {
      const f = await combinedPurchases();
      const args = f.combined;
      await f.t.run(async (ctx) => {
        const second = (await ctx.db.get(f.second))!;
        if (reason === "foreign") {
          const account = (await ctx.db.query("accounts").collect()).find(
            (a) => a._id !== f.source.owner
          )!;
          await ctx.db.patch(f.second, { owner_id: account._id });
        }
        if (reason === "stale") await ctx.db.patch(f.second, { revision: 2 });
        if (reason === "pending") await ctx.db.patch(f.second, { pending: true });
        if (reason === "deleted") await ctx.db.delete(f.second);
        if (reason === "disconnected")
          await ctx.db.patch(second.connection_id, { status: "disconnected" });
        if (reason === "dismissed") await ctx.db.patch(f.second, { review_status: "dismissed" });
        if (reason === "same_transaction")
          await ctx.db.patch(f.second, { provider_transaction_id: "transaction_private" });
        if (reason === "duplicate_review") {
          const { _id, _creationTime, ...copy } = second;
          await ctx.db.insert("imported_purchases", {
            ...copy,
            connection_id: f.source.connection,
            provider_transaction_id: "third"
          });
        }
      });
      if (reason === "wrong_sum") {
        args.total_amount = 32.54;
        args.splits[0].amount = 20;
      }
      if (reason === "repeated") {
        args.purchase_sources[1] = args.purchase_sources[0];
        args.total_amount = 40.02;
        args.splits[1].amount = 20.01;
      }
      if (reason === "mixed")
        Object.assign(args, { purchase_id: f.source.purchase, purchase_revision: 1 });
      if (reason === "unbounded") args.purchase_sources = Array(9).fill(args.purchase_sources[0]);
      await expect(f.owner.mutation(api.expenses.createV2, args)).rejects.toThrow();
      await f.t.run(async (ctx) => {
        expect((await ctx.db.get(f.source.purchase))?.review_status).toBe("new");
        expect(await ctx.db.query("expenses").collect()).toHaveLength(0);
        expect(await ctx.db.query("groups").collect()).toHaveLength(0);
      });
    }
  );
});
