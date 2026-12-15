import XCTest
@testable import PayBack

final class PurchaseExpenseDraftTests: XCTestCase {
    func testStaleOrDuplicatePurchaseGivesAnActionWithoutExposingServerDetails() {
        for detail in ["Purchase changed; review the latest purchase before saving",
                       "Review possible duplicates before splitting this purchase.",
                       "Purchase already converted to an expense",
                       "Reconnect this purchase account before splitting purchases"] {
            let error = NSError(domain: "Server", code: 1, userInfo: [NSLocalizedDescriptionKey: detail + " [raw-private]"])
            let message = AddExpenseFlowLogic.saveFailureMessage(for: error)
            XCTAssertTrue(message.contains("Purchases"), message)
            XCTAssertFalse(message.contains("raw-private"))
        }
    }

    func testDraftRejectsUnknownIdentityAndMismatchedTotal() throws {
        let me = GroupMember(name: "Me")
        let friend = GroupMember(name: "Alex")
        let group = SpendingGroup(name: "Dinner", members: [me, friend])
        let purchase = try JSONDecoder().decode(ImportedPurchase.self, from: Data("""
        {"id":"p1","connection_id":"c1","merchant":"Dinner","description":"Dinner","amount_minor":3000,"currency_code":"USD","date":"2026-11-17","pending":false,"removed":false,"review_status":"new","revision":1,"updated_at":1}
        """.utf8))
        let bill = try PurchaseBill([purchase])
        XCTAssertThrowsError(try bill.draft(.amounts(fixed: [me.id: 1000], remainder: []), group: group, payerID: me.id))
        XCTAssertThrowsError(try bill.draft(.amounts(fixed: [UUID(): 3000], remainder: []), group: group, payerID: me.id))
        let draft = try bill.draft(.amounts(fixed: [me.id: 1000, friend.id: 2000], remainder: []),
                                   group: group, payerID: me.id)
        XCTAssertEqual(draft.amounts[friend.id], 20)
        XCTAssertEqual(draft.sources.map(\.id), ["p1"])
    }

    func testDraftRejectsDuplicateParticipantsAndNonWholeCents() throws {
        let me = GroupMember(name: "Me")
        let group = SpendingGroup(name: "Dinner", members: [me])
        let purchase = try JSONDecoder().decode(ImportedPurchase.self, from: Data("""
        {"id":"p1","connection_id":"c1","merchant":"Dinner","description":"Dinner","amount_minor":3000,"currency_code":"USD","date":"2026-11-17","pending":false,"removed":false,"review_status":"new","revision":1,"updated_at":1}
        """.utf8))
        let bill = try PurchaseBill([purchase])
        let duplicate = SpendingGroup(name: "Dinner", members: [me, me])
        XCTAssertThrowsError(try bill.draft(.amounts(fixed: [me.id: 3000], remainder: []), group: duplicate, payerID: me.id))
        XCTAssertThrowsError(try bill.draft(.amounts(fixed: [me.id: 1500], remainder: [me.id]), group: group, payerID: me.id))
        XCTAssertThrowsError(try ReceiptMoney.parseMinor("30.001"))
    }
    func testPurchaseDateKeepsLocalCalendarDayAndPayerCanOweZero() throws {
        let purchase = try JSONDecoder().decode(ImportedPurchase.self, from: Data("""
        {"id":"p1","connection_id":"c1","merchant":"Dinner","description":"Dinner","amount_minor":3000,"currency_code":"USD","date":"2026-11-17","pending":false,"removed":false,"review_status":"new","revision":4,"updated_at":1}
        """.utf8))
        let me = GroupMember(name: "Me")
        let friend = GroupMember(name: "Alex")
        let group = SpendingGroup(name: "Dinner", members: [me, friend])
        let draft = try PurchaseBill([purchase]).draft(.amounts(fixed: [friend.id: 3000], remainder: []),
                                                       group: group, payerID: me.id)
        XCTAssertEqual(draft.amounts[me.id], 0)
        XCTAssertEqual(draft.sources.map(\.revision), [4])
        XCTAssertEqual(Calendar.current.component(.day, from: draft.date), 17)
        XCTAssertEqual(Calendar.current.component(.month, from: draft.date), 11)
    }

}
