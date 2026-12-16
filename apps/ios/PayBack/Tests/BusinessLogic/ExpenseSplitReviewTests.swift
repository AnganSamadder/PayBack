import XCTest
@testable import PayBack

final class ExpenseSplitReviewTests: XCTestCase {
    private let me = UUID(), alex = UUID(), maya = UUID()
    private var people: [PurchaseSplitRequest.Person] {
        [.init(id: me, name: "You", isMe: true),
         .init(id: alex, name: "Alex", isMe: false),
         .init(id: maya, name: "Maya", isMe: false)]
    }

    func testNoBankOrReceiptAndPayerIsNotTheSpeaker() async throws {
        let context = try ExpenseSplitContext(total: 91.73, payerID: maya, people: people, kind: .group)
        let request = context.request("I owe $18.50, Alex and Maya split the rest")
        XCTAssertTrue(request.items.isEmpty)
        let (plan, method) = try await PurchaseAssistant.interpret(request) { _ in
            XCTFail("A supported instruction must also work without Apple Intelligence")
            return nil
        }
        let split = try context.review(plan, method: method)
        XCTAssertEqual(split.amounts, [me: 18.50, alex: 36.62, maya: 36.61])
        XCTAssertEqual(split.context.payerID, maya)
        let edit = context.request("Actually I owe $22.50", previous: split.interpretation)
        let (change, source) = try await PurchaseAssistant.interpret(edit)
        let revised = try context.review(change, method: source)
        XCTAssertEqual(revised.amounts, [me: 22.50, alex: 34.62, maya: 34.61])
        XCTAssertEqual(split.amounts[me], 18.50)
    }

    func testReviewedAmountsBecomeStaleAndCannotBeRescaled() throws {
        let context = try ExpenseSplitContext(total: 17, payerID: me, people: people, kind: .group)
        let split = try context.review(.amounts(fixed: [me: 1099, alex: 601], remainder: []), method: .device)
        XCTAssertEqual(split.amounts, [me: 10.99, alex: 6.01])
        XCTAssertNil(split.validation(total: 17, payerID: me))
        XCTAssertNotNil(split.validation(total: 17.01, payerID: me))
        XCTAssertNotNil(split.validation(total: 17, payerID: alex))
        XCTAssertNotNil(split.validation(total: .nan, payerID: me))
        XCTAssertThrowsError(try context.review(.amounts(fixed: [UUID(): 1700], remainder: []), method: .device))
        XCTAssertThrowsError(try context.review(.amounts(fixed: [alex: 1701], remainder: [me]), method: .typed))
        XCTAssertThrowsError(try context.review(.items([:]), method: .device))
        XCTAssertThrowsError(try context.review(.clarification("Which Alex?"), method: .device))
    }

    func testDirectFriendMayPayAndBeOwedTheFullAmount() throws {
        let context = try ExpenseSplitContext(total: 67.43, payerID: alex, people: Array(people.prefix(2)), kind: .direct)
        let split = try context.review(.amounts(fixed: [me: 6743], remainder: []), method: .typed)
        XCTAssertEqual(split.amounts, [alex: 0, me: 67.43])
        XCTAssertThrowsError(try context.review(.amounts(fixed: [alex: 6743], remainder: []), method: .manual))
        XCTAssertThrowsError(try context.review(.amounts(fixed: [maya: 1], remainder: [alex, me]), method: .device))
    }

    func testDirectRidePayerIsExplicitAndTheOtherPersonGetsTheRest() async throws {
        let ride = try ExpenseSplitContext(total: 43.87, payerID: alex, people: Array(people.prefix(2)), kind: .direct)
        for phrase in ["I owe $16.25. Alex paid the whole fare.", "My share is $16.25",
                       "I owe Alex $16.25", "I owe $16.25 to Alex"] {
            let (plan, method) = try await PurchaseAssistant.interpret(ride.request(phrase)) { _ in
                XCTFail("These two-person splits should also work without a model")
                return nil
            }
            let split = try ride.review(plan, method: method)
            XCTAssertEqual(split.amounts, [me: 16.25, alex: 27.62])
            XCTAssertEqual(split.context.payerID, alex)
            let correction = ride.request("Actually, make my share $17.30.", previous: plan)
            let (updated, _) = try await PurchaseAssistant.interpret(correction) { _ in nil }
            XCTAssertEqual(try ride.review(updated, method: .typed).amounts, [me: 17.30, alex: 26.57])
        }
    }

