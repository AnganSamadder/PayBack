import { convexTest } from "convex-test";
import { makeFunctionReference } from "convex/server";
import { describe, expect, test, vi } from "vitest";
import { api } from "../_generated/api";
import schema from "../schema";
import { modules } from "../test.setup";

const create = makeFunctionReference<"mutation">("purchases:createReceipt");
const get = makeFunctionReference<"query">("purchases:get");
const list = makeFunctionReference<"query">("purchases:list");
const input = {
  expected_account_id: "receipt-owner",
  request_id: "receipt-request",
  merchant: "Dinner",
  date: "2026-11-17",
  amount_minor: 2401,
  receipt_text: "Soup 12.01\nBread 10.00\nTax 1\nTip 2\nDiscount 1",
  items: [
    { id: "soup", name: "Soup", amount_minor: 1201 },
    { id: "bread", name: "Bread", amount_minor: 1000 }
  ],
  tax_minor: 100,
  tip_minor: 200,
  discount_minor: 100
};
async function fixture() {
  const t = convexTest(schema, modules);
  await t.run(async (ctx) => {
    for (const id of ["receipt-owner", "stranger"])
      await ctx.db.insert("accounts", {
        id,
        email: `${id}@example.com`,
        display_name: id,
        member_id: id,
        created_at: 1
      });
  });
  return {
    t,
    owner: t.withIdentity({ subject: "receipt-owner", email: "receipt-owner@example.com" }),
    stranger: t.withIdentity({ subject: "stranger", email: "stranger@example.com" })
  };
}
describe("private receipt intake", () => {
  test("preserves exact item cents and private text using a secret-free receipt connection", async () => {
    const { t, owner, stranger } = await fixture();
    const saved = await owner.mutation(create, input);
    expect(saved).toMatchObject({
      source_kind: "receipt",
      amount_minor: 2401,
      items: input.items,
      receipt_text: input.receipt_text,
      tax_minor: 100,
      tip_minor: 200,
      discount_minor: 100
    });
    expect(await owner.query(get, { purchase_id: saved.id })).toEqual(saved);
    expect((await owner.query(list, {})).connections).toEqual([]);
    expect((await stranger.query(list, {})).purchases).toEqual([]);
    await expect(stranger.query(get, { purchase_id: saved.id })).rejects.toThrow("not found");
    expect(await t.run((ctx) => ctx.db.query("purchase_connection_secrets").collect())).toEqual([]);
  });
  test("retries and concurrent saves reuse a single source; a changed payload cannot reuse its key", async () => {
    const { t, owner } = await fixture();
    const [first, retry] = await Promise.all([
      owner.mutation(create, input),
      owner.mutation(create, input)
    ]);
    expect(first.id).toBe(retry.id);
    await expect(owner.mutation(create, { ...input, merchant: "Other" })).rejects.toThrow(
      "request"
    );
    expect(await t.run((ctx) => ctx.db.query("imported_purchases").collect())).toHaveLength(1);
    expect(await t.run((ctx) => ctx.db.query("purchase_connections").collect())).toHaveLength(1);
  });
  test.each([
    { amount_minor: 2400 },
    { amount_minor: 2401.5 },
    { date: "2026-02-30" },
    { date: "2026-2-03" },
    { tax_minor: -1 },
    { tip_minor: 0.5 },
    { discount_minor: 1e12 },
    { request_id: " " },
    { merchant: " " },
    { receipt_text: "x".repeat(20001) },
    { items: [] },
    { items: [{ id: "a", name: "A", amount_minor: 0 }] },
    {
      items: [
        { id: "a", name: "A", amount_minor: 1201 },
        { id: "a", name: "B", amount_minor: 1000 }
      ]
    }
  ])(
    "rejects invalid input without leaving a private connection or source (case %#)",
    async (patch) => {
      const { t, owner } = await fixture();
      await expect(owner.mutation(create, { ...input, ...patch })).rejects.toThrow(
        /Invalid receipt|must equal/
      );
      expect(await t.run((ctx) => ctx.db.query("purchase_connections").collect())).toEqual([]);
      expect(await t.run((ctx) => ctx.db.query("imported_purchases").collect())).toEqual([]);
    }
  );
  test("authentication and the expected account are checked before receipt writes", async () => {
    const { t, owner } = await fixture();
    await expect(t.mutation(create, input)).rejects.toThrow("Unauthenticated");
    await expect(
      owner.mutation(create, { ...input, expected_account_id: "stranger" })
    ).rejects.toThrow("account changed");
    expect(await t.run((ctx) => ctx.db.query("imported_purchases").collect())).toEqual([]);
  });
});

test("receipt request keys are owner scoped", async () => {
  const { t, owner, stranger } = await fixture();
  const first = await owner.mutation(create, input);
  const second = await stranger.mutation(create, { ...input, expected_account_id: "stranger" });
  expect(first.id).not.toBe(second.id);
  expect((await stranger.query(list, {})).purchases.map((row: { id: string }) => row.id)).toEqual([
    second.id
  ]);
  expect(await t.run((ctx) => ctx.db.query("purchase_connection_secrets").collect())).toEqual([]);
});

