import { convexTest } from "convex-test";
import { expect, test } from "vitest";
import { api } from "../_generated/api";
import schema from "../schema";
import { modules } from "../test.setup";

function identityFor(email: string, subject: string) {
  return {
    subject,
    email,
    name: subject,
    pictureUrl: "http://placeholder.com",
    tokenIdentifier: subject,
    issuer: "http://placeholder.com",
    emailVerified: true,
    updatedAt: "2023-01-01"
  };
}

function buildDirectExpenseArgs(args: {
  expenseId: string;
  groupId: string;
  ownerMemberId: string;
  otherMemberId: string;
}) {
  return {
    financial_contract_version: 2,
    currency_code: "USD",
    id: args.expenseId,
    group_id: args.groupId,
    context_kind: "direct" as const,
    description: "Direct test expense",
    date: Date.now(),
    total_amount: 20,
    paid_by_member_id: args.ownerMemberId,
    involved_member_ids: [args.ownerMemberId, args.otherMemberId],
    splits: [
      {
        id: `${args.expenseId}_split_owner`,
        member_id: args.ownerMemberId,
        amount: 10,
        is_settled: false
      },
      {
        id: `${args.expenseId}_split_other`,
        member_id: args.otherMemberId,
        amount: 10,
        is_settled: false
      }
    ],
    is_settled: false,
    participant_member_ids: [args.ownerMemberId, args.otherMemberId],
    participants: [
      { member_id: args.ownerMemberId, name: "Owner" },
      { member_id: args.otherMemberId, name: "Friend" }
    ]
  };
}

async function directExpenseFixture() {
  const t = convexTest(schema, modules);
  const now = Date.now();
  const groupId = "ee5c4e20-a456-4cc9-93ab-5513583c37b5";

  await t.run(async (ctx) => {
    await ctx.db.insert("accounts", {
      id: "owner_auth_id",
      email: "owner@example.com",
      display_name: "Owner",
      member_id: "owner_member",
      created_at: now
    });
    await ctx.db.insert("account_friends", {
      account_email: "owner@example.com",
      member_id: "friend_member",
      name: "Friend",
      profile_avatar_color: "#000000",
      has_linked_account: false,
      link_state: "unlinked",
      status: "manual",
      updated_at: now
    });
  });

  const ownerCtx = t.withIdentity(identityFor("owner@example.com", "owner_auth_id"));
  return { t, ownerCtx, groupId };
}

test("expenses:create atomically creates the direct expense ledger for the first expense", async () => {
  const { t, ownerCtx, groupId } = await directExpenseFixture();
  await expect(
    ownerCtx.mutation(
      api.expenses.create,
      buildDirectExpenseArgs({
        expenseId: "first_direct_expense",
        groupId,
        ownerMemberId: "owner_member",
        otherMemberId: "friend_member"
      })
    )
  ).resolves.toBeDefined();

  const result = await t.run(async (ctx) => ({
    group: await ctx.db
      .query("groups")
      .withIndex("by_client_id", (q) => q.eq("id", groupId))
      .unique(),
    expense: await ctx.db
      .query("expenses")
      .withIndex("by_client_id", (q) => q.eq("id", "first_direct_expense"))
      .unique()
  }));
  expect(result.group?.is_direct).toBe(true);
  expect(result.group?.members.map((member) => member.id)).toEqual([
    "owner_member",
    "friend_member"
  ]);
  expect(result.expense?.group_ref).toBe(result.group?._id);
});

