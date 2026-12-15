import XCTest
@testable import PayBack

final class ImportedPurchaseBillTests: XCTestCase {
    private let you = GroupMember(id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, name: "You")
    private let alex = GroupMember(id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!, name: "Alex")
    private let maya = GroupMember(id: UUID(uuidString: "00000000-0000-0000-0000-000000000003")!, name: "Maya")
    private var group: SpendingGroup { SpendingGroup(name: "Roommates", members: [you, alex, maya]) }

    private func purchase(_ id: String, _ amount: Int, pending: Bool = false, extra: String = "") throws -> ImportedPurchase {
        try JSONDecoder().decode(ImportedPurchase.self, from: Data("""
        {"id":"\(id)","connection_id":"c","merchant":"\(id)","description":"Private","amount_minor":\(amount),"currency_code":"USD","date":"2026-12-12","pending":\(pending),"removed":false,"review_status":"new","revision":4,"updated_at":1\(extra)}
        """.utf8))
    }

    func testWeekendChargesStayDistinctAndAggregateIntoOneReviewedDraft() throws {
        let bill = try PurchaseBill([purchase("Groceries", 6743), purchase("Cab", 2618), purchase("Parking", 1450)])
        let draft = try bill.draft(.items(["Groceries": [you.id, alex.id, maya.id],
                                            "Cab": [you.id, alex.id], "Parking": [maya.id]]),
                                   group: group, payerID: you.id)
        XCTAssertEqual(draft.amounts, [you.id: 35.57, alex.id: 35.57, maya.id: 36.97])
        XCTAssertEqual(draft.amount, 108.11)
        XCTAssertEqual(draft.sources.map(\.id), ["Groceries","Cab","Parking"])
        XCTAssertEqual(draft.sources.map(\.revision), [4,4,4])
        XCTAssertFalse(draft.description.contains("Groceries"))
    }

    func testDinnerAdjustmentsAndSharedItemReconcileInWholeCents() async throws {
        let bill = try PurchaseBill([purchase("Cafe", 5989, extra: """
        ,"source_kind":"receipt","items":[{"id":"1","name":"Tacos","amount_minor":1875},{"id":"2","name":"Ramen","amount_minor":1650},{"id":"3","name":"Dumplings","amount_minor":925},{"id":"4","name":"Tea","amount_minor":500}],"tax_minor":439,"tip_minor":900,"discount_minor":300
        """)])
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
        XCTAssertEqual(revised.sources, draft.sources)
    }

    func testFixedSharesAndRemaindersProtectThePayerAndDoNotInvolveOutsiders() throws {
        let bill = try PurchaseBill([purchase("Hotel", 20476)])
        let plan = PurchaseInterpretation.amounts(fixed: [alex.id: 5215], remainder: [maya.id, you.id])
        let draft = try bill.draft(plan, group: group, payerID: you.id)
        XCTAssertEqual(draft.amounts, [you.id: 76.31, alex.id: 52.15, maya.id: 76.30])
        let covered = try bill.draft(.amounts(fixed: [alex.id: 20476], remainder: []), group: group, payerID: you.id)
        XCTAssertEqual(covered.amounts, [you.id: 0, alex.id: 204.76])
    }

    func testZeroExcludesANonpayerFromBothReviewAndVisibility() throws {
        let bill = try PurchaseBill([purchase("Dinner", 1001)])
        let plan = PurchaseInterpretation.amounts(fixed: [maya.id: 0], remainder: [you.id, alex.id])
        let draft = try bill.draft(plan, group: group, payerID: you.id)
        XCTAssertEqual(draft.amounts, [you.id: 5.01, alex.id: 5.00])
        let direct = SpendingGroup(name: "Alex", members: [you, alex], isDirect: true)
        XCTAssertThrowsError(try bill.draft(.amounts(fixed: [you.id: 1001], remainder: [alex.id]),
                                           group: direct, payerID: you.id))
    }

    func testRejectsPartialInvalidOrFabricatedProposals() throws {
        let bill = try PurchaseBill([purchase("One", 800), purchase("Two", 100)])
        let invalid: [PurchaseInterpretation] = [
            .amounts(fixed: [alex.id: 901], remainder: [you.id]),
            .amounts(fixed: [you.id: -1], remainder: [alex.id]),
            .amounts(fixed: [you.id: 200], remainder: [you.id]),
            .amounts(fixed: [you.id: 800], remainder: []),
            .amounts(fixed: [UUID(): 900], remainder: []),
            .items(["One": [you.id]]),
            .items(["One": [alex.id], "Two": [UUID()]]),
            .clarification("Which Alex?")
        ]
        for proposal in invalid {
            XCTAssertThrowsError(try bill.draft(proposal, group: group, payerID: you.id))
        }
    }

    func testSourcesMustBeFreshDistinctAndWithinTheUSDRange() throws {
        let x = try purchase("One", 201)
        XCTAssertThrowsError(try PurchaseBill([x,x]))
        XCTAssertThrowsError(try PurchaseBill([]))
        XCTAssertThrowsError(try PurchaseBill([x,purchase("Other", 300, pending:true)]))
        XCTAssertThrowsError(try PurchaseBill([x,purchase("Other", 100_000_000_000)]))
        XCTAssertThrowsError(try PurchaseBill((1...9).map { try purchase(String($0), 100) }))
        XCTAssertThrowsError(try PurchaseBill([purchase("Bad receipt", 200, extra: """
            ,"source_kind":"receipt","items":[{"id":"1","name":"Tea","amount_minor":100}]
            """)]))
    }
}