test("a new receipt gets a fresh connection while the old one drains, with a hard two-container bound", async () => {
  const { t, owner } = await fixture();
  const first = await owner.mutation(create, input);
  await t.run((ctx) => ctx.db.patch(first.connection_id, { status: "disconnected" }));
  const second = await owner.mutation(create, { ...input, request_id: "second" });
  expect(second.connection_id).not.toBe(first.connection_id);
  await t.run((ctx) => ctx.db.patch(second.connection_id, { status: "disconnected" }));
  await expect(owner.mutation(create, { ...input, request_id: "third" })).rejects.toThrow(
    "cleanup is in progress"
  );
  expect(await t.run((ctx) => ctx.db.query("purchase_connections").collect())).toHaveLength(2);
  expect(await t.run((ctx) => ctx.db.query("imported_purchases").collect())).toHaveLength(2);
});

test("clear-all removes old receipt data while preserving a receipt created after its cutoff", async () => {
  vi.useFakeTimers();
  try {
    const { t, owner } = await fixture();
    const original = await owner.mutation(create, input);
    vi.setSystemTime(Date.now() + 10);
    let progress = await owner.mutation(api.expenses.clearAllForUserV2, {
      financial_contract_version: 2
    });
    expect(progress.inProgress).toBe(true);
    vi.setSystemTime(Date.now() + 10);
    const fresh = await owner.mutation(create, { ...input, request_id: "after-clear" });
    expect(fresh.connection_id).not.toBe(original.connection_id);
    for (let page = 0; progress.inProgress && page < 20; page++)
      progress = await owner.mutation(api.expenses.clearAllForUserV2, {
        financial_contract_version: 2,
        cutoff: progress.cutoff
      });
    expect(progress.inProgress).toBe(false);
    expect(await t.run((ctx) => ctx.db.get(original.id))).toBeNull();
    expect((await owner.query(list, {})).purchases.map((row: { id: string }) => row.id)).toEqual([
      fresh.id
    ]);
    expect(await t.run((ctx) => ctx.db.query("purchase_connections").collect())).toHaveLength(1);
  } finally {
    vi.clearAllTimers();
    vi.useRealTimers();
  }
});

test("only an explicit local dinner confirmation shares the reviewed amounts, once", async () => {
  const { t, owner: auth, stranger } = await fixture();
  const groupId = "marigold-group";
  const members = ["receipt-owner", "participant-1", "participant-2"];
  const names = ["Taylor", "Alex", "Maya"];
  await t.run(async (ctx) => {
    const owner = await ctx.db
      .query("accounts")
      .withIndex("by_auth_id", (q) => q.eq("id", "receipt-owner"))
      .unique();
    await ctx.db.insert("groups", {
      id: groupId,
      name: "Trip",
      members: members.map((id, i) => ({ id, name: names[i]! })),
      owner_id: owner!._id,
      owner_email: "receipt-owner@example.com",
      owner_account_id: "receipt-owner",
      created_at: 1,
      updated_at: 1
    });
  });
  const receipt = await auth.mutation(api.purchases.createReceipt, {
    expected_account_id: "receipt-owner",
    request_id: "marigold-demo",
    merchant: "Marigold Kitchen",
    date: "2026-12-12",
    amount_minor: 5989,
    tax_minor: 439,
    tip_minor: 900,
    discount_minor: 300,
    receipt_text: "RAW RECEIPT IS PRIVATE",
    items: [
      { id: "tacos", name: "Tacos", amount_minor: 1875 },
      { id: "ramen", name: "Ramen", amount_minor: 1650 },
      { id: "dumplings", name: "Dumplings", amount_minor: 925 },
      { id: "tea", name: "Tea", amount_minor: 500 }
    ]
  });
  const source = { purchase_id: receipt.id, purchase_revision: receipt.revision };

  expect((await stranger.query(list, {})).purchases).toEqual([]);
  expect(await t.run((ctx) => ctx.db.query("expenses").collect())).toHaveLength(0);
  expect((await t.run((ctx) => ctx.db.get(receipt.id)))?.review_status).toBe("new");

  const confirmation = {
    ...source,
    expected_account_id: "receipt-owner",
    financial_contract_version: 2,
    currency_code: "USD",
    id: "confirmed-dinner",
    group_id: groupId,
    context_kind: "group" as const,
    description: "Saturday dinner",
    date: Date.UTC(2026, 11, 12),
    total_amount: 59.89,
    is_settled: false,
    paid_by_member_id: members[0],
    involved_member_ids: members,
    participant_member_ids: members,
    participants: members.map((member_id, i) => ({
      member_id,
      name: names[i]!
    })),
    splits: members.map((member_id, i) => ({
      id: "dinner-" + i,
      member_id,
      amount: [3.74, 26.41, 29.74][i]!,
      is_settled: false
    }))
  };
  const saved = await auth.mutation(api.expenses.createV2, confirmation);
  expect((await auth.mutation(api.expenses.createV2, confirmation)).expense._id).toBe(
    saved.expense._id
  );
  expect((await t.run((ctx) => ctx.db.get(receipt.id)))?.expense_ref).toBe(saved.expense._id);
  expect(await t.run((ctx) => ctx.db.query("expenses").collect())).toHaveLength(1);
  expect(JSON.stringify(saved.expense)).not.toMatch(
    /Marigold Kitchen|RAW RECEIPT|Dumplings|Tacos|receipt_text/
  );
});