test("a zero-share payer must belong to both a new and a reused direct ledger", async () => {
  const { t, ownerCtx, groupId } = await directExpenseFixture();
  const actor = { financial_contract_version: 2, expected_account_id: "owner_auth_id" };
  await t.run((ctx) =>
    ctx.db.insert("sync_materialization_state", {
      key: "user_expense_refs_v1",
      status: "ready",
      processed: 0,
      updated_at: Date.now()
    })
  );
  const reload = async () =>
    (
      await ownerCtx.query(api.expenses.listV2, {
        ...actor,
        paginationOpts: { cursor: null, numItems: 8 }
      })
    ).page;
  for (const [index, payer] of ["friend_member", "owner_member"].entries()) {
    const expense = buildDirectExpenseArgs({
      expenseId: `zero_share_${index}`,
      groupId,
      ownerMemberId: "owner_member",
      otherMemberId: "friend_member"
    });
    expense.paid_by_member_id = payer;
    expense.total_amount = index === 0 ? 15 : 40.88;
    expense.splits = expense.splits.map((row) => ({
      ...row,
      amount: row.member_id === payer ? 0 : expense.total_amount,
      is_settled: row.member_id === payer
    }));

    const snapshot = () =>
      t.run(async (ctx) => ({
        ledger: await ctx.db.query("groups").collect(),
        expenses: await ctx.db.query("expenses").collect(),
        visibility: await ctx.db.query("user_expenses").collect()
      }));
    const before = await snapshot();
    await expect(
      ownerCtx.mutation(api.expenses.createV2, {
        ...actor,
        ...expense,
        paid_by_member_id: "outsider"
      })
    ).rejects.toThrow(/payer must be one of the involved member IDs/i);
    expect(await snapshot()).toEqual(before);

    const saved = await ownerCtx.mutation(api.expenses.createV2, { ...actor, ...expense });
    expect(saved.group?.id).toBe(groupId);
    expect(saved.expense).toMatchObject({
      paid_by_member_id: payer,
      splits: expense.splits,
      group_id: groupId,
      is_settled: false
    });
    // Retrying the same save must not double the debt or reopen a settled share.
    await ownerCtx.mutation(api.expenses.createV2, { ...actor, ...expense });
    const debt = expense.splits.find((row) => row.member_id !== payer)!;
    const selection = { ...actor, expenseId: expense.id, splitIds: [debt.id] };
    await ownerCtx.mutation(api.expenses.setSettlementState, { ...selection, settled: true });
    await expect(
      ownerCtx.mutation(api.expenses.createV2, { ...actor, ...expense })
    ).rejects.toThrow("Cannot unsettle a settled split");
    const repaid = await reload();
    expect(repaid).toHaveLength(index + 1);
    expect(repaid.find((row) => row.id === expense.id)?.is_settled).toBe(true);

    await ownerCtx.mutation(api.expenses.setSettlementState, { ...selection, settled: false });
    const reopened = (await reload()).find((row) => row.id === expense.id);
    expect(reopened).toMatchObject({ is_settled: false, splits: expense.splits });
  }
  expect(await t.run(async (ctx) => ctx.db.query("groups").collect())).toHaveLength(1);
});

test("expenses:create leaves no direct expense ledger when friendship validation fails", async () => {
  const t = convexTest(schema, modules);
  const now = Date.now();
  const groupId = "1a4b434b-53b8-46ea-ad42-bb332ce6f647";

  await t.run(async (ctx) => {
    await ctx.db.insert("accounts", {
      id: "owner_auth_id",
      email: "owner@example.com",
      display_name: "Owner",
      member_id: "owner_member",
      created_at: now
    });
  });

  const ownerCtx = t.withIdentity(identityFor("owner@example.com", "owner_auth_id"));
  await expect(
    ownerCtx.mutation(
      api.expenses.create,
      buildDirectExpenseArgs({
        expenseId: "rejected_first_direct_expense",
        groupId,
        ownerMemberId: "owner_member",
        otherMemberId: "stranger_member"
      })
    )
  ).rejects.toThrow("not a confirmed friend");

  const remnants = await t.run(async (ctx) => ({
    group: await ctx.db
      .query("groups")
      .withIndex("by_client_id", (q) => q.eq("id", groupId))
      .unique(),
    expense: await ctx.db
      .query("expenses")
      .withIndex("by_client_id", (q) => q.eq("id", "rejected_first_direct_expense"))
      .unique()
  }));
  expect(remnants).toEqual({ group: null, expense: null });
});

