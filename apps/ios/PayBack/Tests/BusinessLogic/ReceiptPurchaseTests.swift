import XCTest
@testable import PayBack

final class ReceiptPurchaseTests: XCTestCase {
    func testOptionalAdjustmentsStartEmptyAndAcceptTheFirstDigitAsDollars() throws {
        var fields = ReceiptAdjustmentFields()
        XCTAssertEqual([fields.tax, fields.tip, fields.discount], ["", "", ""])
        let empty = try fields.amounts()
        XCTAssertEqual([empty.tax, empty.tip, empty.discount], [0, 0, 0])

        fields.tax.insert("2", at: fields.tax.startIndex)
        fields.tip.insert("4", at: fields.tip.startIndex)
        fields.discount.insert("1", at: fields.discount.startIndex)
        let entered = try fields.amounts()
        XCTAssertEqual([entered.tax, entered.tip, entered.discount], [200, 400, 100])
        fields.tax = ""
        XCTAssertEqual(try fields.amounts().tax, 0)
        fields.tip = "0.126"
        XCTAssertThrowsError(try fields.amounts())
    }

    func testDecimalEntryPreservesCentsAndRejectsRounding() throws {
        XCTAssertEqual(try ReceiptMoney.parseMinor(" 12.30 "), 1230)
        XCTAssertEqual(try ReceiptMoney.parseMinor("0.01"), 1)
        XCTAssertEqual(ReceiptMoney.formatMinor(1230), "12.30")
        for value in ["1.001", "NaN", "1e2", "-1", "1,000", ".", ""] {
            XCTAssertThrowsError(try ReceiptMoney.parseMinor(value), value)
        }
    }

    func testItemSharesMatchTheExpenseReviewAndExcludePrivateText() throws {
        let me = GroupMember(name: "You")
        let alex = GroupMember(name: "Alex")
        let group = SpendingGroup(name: "Dinner", members: [me, alex])
        let purchase = try ReceiptPurchaseInput(merchant: "Cafe", date: "2026-12-12", amountMinor: 2500,
            receiptText: "Private order number", items: [
                .init(id: "a", name: "Tacos", amountMinor: 1200),
                .init(id: "b", name: "Churros", amountMinor: 800)
            ], taxMinor: 200, tipMinor: 400, discountMinor: 100)
        let amounts = try ReceiptItemSplit.allocate(items: purchase.items,
            assignments: ["a": [me.id], "b": [alex.id]], taxMinor: 200, tipMinor: 400,
            discountMinor: 100, participantIDs: [me.id, alex.id])
        let draft = try PurchaseBill(receipt: purchase).draft(.items(["a": [me.id], "b": [alex.id]]),
                                                       group: group, payerID: me.id)
        XCTAssertEqual(draft.amounts, amounts.mapValues { Double($0) / 100 })
        XCTAssertEqual(draft.description, "Cafe")
        XCTAssertEqual(draft.payerID, me.id)
        XCTAssertEqual(draft.amount, 25)
        XCTAssertEqual(try ExpenseMoneyLogic.allocate(total: draft.amount, weights: draft.amounts),
                       [me.id: 15, alex.id: 10])
    }

    func testImportedItemSharesExcludeOriginalReceiptText() throws {
        let me = GroupMember(name: "You")
        let alex = GroupMember(name: "Alex")
        let group = SpendingGroup(name: "Dinner", members: [me, alex])
        let purchase = try JSONDecoder().decode(ImportedPurchase.self, from: Data("""
        {"id":"meal","connection_id":"receipts","merchant":"Cafe","description":"Cafe","amount_minor":2500,
         "currency_code":"USD","date":"2026-12-12","pending":false,"removed":false,"review_status":"new",
         "revision":1,"updated_at":1,"source_kind":"receipt","receipt_text":"Private order number",
         "items":[{"id":"a","name":"Tacos","amount_minor":1200},{"id":"b","name":"Churros","amount_minor":800}],
         "tax_minor":200,"tip_minor":400,"discount_minor":100}
        """.utf8))
        let amounts = try ReceiptItemSplit.allocate(items: XCTUnwrap(purchase.items),
            assignments: ["a": [me.id], "b": [alex.id]], taxMinor: 200, tipMinor: 400,
            discountMinor: 100, participantIDs: [me.id, alex.id])
        let draft = try PurchaseBill([purchase]).draft(.items(["a": [me.id], "b": [alex.id]]),
                                                       group: group, payerID: me.id)
        XCTAssertEqual(draft.amounts, amounts.mapValues { Double($0) / 100 })
        XCTAssertEqual(draft.description, "Cafe")
        XCTAssertEqual(draft.payerID, me.id)
        XCTAssertEqual(draft.amount, 25)
        XCTAssertEqual(try ExpenseMoneyLogic.allocate(total: draft.amount, weights: draft.amounts),
                       [me.id: 15, alex.id: 10])
    }

