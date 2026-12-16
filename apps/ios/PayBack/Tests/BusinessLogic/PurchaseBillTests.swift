import XCTest
@testable import PayBack

final class PurchaseBillTests: XCTestCase {
    private let you = GroupMember(id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, name: "You")
    private let alex = GroupMember(id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!, name: "Alex")
    private let maya = GroupMember(id: UUID(uuidString: "00000000-0000-0000-0000-000000000003")!, name: "Maya")
    private var group: SpendingGroup { SpendingGroup(name: "Roommates", members: [you, alex, maya]) }

    func testDinnerAdjustmentsAndSharedItemReconcileInWholeCents() async throws {
        let bill = try PurchaseBill(receipt: ReceiptPurchaseInput(merchant: "Cafe", date: "2026-12-12",
            amountMinor: 5989, items: [
                .init(id: "1", name: "Tacos", amountMinor: 1875),
                .init(id: "2", name: "Ramen", amountMinor: 1650),
                .init(id: "3", name: "Dumplings", amountMinor: 925),
                .init(id: "4", name: "Tea", amountMinor: 500)
            ], taxMinor: 439, tipMinor: 900, discountMinor: 300))
        let plan = PurchaseInterpretation.items(["1":[alex.id], "2":[maya.id], "3":[you.id, alex.id, maya.id], "4":[you.id]])
        let draft = try bill.draft(plan, group: group, payerID: you.id)
        XCTAssertEqual(draft.interpretation, plan)
        XCTAssertEqual(draft.amounts.values.compactMap { ExpenseMoneyLogic.cents($0) }.reduce(0, +), 5989)
        XCTAssertEqual(draft.itemSubtotals, [you.id:809, alex.id:2183, maya.id:1958])
        XCTAssertEqual(draft.amounts, [you.id: 9.79, alex.id: 26.41, maya.id: 23.69])
        let people = group.members.map {
            PurchaseSplitRequest.Person(id: $0.id, name: $0.name, isMe: $0.id == you.id)
        }
        let request = PurchaseSplitRequest(instruction: "Actually, Maya had the tea", totalMinor: bill.totalMinor,
                                           people: people, items: bill.items, previous: draft.interpretation)
        let (correction, method) = try await PurchaseAssistant.interpret(request) { _ in
            XCTFail("A simple edit should work without a model.")
            return nil
        }
        let revised = try bill.draft(correction, group: group, payerID: you.id)
        XCTAssertEqual(method, .typed)
        XCTAssertEqual(revised.amounts, [you.id: 3.74, alex.id: 26.41, maya.id: 29.74])
        XCTAssertEqual(revised.bill.id, draft.bill.id)
    }

    func testRoundingToZeroDoesNotCreateAPhantomParticipant() throws {
        let direct = SpendingGroup(name: "Alex", members: [you, alex], isDirect: true)
        for discount: Int64 in [0, 1099] {
            let bill = try PurchaseBill(receipt: ReceiptPurchaseInput(merchant: "Cafe", date: "2026-12-12",
                amountMinor: 1, items: [.init(id: "a", name: "Sample", amountMinor: 1 + discount)],
                discountMinor: discount))
            let split = PurchaseInterpretation.items(["a": [you.id, alex.id]])
            XCTAssertThrowsError(try bill.draft(split, group: direct, payerID: you.id))
            let draft = try bill.draft(split, group: group, payerID: maya.id)
            XCTAssertEqual(draft.amounts, [you.id: 0.01, maya.id: 0])
            XCTAssertNil(draft.amounts[alex.id])
        }
    }

    func testFriendCanPayForWholeReceiptAndOweNothing() throws {
        let bill = try PurchaseBill(receipt: ReceiptPurchaseInput(merchant: "Deli", date: "2026-12-12",
            amountMinor: 1400, items: [.init(id: "a", name: "Lunch", amountMinor: 1400)]))
        let plan = PurchaseInterpretation.items(["a": [you.id]])
        let draft = try bill.draft(plan, group: group, payerID: alex.id)
        XCTAssertEqual(draft.payerID, alex.id)
        XCTAssertEqual(draft.amounts, [you.id: 14, alex.id: 0])
        XCTAssertEqual(Calendar.current.component(.day, from: draft.date), 12)
        XCTAssertThrowsError(try bill.draft(plan, group: group, payerID: UUID()))
        XCTAssertThrowsError(try bill.draft(.items(["a": [UUID()]]), group: group, payerID: you.id))
    }
}