test("expenses:create allows direct expense when involved member is an alias of a linked friend", async () => {
  const t = convexTest(schema, modules);
  const now = Date.now();

  const ownerDocId = await t.run(async (ctx) => {
    return await ctx.db.insert("accounts", {
      id: "owner_auth_id",
      email: "owner@example.com",
      display_name: "Owner",
      member_id: "owner_member",
      created_at: now
    });
  });

  await t.run(async (ctx) => {
    await ctx.db.insert("accounts", {
      id: "friend_auth_id",
      email: "friend@example.com",
      display_name: "Friend",
      member_id: "friend_canonical",
      alias_member_ids: ["friend_alias"],
      created_at: now
    });
    await ctx.db.insert("member_aliases", {
      canonical_member_id: "friend_canonical",
      alias_member_id: "friend_alias",
      source_account_id: "friend_auth_id",
      materialization_source: "account_alias",
      account_email: "owner@example.com",
      created_at: now
    });
    await ctx.db.insert("account_friends", {
      account_email: "owner@example.com",
      member_id: "friend_canonical",
      name: "Friend",
      profile_avatar_color: "#000000",
      has_linked_account: true,
      linked_account_id: "friend_auth_id",
      linked_account_email: "friend@example.com",
      linked_member_id: "friend_canonical",
      link_state: "linked",
      status: "accepted",
      updated_at: now
    });
    await ctx.db.insert("groups", {
      id: "direct_group_alias",
      name: "Owner + Friend",
      members: [
        { id: "owner_member", name: "Owner", is_current_user: true },
        { id: "friend_alias", name: "Friend" }
      ],
      owner_email: "owner@example.com",
      owner_account_id: "owner_auth_id",
      owner_id: ownerDocId,
      is_direct: true,
      created_at: now,
      updated_at: now
    });
  });

  const ownerCtx = t.withIdentity(identityFor("owner@example.com", "owner_auth_id"));

  const result = await ownerCtx.mutation(
    api.expenses.create,
    buildDirectExpenseArgs({
      expenseId: "direct_expense_alias",
      groupId: "direct_group_alias",
      ownerMemberId: "owner_member",
      otherMemberId: "friend_alias"
    })
  );

  expect(result).toBeDefined();
  const expenses = await t.run(async (ctx) => await ctx.db.query("expenses").collect());
  expect(expenses.length).toBe(1);
});

test("expenses:create allows direct expense for legacy friend rows without explicit status", async () => {
  const t = convexTest(schema, modules);
  const now = Date.now();

  const ownerDocId = await t.run(async (ctx) => {
    return await ctx.db.insert("accounts", {
      id: "owner_auth_id",
      email: "owner@example.com",
      display_name: "Owner",
      member_id: "owner_member",
      created_at: now
    });
  });

  await t.run(async (ctx) => {
    await ctx.db.insert("account_friends", {
      account_email: "owner@example.com",
      member_id: "legacy_friend_member",
      name: "Legacy Friend",
      profile_avatar_color: "#111111",
      has_linked_account: false,
      updated_at: now
    });
    await ctx.db.insert("groups", {
      id: "direct_group_legacy",
      name: "Owner + Legacy",
      members: [
        { id: "owner_member", name: "Owner", is_current_user: true },
        { id: "legacy_friend_member", name: "Legacy Friend" }
      ],
      owner_email: "owner@example.com",
      owner_account_id: "owner_auth_id",
      owner_id: ownerDocId,
      is_direct: true,
      created_at: now,
      updated_at: now
    });
  });

  const ownerCtx = t.withIdentity(identityFor("owner@example.com", "owner_auth_id"));

  const result = await ownerCtx.mutation(
    api.expenses.create,
    buildDirectExpenseArgs({
      expenseId: "direct_expense_legacy",
      groupId: "direct_group_legacy",
      ownerMemberId: "owner_member",
      otherMemberId: "legacy_friend_member"
    })
  );

  expect(result).toBeDefined();
  const expenses = await t.run(async (ctx) => await ctx.db.query("expenses").collect());
  expect(expenses.length).toBe(1);
});

test("expenses:create allows direct expense when friend is linked via linked_member_id fallback", async () => {
  const t = convexTest(schema, modules);
  const now = Date.now();

  const ownerDocId = await t.run(async (ctx) => {
    return await ctx.db.insert("accounts", {
      id: "owner_auth_id",
      email: "owner@example.com",
      display_name: "Owner",
      member_id: "owner_member",
      created_at: now
    });
  });

  await t.run(async (ctx) => {
    await ctx.db.insert("accounts", {
      id: "friend_auth_id",
      email: "friend@example.com",
      display_name: "Friend",
      member_id: "friend_canonical",
      created_at: now
    });
    // Legacy friend row still keyed by old member_id, but linked_member_id points to canonical identity.
    await ctx.db.insert("account_friends", {
      account_email: "owner@example.com",
      member_id: "friend_legacy_member",
      linked_member_id: "friend_canonical",
      name: "Friend",
      profile_avatar_color: "#123456",
      has_linked_account: true,
      linked_account_id: "friend_auth_id",
      linked_account_email: "friend@example.com",
      link_state: "linked",
      status: "accepted",
      updated_at: now
    });
    await ctx.db.insert("groups", {
      id: "direct_group_linked_member",
      name: "Owner + Friend",
      members: [
        { id: "owner_member", name: "Owner", is_current_user: true },
        { id: "friend_canonical", name: "Friend" }
      ],
      owner_email: "owner@example.com",
      owner_account_id: "owner_auth_id",
      owner_id: ownerDocId,
      is_direct: true,
      created_at: now,
      updated_at: now
    });
  });

  const ownerCtx = t.withIdentity(identityFor("owner@example.com", "owner_auth_id"));

  const result = await ownerCtx.mutation(
    api.expenses.create,
    buildDirectExpenseArgs({
      expenseId: "direct_expense_linked_member",
      groupId: "direct_group_linked_member",
      ownerMemberId: "owner_member",
      otherMemberId: "friend_canonical"
    })
  );

  expect(result).toBeDefined();
  const expenses = await t.run(async (ctx) => await ctx.db.query("expenses").collect());
  expect(expenses.length).toBe(1);
});

