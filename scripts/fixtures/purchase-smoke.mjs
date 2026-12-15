import assert from "node:assert/strict";

// Call only after checking the exact deployment, its auth mode and its function spec.
export async function exercisePurchaseSmoke(cli) {
  const owner = {
    subject: "payback-smoke-owner",
    email: "owner@payback-smoke.invalid",
    name: "Fixture Owner"
  };
  const stranger = {
    subject: "payback-smoke-stranger",
    email: "stranger@payback-smoke.invalid",
    name: "Fixture Stranger"
  };
  const expenseId = "ed3a1353-c44a-422a-8882-a98ffcb8c63e";
  const group = "33119e62-48b4-4311-ba4c-50456ed63ceb";
  const friend = "b6bd110f-b32f-4047-89e0-53f596cfeb40";
  const merchant = "Synthetic acceptance cafe";
  const run = (actor, fn, args = {}) =>
    cli("run", [...(actor ? ["--identity", JSON.stringify(actor)] : []), fn, JSON.stringify(args)]);
  // The server returns booleans. Stop before the first write if any other actors or bank data exist.
  const clean = cli("run", [
    "--inline-query",
    `
  if (process.env.PAYBACK_AUTH_ENV !== "convex-smoke") return false;
  const accounts = await ctx.db.query("accounts").take(3);
  const sources = await ctx.db.query("purchase_connections").take(2);
  const expenses = await ctx.db.query("expenses").take(2);
  return accounts.length <= 2 && accounts.every(a => ${JSON.stringify([owner, stranger])}.some(i => a.id === i.subject && a.email === i.email))
    && sources.length <= 1 && sources.every(c => c.source_kind === "receipt")
    && expenses.length <= 1 && expenses.every(e => e.id === ${JSON.stringify(expenseId)})
    && !(await ctx.db.query("purchase_connection_secrets").first());
`
  ]);
  assert.equal(clean, true, "Deployment contains data outside the smoke fixture");
  assert.equal(run(null, "users:isAuthenticated"), false);
  console.log("Verified isolated function endpoint, fixture-only data and anonymous auth state.");

  for (const actor of [owner, stranger]) {
    const args = { clientCapability: "resumable_orphan_cleanup_v1" };
    let account = run(actor, "users:store", args);
    for (let retry = 0; account === `preparing:${actor.subject}` && retry < 3; retry++) {
      await new Promise((resolve) => setTimeout(resolve, 1000));
      account = run(actor, "users:store", args);
    }
    assert(
      account && !account.startsWith("preparing:"),
      "Synthetic account preparation is incomplete"
    );
  }
  const financial = { financial_contract_version: 2, expected_account_id: owner.subject };
  const viewer = run(owner, "users:viewer", { financial_contract_version: 2 });
  const payer = viewer.member_id;
  assert.equal(typeof payer, "string");
  run(owner, "friends:upsert", {
    ...financial,
    member_id: friend,
    name: "Fixture Alex",
    has_linked_account: false,
    status: "manual"
  });
  const receipt = {
    expected_account_id: owner.subject,
    request_id: "purchase-acceptance-receipt-v1",
    merchant,
    date: "2026-11-19",
    amount_minor: 2200,
    receipt_text: "Synthetic receipt: soup and bread.",
    items: [
      { id: "soup", name: "Soup", amount_minor: 1200 },
      { id: "bread", name: "Bread", amount_minor: 800 }
    ],
    tax_minor: 200,
    tip_minor: 0,
    discount_minor: 0
  };
  const source = run(owner, "purchases:createReceipt", receipt);
  assert.equal(source.amount_minor, 2200);
  assert.equal(run(owner, "purchases:createReceipt", receipt).id, source.id);
  const inbox = run(owner, "purchases:list");
  assert.deepEqual(
    inbox.purchases.map((p) => p.id),
    [source.id]
  );
  assert.deepEqual(run(stranger, "purchases:list").purchases, []);
  if (source.review_status === "new") {
    assert.equal(
      cli("run", [
        "--inline-query",
        '!(await ctx.db.query("expenses").first()) && !(await ctx.db.query("groups").first())'
      ]),
      true
    );
  } else {
    assert.equal(source.expense_id, expenseId, "Unexpected prior confirmation");
  }
  console.log("Receipt retry returned one private source. The stranger's inbox was empty.");

  const people = [
    { member_id: payer, name: owner.name },
    { member_id: friend, name: "Fixture Alex" }
  ];
  const ids = people.map((p) => p.member_id);
  const save = {
    ...financial,
    purchase_id: source.id,
    purchase_revision: source.revision,
    id: expenseId,
    group_id: group,
    context_kind: "direct",
    description: merchant,
    date: Date.UTC(2026, 10, 19),
    currency_code: "USD",
    total_amount: 22,
    paid_by_member_id: payer,
    involved_member_ids: ids,
    participant_member_ids: ids,
    participants: people,
    is_settled: false,
    splits: ids.map((id, i) => ({
      id: ["34de85ea-1541-4812-b341-4313e1b22cb6", "41ffc540-83c8-4f63-b99c-dfff8540493d"][i],
      member_id: id,
      amount: [13.2, 8.8][i],
      is_settled: false
    }))
  };
  const saved = run(owner, "expenses:createV2", save).expense;
  assert.equal(saved.id, expenseId);
  assert.equal(run(owner, "expenses:createV2", save).expense._id, saved._id);
  const visible = run(owner, "expenses:listByGroup", { ...financial, group_id: group });
  assert.equal(visible.length, 1);
  assert.equal(visible[0].id, expenseId);
  assert.equal(visible[0].total_amount, 22);
  assert.deepEqual(
    visible[0].splits.map((s) => [s.member_id, s.amount]),
    ids.map((id, i) => [id, [13.2, 8.8][i]])
  );
  const consumed = run(owner, "purchases:get", { purchase_id: source.id });
  assert.equal(consumed.review_status, "converted");
  assert.equal(consumed.expense_id, expenseId);
  console.log(
    "Confirmed one $22 expense, read back $13.20 / $8.80, retried the save and verified the consumed source."
  );
  return { run, owner, stranger, ownerId: viewer._id, inbox };
}