    func testDinnerClubNamedSharesAndOddCentRemainderWorkWithoutAModel() async throws {
        let jordan = UUID()
        let dinner = try ExpenseSplitContext(total: 187.51, payerID: me, people: people + [
            .init(id: jordan, name: "Jordan", isMe: false)
        ], kind: .group)
        for wording in ["Alex and Maya should each pay $38.75. Jordan and I will split what is left evenly.",
                        "Alex and Maya owe $38.75 each. Split the rest between Jordan and me."] {
            let (plan, method) = try await PurchaseAssistant.interpret(dinner.request(wording)) { _ in
                XCTFail("Each named share and the two remainder recipients are explicit")
                return nil
            }
            XCTAssertEqual(method, .typed)
            XCTAssertEqual(try dinner.review(plan, method: method).amounts,
                           [alex: 38.75, maya: 38.75, me: 55.01, jordan: 55])
        }
        let over = dinner.request("Alex and Maya owe $100 each. Split the rest between Jordan and me.")
        let (plan, _) = try await PurchaseAssistant.interpret(over) { _ in nil }
        guard case .clarification(let issue) = plan else { return XCTFail("Already over budget") }
        XCTAssertTrue(issue.contains("12.49"))
    }

    func testDirectShareWithStatedTotalAndFullFareCorrection() async throws {
        let ride = try ExpenseSplitContext(total: 43.87, payerID: alex, people: Array(people.prefix(2)), kind: .direct)
        let request = ride.request("I pay $30 of the $43.87 and Alex covers the rest.")
        let (initial, _) = try await PurchaseAssistant.interpret(request) { _ in
            XCTFail("A checked share of a stated total should work offline")
            return nil
        }
        XCTAssertEqual(try ride.review(initial, method: .typed).amounts, [me: 30, alex: 13.87])
        for text in ["I owe Alex the full $43.87.", "Actually, I owe Alex the whole fare.",
                     "I owe Alex all of it", "I owe the entire amount", "I owe it all"] {
            let (plan, _) = try await PurchaseAssistant.interpret(ride.request(text, previous: initial)) { _ in
                XCTFail("Do not ask a model to decide who paid")
                return nil
            }
            XCTAssertEqual(try ride.review(plan, method: .typed).amounts, [me: 43.87, alex: 0], text)
        }
    }

    func testStatedTotalAndDebtorMustAgreeWithTheEditor() async throws {
        let ride = try ExpenseSplitContext(total: 43.87, payerID: alex, people: Array(people.prefix(2)), kind: .direct)
        for text in ["I pay $30 of the $50 and Alex covers the rest", "I owe Alex the full $43",
                     "Alex owes me the full $43.87", "I owe Maya the whole fare", "Alex owes it all",
                     "I owe the whole bill and Alex owes $12"] {
            let (plan, _) = try await PurchaseAssistant.interpret(ride.request(text)) { _ in
                XCTFail("An inconsistent total or debt needs clarification")
                return nil
            }
            guard case .clarification = plan else { return XCTFail(text) }
        }
    }

    func testConflictingPayerOrAmountCannotFlipTheDebt() async throws {
        let ride = try ExpenseSplitContext(total: 43.87, payerID: me, people: Array(people.prefix(2)), kind: .direct)
        for phrase in ["Alex paid, I owe $16.25", "Alex picked up the $43.87 cab fare home. My share is $16.25.",
                       "I paid $40, Alex paid $3.87. Split it evenly.", "I owe Alex $12", "Alex owes Maya $12",
                       "Alex didn’t pay, I paid. Split in half.", "I paid $6 and Alex owes $15",
                       "I owe $16.25 to Alex", "I owe $16.25", "I owe $16.25 for the ride."] {
            let (plan, _) = try await PurchaseAssistant.interpret(ride.request(phrase)) { _ in
                XCTFail("Never let a model silently discard a payer")
                return .amounts(fixed: [self.me: 1625], remainder: [self.alex])
            }
            guard case .clarification = plan else { return XCTFail("Check who paid for \(phrase)") }
        }
        let neutralShare = SplitInstructions.interpret(ride.request("My share is $16.25"))
        XCTAssertEqual(neutralShare, .amounts(fixed: [me: 1625], remainder: [alex]))
    }

    func testSingleModelAmountOnlyDeterminesRemainderForTwoPeople() throws {
        let ride = try ExpenseSplitContext(total: 43.87, payerID: alex, people: Array(people.prefix(2)), kind: .direct)
        let instruction = "I owe $16.25 for the ride."
        let plan = DeviceSplitAssistant.validate([("16.25", ["me"])], for: ride.request(instruction))
        XCTAssertEqual(plan, .amounts(fixed: [me: 1625], remainder: [alex]))
        XCTAssertEqual(try ride.review(plan, method: .device).amounts, [me: 16.25, alex: 27.62])
        let group = try ExpenseSplitContext(total: 43.87, payerID: alex, people: people, kind: .group)
        let unclear = DeviceSplitAssistant.validate([("16.25", ["me"])], for: group.request(instruction))
        XCTAssertEqual(unclear, .clarification("Who covers the remaining $27.62?"))
    }