test("expenses:create allows direct expense when linked account carries legacy alias_member_ids", async () => {
  const t = convexTest(schema, modules);
  const now = Date.now();

  const ownerDocId = await t.run(async (ctx) => {
    return await ctx.db.insert("accounts", {
      id: "owner_auth_id",
      email: "owner@example.com",
      display_name: "Owner",
      member_id: "owner_member",
      created_at: now
    });
  });

  await t.run(async (ctx) => {
    await ctx.db.insert("accounts", {
      id: "friend_auth_id",
      email: "friend@example.com",
      display_name: "Friend",
      member_id: "friend_canonical",
      alias_member_ids: ["friend_legacy_member"],
      created_at: now
    });
    await ctx.db.insert("account_friends", {
      account_email: "owner@example.com",
      member_id: "friend_canonical",
      name: "Friend",
      profile_avatar_color: "#123456",
      has_linked_account: true,
      linked_account_id: "friend_auth_id",
      linked_account_email: "friend@example.com",
      linked_member_id: "friend_canonical",
      link_state: "linked",
      status: "accepted",
      updated_at: now
    });
    await ctx.db.insert("groups", {
      id: "direct_group_linked_aliases",
      name: "Owner + Friend",
      members: [
        { id: "owner_member", name: "Owner", is_current_user: true },
        { id: "friend_legacy_member", name: "Friend" }
      ],
      owner_email: "owner@example.com",
      owner_account_id: "owner_auth_id",
      owner_id: ownerDocId,
      is_direct: true,
      created_at: now,
      updated_at: now
    });
  });

  const ownerCtx = t.withIdentity(identityFor("owner@example.com", "owner_auth_id"));

  const result = await ownerCtx.mutation(
    api.expenses.create,
    buildDirectExpenseArgs({
      expenseId: "direct_expense_linked_aliases",
      groupId: "direct_group_linked_aliases",
      ownerMemberId: "owner_member",
      otherMemberId: "friend_legacy_member"
    })
  );

  expect(result).toBeDefined();
  const expenses = await t.run(async (ctx) => await ctx.db.query("expenses").collect());
  expect(expenses.length).toBe(1);
});

test("expenses:create rejects a registered identity backed only by an unlinked alias row", async () => {
  const t = convexTest(schema, modules);
  const now = Date.now();

  const ownerDocId = await t.run(async (ctx) => {
    return await ctx.db.insert("accounts", {
      id: "owner_auth_id",
      email: "owner@example.com",
      display_name: "Owner",
      member_id: "owner_member",
      created_at: now
    });
  });

  await t.run(async (ctx) => {
    await ctx.db.insert("accounts", {
      id: "friend_auth_id",
      email: "friend@example.com",
      display_name: "Friend",
      member_id: "friend_canonical",
      alias_member_ids: ["friend_legacy_member"],
      created_at: now
    });
    // Legacy row missing linked_account_email/linked_account_id/linked_member_id.
    await ctx.db.insert("account_friends", {
      account_email: "owner@example.com",
      member_id: "friend_legacy_member",
      name: "Friend",
      profile_avatar_color: "#654321",
      has_linked_account: true,
      status: "accepted",
      updated_at: now
    });
    await ctx.db.insert("groups", {
      id: "direct_group_legacy_alias_only",
      name: "Owner + Friend",
      members: [
        { id: "owner_member", name: "Owner", is_current_user: true },
        { id: "friend_canonical", name: "Friend" }
      ],
      owner_email: "owner@example.com",
      owner_account_id: "owner_auth_id",
      owner_id: ownerDocId,
      is_direct: true,
      created_at: now,
      updated_at: now
    });
  });

  const ownerCtx = t.withIdentity(identityFor("owner@example.com", "owner_auth_id"));

  await expect(
    ownerCtx.mutation(
      api.expenses.create,
      buildDirectExpenseArgs({
        expenseId: "direct_expense_legacy_alias_only",
        groupId: "direct_group_legacy_alias_only",
        ownerMemberId: "owner_member",
        otherMemberId: "friend_canonical"
      })
    )
  ).rejects.toThrow("not a confirmed friend");
});