    func testReceiptMetadataDecodesWholeCentsAndOldRecordsRemainReadable() throws {
        let prefix = """
        {"id":"p1","connection_id":"c1","merchant":"Cafe","description":"Cafe","amount_minor":400,"currency_code":"USD","date":"2026-11-17","pending":false,"removed":false,"review_status":"new","revision":1,"updated_at":1
        """
        let legacy = try JSONDecoder().decode(ImportedPurchase.self, from: Data((prefix + "}").utf8))
        XCTAssertNil(legacy.source_kind)
        let receipt = try JSONDecoder().decode(ImportedPurchase.self, from: Data((prefix + """
        ,"source_kind":"receipt","items":[{"id":"coffee","name":"Coffee","amount_minor":350}],"tax_minor":50,"tip_minor":0,"discount_minor":0}
        """).utf8))
        XCTAssertEqual(receipt.items?.first?.amountMinor, 350)
    }

    func testReceiptRequiresExactTotalAndRealDate() throws {
        let item = ReceiptPurchaseItem(id: "coffee", name: "Coffee", amountMinor: 350)
        let input = try ReceiptPurchaseInput(merchant: " Cafe ", date: "2026-11-17", amountMinor: 400,
            receiptText: "Coffee 3.50", items: [item], taxMinor: 25, tipMinor: 50, discountMinor: 25)
        XCTAssertEqual(input.merchant, "Cafe")
        XCTAssertEqual(input.receiptText, "Coffee 3.50")
        XCTAssertThrowsError(try ReceiptPurchaseInput(merchant: "Cafe", date: "2026-02-30", amountMinor: 350, items: [item]))
        XCTAssertThrowsError(try ReceiptPurchaseInput(merchant: "Cafe", date: "2026-11-17", amountMinor: 351, items: [item]))
        XCTAssertThrowsError(try ReceiptPurchaseInput(merchant: "Cafe", date: "2026-11-17", amountMinor: 700, items: [item, item]))
        XCTAssertThrowsError(try ReceiptPurchaseInput(merchant: "Cafe", date: "2026-11-17", amountMinor: 350,
            items: [ReceiptPurchaseItem(name: "", amountMinor: 350)]))
    }

    func testReceiptRejectsOverflowAndOversizedInput() {
        XCTAssertThrowsError(try ReceiptPurchaseInput(merchant: "Cafe", date: "2026-11-17", amountMinor: 1,
            items: [ReceiptPurchaseItem(name: "Item", amountMinor: .max)], taxMinor: .max))
        XCTAssertThrowsError(try ReceiptPurchaseInput(merchant: "Cafe", date: "2026-11-17", amountMinor: 1,
            receiptText: String(repeating: "x", count: 20_001), items: [ReceiptPurchaseItem(name: "Item", amountMinor: 1)]))
    }

    func testItemAssignmentDistributesAdjustmentsExactlyAndDeterministically() throws {
        let a = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let b = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        let items = [ReceiptPurchaseItem(id: "shared", name: "Shared", amountMinor: 101),
                     ReceiptPurchaseItem(id: "b", name: "B", amountMinor: 99)]
        let assignments: [String: Set<UUID>] = ["shared": [a, b], "b": [b]]
        let shares = try ReceiptItemSplit.allocate(items: items, assignments: assignments,
            taxMinor: 11, tipMinor: 20, discountMinor: 10, participantIDs: [b, a])
        XCTAssertEqual(shares, [a: 56, b: 165])
        XCTAssertEqual(shares.values.reduce(0, +), 221)
        let reversed = try ReceiptItemSplit.allocate(items: items.reversed(), assignments: assignments,
            taxMinor: 11, tipMinor: 20, discountMinor: 10, participantIDs: [a, b])
        XCTAssertEqual(shares, reversed)
        XCTAssertThrowsError(try ReceiptItemSplit.allocate(items: items, assignments: ["shared": [a]],
            taxMinor: 0, tipMinor: 0, discountMinor: 0, participantIDs: [a, b]))
    }

    func testLargeItemAllocationUsesExactIntegerProducts() throws {
        let a = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let b = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        let shares = try ReceiptItemSplit.allocate(items: [ReceiptPurchaseItem(id: "large", name: "Large", amountMinor: 99_999_999_999)],
            assignments: ["large": [a, b]], taxMinor: 1, tipMinor: 0, discountMinor: 0, participantIDs: [a, b])
        XCTAssertEqual(shares, [a: 50_000_000_001, b: 49_999_999_999])
        XCTAssertEqual(shares.values.reduce(0, +), 100_000_000_000)
    }
}