    func testModelCannotTurnAPaymentIntoAShareOfTheBill() async throws {
        let ride = try ExpenseSplitContext(total: 43.87, payerID: me, people: Array(people.prefix(2)), kind: .direct)
        for (text, person) in [("For the ride home, I owe $16.25.", "me"),
                               ("Alex is owed $16.25 for our ride.", "Alex")] {
            let request = ride.request(text)
            let (plan, _) = try await PurchaseAssistant.interpret(request) { input in
                DeviceSplitAssistant.validate([("16.25", [person])], for: input)
            }
            XCTAssertEqual(plan, .clarification(request.payerGuidance))
        }
        let paidByAlex = try ride.changingPayer(to: alex)
        let message = paidByAlex.request("Alex still owes $16.25 for the cab.")
        XCTAssertEqual(DeviceSplitAssistant.validate([("16.25", ["Alex"])], for: message),
                       .clarification(message.payerGuidance))
    }

    func testNewTotalRepricesOnlyARemainderAndPayerRequiresAnotherReview() throws {
        let original = try ExpenseSplitContext(total: 204.76, payerID: me, people: people, kind: .group)
        let old = try original.review(.amounts(fixed: [alex: 5215], remainder: [me, maya]), method: .typed)
        let changed = try ExpenseSplitContext(total: 200, payerID: me, people: people, kind: .group)
        let repriced = try changed.review(old.interpretation, method: old.method)
        XCTAssertEqual(repriced.amounts, [alex: 52.15, me: 73.93, maya: 73.92])
        XCTAssertNotNil(old.validation(total: 200, payerID: me))
        let otherPayer = try changed.changingPayer(to: alex)
        XCTAssertEqual(try otherPayer.review(repriced.interpretation, method: .typed).context.payerID, alex)
        XCTAssertNotNil(repriced.validation(total: 200, payerID: alex))
        XCTAssertThrowsError(try changed.changingPayer(to: UUID()))
        XCTAssertThrowsError(try changed.review(.amounts(fixed: [me: 7631, alex: 5215, maya: 7630],
                                                           remainder: []), method: .manual))
    }

    func testMultipleFriendsRequireMeAndAnotherPersonEvenWhenSomeoneElsePaid() throws {
        let context = try ExpenseSplitContext(total: 50, payerID: alex, people: people, kind: .groupedIndividual)
        let missingMe = PurchaseInterpretation.amounts(fixed: [alex: 2500, maya: 2500], remainder: [])
        XCTAssertThrowsError(try context.review(missingMe, method: .typed))
        let paidByMe = try context.changingPayer(to: me)
        XCTAssertThrowsError(try paidByMe.review(.amounts(fixed: [me: 5000], remainder: []), method: .manual))
        XCTAssertEqual(try paidByMe.review(missingMe, method: .manual).amounts, [me: 0, alex: 25, maya: 25])
    }

    func testAmountEditorConservesCentsAndDisallowsUnassignedBalances() throws {
        let context = try ExpenseSplitContext(total: 101.03, payerID: me, people: people, kind: .group)
        let shares = try PurchaseInterpretation.manual(people: people, values: [alex: "20"], shareRemaining: true)
        XCTAssertEqual(try context.review(shares, method: .manual).amounts, [me: 40.52, alex: 20, maya: 40.51])
        let partial = try PurchaseInterpretation.manual(people: people, values: [me: "20"], shareRemaining: false)
        XCTAssertThrowsError(try context.review(partial, method: .manual))
        XCTAssertThrowsError(try PurchaseInterpretation.manual(people: people, values: [me: "20.001"], shareRemaining: true))
    }

    func testOnlyValidTotalsAndSelectedPeopleCanReachTheAssistant() {
        for total in [0, -10, 0.001, .nan, .infinity, 1_000_000_001] as [Double] {
            XCTAssertThrowsError(try ExpenseSplitContext(total: total, payerID: me, people: people, kind: .group))
        }
        XCTAssertThrowsError(try ExpenseSplitContext(total: 10, payerID: nil, people: people, kind: .group))
        XCTAssertThrowsError(try ExpenseSplitContext(total: 10, payerID: UUID(), people: people, kind: .group))
        XCTAssertThrowsError(try ExpenseSplitContext(total: 10, payerID: me, people: people + [people[0]], kind: .group))
        XCTAssertThrowsError(try ExpenseSplitContext(total: 10, payerID: me, people: people, kind: .direct))
    }
}