test("expenses:create allows direct expense when legacy friend status is an empty string", async () => {
  const t = convexTest(schema, modules);
  const now = Date.now();

  const ownerDocId = await t.run(async (ctx) => {
    return await ctx.db.insert("accounts", {
      id: "owner_auth_id",
      email: "owner@example.com",
      display_name: "Owner",
      member_id: "owner_member",
      created_at: now
    });
  });

  await t.run(async (ctx) => {
    await ctx.db.insert("account_friends", {
      account_email: "owner@example.com",
      member_id: "friend_member",
      name: "Friend",
      profile_avatar_color: "#112233",
      has_linked_account: false,
      status: "",
      updated_at: now
    });
    await ctx.db.insert("groups", {
      id: "direct_group_empty_status",
      name: "Owner + Friend",
      members: [
        { id: "owner_member", name: "Owner", is_current_user: true },
        { id: "friend_member", name: "Friend" }
      ],
      owner_email: "owner@example.com",
      owner_account_id: "owner_auth_id",
      owner_id: ownerDocId,
      is_direct: true,
      created_at: now,
      updated_at: now
    });
  });

  const ownerCtx = t.withIdentity(identityFor("owner@example.com", "owner_auth_id"));

  const result = await ownerCtx.mutation(
    api.expenses.create,
    buildDirectExpenseArgs({
      expenseId: "direct_expense_empty_status",
      groupId: "direct_group_empty_status",
      ownerMemberId: "owner_member",
      otherMemberId: "friend_member"
    })
  );

  expect(result).toBeDefined();
  const expenses = await t.run(async (ctx) => await ctx.db.query("expenses").collect());
  expect(expenses.length).toBe(1);
});

test("expenses:create allows direct expense when linked_account_id stores account document id", async () => {
  const t = convexTest(schema, modules);
  const now = Date.now();

  const ownerDocId = await t.run(async (ctx) => {
    return await ctx.db.insert("accounts", {
      id: "owner_auth_id",
      email: "owner@example.com",
      display_name: "Owner",
      member_id: "owner_member",
      created_at: now
    });
  });

  const friendDocId = await t.run(async (ctx) => {
    return await ctx.db.insert("accounts", {
      id: "friend_auth_id",
      email: "friend@example.com",
      display_name: "Friend",
      member_id: "friend_canonical",
      created_at: now
    });
  });

  await t.run(async (ctx) => {
    // Legacy bug: linked_account_id persisted as accounts._id (document id), not auth id.
    await ctx.db.insert("account_friends", {
      account_email: "owner@example.com",
      member_id: "friend_legacy_member",
      name: "Friend",
      profile_avatar_color: "#445566",
      has_linked_account: true,
      linked_account_id: String(friendDocId),
      linked_member_id: "friend_canonical",
      link_state: "linked",
      status: "friend",
      updated_at: now
    });
    await ctx.db.insert("groups", {
      id: "direct_group_doc_id_link",
      name: "Owner + Friend",
      members: [
        { id: "owner_member", name: "Owner", is_current_user: true },
        { id: "friend_canonical", name: "Friend" }
      ],
      owner_email: "owner@example.com",
      owner_account_id: "owner_auth_id",
      owner_id: ownerDocId,
      is_direct: true,
      created_at: now,
      updated_at: now
    });
  });

  const ownerCtx = t.withIdentity(identityFor("owner@example.com", "owner_auth_id"));

  const result = await ownerCtx.mutation(
    api.expenses.create,
    buildDirectExpenseArgs({
      expenseId: "direct_expense_doc_id_link",
      groupId: "direct_group_doc_id_link",
      ownerMemberId: "owner_member",
      otherMemberId: "friend_canonical"
    })
  );

  expect(result).toBeDefined();
  const expenses = await t.run(async (ctx) => await ctx.db.query("expenses").collect());
  expect(expenses.length).toBe(1);
});

test("expenses:create rejects name-only matching even for an unregistered manual identity", async () => {
  const t = convexTest(schema, modules);
  const now = Date.now();

  const ownerDocId = await t.run(async (ctx) => {
    return await ctx.db.insert("accounts", {
      id: "owner_auth_id",
      email: "owner@example.com",
      display_name: "Owner",
      member_id: "owner_member",
      created_at: now
    });
  });

  await t.run(async (ctx) => {
    // Legacy drift: friend table keeps the old member_id and no link metadata.
    await ctx.db.insert("account_friends", {
      account_email: "owner@example.com",
      member_id: "friend_legacy_member",
      name: "Angan Samadder",
      profile_avatar_color: "#778899",
      has_linked_account: false,
      status: "friend",
      updated_at: now
    });
    await ctx.db.insert("groups", {
      id: "direct_group_name_fallback",
      name: "Owner + Angan",
      members: [
        { id: "owner_member", name: "Owner", is_current_user: true },
        { id: "friend_canonical", name: "Angan Samadder" }
      ],
      owner_email: "owner@example.com",
      owner_account_id: "owner_auth_id",
      owner_id: ownerDocId,
      is_direct: true,
      created_at: now,
      updated_at: now
    });
  });

  const ownerCtx = t.withIdentity(identityFor("owner@example.com", "owner_auth_id"));

  await expect(
    ownerCtx.mutation(
      api.expenses.create,
      buildDirectExpenseArgs({
        expenseId: "direct_expense_name_fallback",
        groupId: "direct_group_name_fallback",
        ownerMemberId: "owner_member",
        otherMemberId: "friend_canonical"
      })
    )
  ).rejects.toThrow("not a confirmed friend");
  const expense = await t.run(async (ctx) =>
    ctx.db
      .query("expenses")
      .withIndex("by_client_id", (q) => q.eq("id", "direct_expense_name_fallback"))
      .unique()
  );
  expect(expense).toBeNull();
});

test("expenses:create rejects a registered counterparty proven only by direct-group membership", async () => {
  const t = convexTest(schema, modules);
  const now = Date.now();

  const ownerDocId = await t.run(async (ctx) => {
    return await ctx.db.insert("accounts", {
      id: "owner_auth_id",
      email: "owner@example.com",
      display_name: "Owner",
      member_id: "owner_member",
      created_at: now
    });
  });

  await t.run(async (ctx) => {
    await ctx.db.insert("accounts", {
      id: "friend_auth_id",
      email: "friend@example.com",
      display_name: "Friend",
      member_id: "friend_member",
      created_at: now
    });
    await ctx.db.insert("groups", {
      id: "direct_group_no_friend_row",
      name: "Owner + Friend",
      members: [
        { id: "owner_member", name: "Owner", is_current_user: true },
        { id: "friend_member", name: "Friend" }
      ],
      owner_email: "owner@example.com",
      owner_account_id: "owner_auth_id",
      owner_id: ownerDocId,
      is_direct: true,
      created_at: now,
      updated_at: now
    });
  });

  const ownerCtx = t.withIdentity(identityFor("owner@example.com", "owner_auth_id"));

  await expect(
    ownerCtx.mutation(
      api.expenses.create,
      buildDirectExpenseArgs({
        expenseId: "direct_expense_no_friend_row",
        groupId: "direct_group_no_friend_row",
        ownerMemberId: "owner_member",
        otherMemberId: "friend_member"
      })
    )
  ).rejects.toThrow("not a confirmed friend");
});

test("expenses:create rejects pending linked metadata for a registered counterparty", async () => {
  const t = convexTest(schema, modules);
  const now = Date.now();

  const ownerDocId = await t.run(async (ctx) =>
    ctx.db.insert("accounts", {
      id: "owner_auth_id",
      email: "owner@example.com",
      display_name: "Owner",
      member_id: "owner_member",
      created_at: now
    })
  );

  await t.run(async (ctx) => {
    await ctx.db.insert("accounts", {
      id: "friend_auth_id",
      email: "friend@example.com",
      display_name: "Friend",
      member_id: "friend_member",
      created_at: now
    });
    await ctx.db.insert("account_friends", {
      account_email: "owner@example.com",
      member_id: "friend_member",
      name: "Friend",
      profile_avatar_color: "#123456",
      has_linked_account: true,
      linked_account_id: "friend_auth_id",
      linked_account_email: "friend@example.com",
      status: "request_sent",
      updated_at: now
    });
    await ctx.db.insert("groups", {
      id: "direct_group_pending_friend",
      name: "Owner + Pending Friend",
      members: [
        { id: "owner_member", name: "Owner", is_current_user: true },
        { id: "friend_member", name: "Friend" }
      ],
      owner_email: "owner@example.com",
      owner_account_id: "owner_auth_id",
      owner_id: ownerDocId,
      is_direct: true,
      created_at: now,
      updated_at: now
    });
  });

  const ownerCtx = t.withIdentity(identityFor("owner@example.com", "owner_auth_id"));
  await expect(
    ownerCtx.mutation(
      api.expenses.create,
      buildDirectExpenseArgs({
        expenseId: "direct_expense_pending_friend",
        groupId: "direct_group_pending_friend",
        ownerMemberId: "owner_member",
        otherMemberId: "friend_member"
      })
    )
  ).rejects.toThrow("not a confirmed friend");
});

test("expenses:create allows a registered counterparty with a server-proven linked friend row", async () => {
  const t = convexTest(schema, modules);
  const now = Date.now();

  const ownerDocId = await t.run(async (ctx) =>
    ctx.db.insert("accounts", {
      id: "owner_auth_id",
      email: "owner@example.com",
      display_name: "Owner",
      member_id: "owner_member",
      created_at: now
    })
  );

  await t.run(async (ctx) => {
    await ctx.db.insert("accounts", {
      id: "friend_auth_id",
      email: "friend@example.com",
      display_name: "Friend",
      member_id: "friend_member",
      created_at: now
    });
    await ctx.db.insert("account_friends", {
      account_email: "owner@example.com",
      member_id: "friend_member",
      name: "Friend",
      profile_avatar_color: "#123456",
      has_linked_account: true,
      linked_account_id: "friend_auth_id",
      linked_account_email: "friend@example.com",
      linked_member_id: "friend_member",
      link_state: "linked",
      status: "friend",
      updated_at: now
    });
    await ctx.db.insert("groups", {
      id: "direct_group_proven_friend",
      name: "Owner + Friend",
      members: [
        { id: "owner_member", name: "Owner", is_current_user: true },
        { id: "friend_member", name: "Friend" }
      ],
      owner_email: "owner@example.com",
      owner_account_id: "owner_auth_id",
      owner_id: ownerDocId,
      is_direct: true,
      created_at: now,
      updated_at: now
    });
  });

  const ownerCtx = t.withIdentity(identityFor("owner@example.com", "owner_auth_id"));
  await expect(
    ownerCtx.mutation(
      api.expenses.create,
      buildDirectExpenseArgs({
        expenseId: "direct_expense_proven_friend",
        groupId: "direct_group_proven_friend",
        ownerMemberId: "owner_member",
        otherMemberId: "friend_member"
      })
    )
  ).resolves.toBeDefined();
});

test("expenses:create rejects a stranger outside the direct ledger membership", async () => {
  const t = convexTest(schema, modules);
  const now = Date.now();

  const ownerDocId = await t.run(async (ctx) => {
    return await ctx.db.insert("accounts", {
      id: "owner_auth_id",
      email: "owner@example.com",
      display_name: "Owner",
      member_id: "owner_member",
      created_at: now
    });
  });

  await t.run(async (ctx) => {
    await ctx.db.insert("groups", {
      id: "direct_group_unrelated",
      name: "Owner + Stranger",
      members: [
        { id: "owner_member", name: "Owner", is_current_user: true },
        { id: "friend_member", name: "Friend" }
      ],
      owner_email: "owner@example.com",
      owner_account_id: "owner_auth_id",
      owner_id: ownerDocId,
      is_direct: true,
      created_at: now,
      updated_at: now
    });
  });

  const ownerCtx = t.withIdentity(identityFor("owner@example.com", "owner_auth_id"));

  await expect(
    ownerCtx.mutation(
      api.expenses.create,
      buildDirectExpenseArgs({
        expenseId: "direct_expense_unrelated",
        groupId: "direct_group_unrelated",
        ownerMemberId: "owner_member",
        otherMemberId: "stranger_member_not_in_group"
      })
    )
  ).rejects.toThrow("Expense participant is not a member of this group");
});
