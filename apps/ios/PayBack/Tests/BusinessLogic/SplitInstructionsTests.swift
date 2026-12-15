import XCTest
@testable import PayBack

final class SplitInstructionsTests: XCTestCase {
    private let me = UUID(), alex = UUID(), maya = UUID()
    private var people: [PurchaseSplitRequest.Person] {
        [.init(id: me, name: "You", isMe: true),
         .init(id: alex, name: "Alex Tran", isMe: false),
         .init(id: maya, name: "Maya", isMe: false)]
    }

    private func interpret(_ instruction: String, items: [String] = [],
                           previous: PurchaseInterpretation? = nil,
                           people: [PurchaseSplitRequest.Person]? = nil) -> PurchaseInterpretation? {
        SplitInstructions.interpret(.init(instruction: instruction, totalMinor: 5400, people: people ?? self.people,
            items: items.enumerated().map { .init(id: String($0.offset), name: $0.element, amountMinor: 1000) },
            previous: previous))
    }

    func testEqualAndExplicitSubset() {
        XCTAssertEqual(interpret("Split equally."), .amounts(fixed: [:], remainder: [me, alex, maya]))
        XCTAssertEqual(interpret("Please split it evenly between Alex Tran and me."),
                       .amounts(fixed: [:], remainder: [alex, me]))
        XCTAssertEqual(interpret("split between Maya and Alex"), .amounts(fixed: [:], remainder: [maya, alex]))
        XCTAssertEqual(interpret("Split the bill equally among everyone"), .amounts(fixed: [:], remainder: [maya, alex, me]))
    }

    func testRemainderCorrectionsRetainEarlierFixedAmounts() {
        let original = PurchaseInterpretation.amounts(fixed: [alex: 1800], remainder: [me, maya])
        XCTAssertEqual(interpret("Actually, split the rest between Maya and me", previous: original), original)
        XCTAssertEqual(interpret("I take the rest", previous: original),
                       .amounts(fixed: [alex: 1800], remainder: [me]))
        XCTAssertEqual(interpret("Actually, Alex owes $16, split the rest equally", previous: original),
                       .amounts(fixed: [alex: 1600], remainder: [me, maya]))
        XCTAssertEqual(interpret("Split equally between Maya and me", previous: original),
                       .amounts(fixed: [:], remainder: [me, maya]))
    }

    func testDollarSharesAndExplicitRest() {
        XCTAssertEqual(interpret("Alex owes $18.75, Maya owes $12 and I’ll cover the rest"),
                       .amounts(fixed: [alex: 1875, maya: 1200], remainder: [me]))
        XCTAssertEqual(interpret("Alex $11, split the rest between Maya and me"),
                       .amounts(fixed: [alex: 1100], remainder: [maya, me]))
        XCTAssertEqual(interpret("Alex had $18, split the rest equally"),
                       .amounts(fixed: [alex: 1800], remainder: [maya, me]))
        XCTAssertEqual(interpret("I owe 20.5 and Alex owes 33.50"),
                       .amounts(fixed: [me: 2050, alex: 3350], remainder: []))
    }

    func testTabAndHalvesWorkOfflineForDifferentParticipants() throws {
        let concert = PurchaseSplitRequest(
            instruction: "Put $68.42 on Maya’s tab. Alex and I will go halves on what’s left.",
            totalMinor: 18_297, people: people, items: [], expensePayerID: me)
        let plan = try XCTUnwrap(SplitInstructions.interpret(concert))
        XCTAssertEqual(plan, .amounts(fixed: [maya: 6842], remainder: [alex, me]))
        XCTAssertEqual(try plan.amountShares(totalMinor: concert.totalMinor, orderedIDs: [me, alex, maya]),
                       [me: 5728, alex: 5727, maya: 6842])
        let other = PurchaseInterpretation.amounts(fixed: [alex: 1740], remainder: [me, maya])
        XCTAssertEqual(interpret("Put $17.40 on Alex Tran's tab, Maya and I go halves on the rest."), other)
        XCTAssertEqual(interpret("Alex owes $17.40. Maya and I split what's left."), other)
        XCTAssertEqual(interpret("Alex owes $17.40. Split what’s left equally."), other)
        XCTAssertEqual(interpret("Put $17.40 on Alex's tab and Maya and I share the balance."), other)
        XCTAssertEqual(interpret("Split the balance between Maya and me.", previous: other), other)
        XCTAssertEqual(interpret("Maya and I will go halves on what’s left.", previous: other), other)
        XCTAssertEqual(interpret("Alex and I go halves"), .amounts(fixed: [:], remainder: [alex, me]))
        XCTAssertEqual(interpret("Put $19 on my tab. Alex and Maya go halves on the balance."),
                       .amounts(fixed: [me: 1900], remainder: [alex, maya]))
    }

    func testHalvesRequiresTwoPeopleAndAnUnambiguousTab() {
        let otherAlex = PurchaseSplitRequest.Person(id: UUID(), name: "Alex Lee", isMe: false)
        guard case .clarification = interpret("Put $20 on Alex’s tab, Maya and I go halves on the rest",
                                             people: people + [otherAlex]) else {
            return XCTFail("Don't choose between two Alexes")
        }
        for phrase in ["Alex and Maya and I go halves", "I go halves", "Maya and I go halves on what’s left",
                       "Put $19 on Maya’s tab. Alex and Maya go halves on the rest.",
                       "Put $19 on Maya’s tab. Put $22 on Maya's tab. Alex and I go halves",
                       "Put $17 on Jan's tab, Maya and I split what's left.",
                       "Put $30 on Maya's card, Alex and I will go halves on the rest"] {
            guard case .clarification = interpret(phrase) else { return XCTFail("Clarify: \(phrase)") }
        }
        XCTAssertNil(interpret("Put $16 on Alex’s tab, Maya and I go halves on the rest except the drinks"))
    }

    func testExplicitEachAndEveryoneElseWorkWithoutReceiptLines() {
        let two = PurchaseInterpretation.amounts(fixed: [alex: 1275, maya: 1275], remainder: [me])
        XCTAssertEqual(interpret("Alex and Maya each owe $12.75, I cover the rest"), two)
        XCTAssertEqual(interpret("Alex and Maya owe $12.75 each and I cover the rest"), two)
        XCTAssertEqual(interpret("Alex owes $18, everyone else splits the rest"),
                       .amounts(fixed: [alex: 1800], remainder: [me, maya]))
        XCTAssertEqual(interpret("I pay $14.50, split the rest between everyone else"),
                       .amounts(fixed: [me: 1450], remainder: [alex, maya]))
        XCTAssertNil(interpret("Alex and Maya owe $12.75, I cover the rest"))
        XCTAssertNil(interpret("Alex and Maya each owe $12.75 except Maya"))
        guard case .clarification = interpret("Alex and Maya owe $30 each and I cover the rest") else {
            return XCTFail("Each share must count toward the total")
        }
    }

    func testSharedItemsAndCorrections() {
        let labels = ["Tacos", "Ramen", "Tea", "Dumplings"]
        let proposal = interpret("Alex had the tacos, Maya had ramen, I had tea and we shared the dumplings", items: labels)
        XCTAssertEqual(proposal, .items(["0": [alex], "1": [maya], "2": [me], "3": [alex, maya, me]]))
        XCTAssertEqual(interpret("Actually, Maya had the tea", items: labels, previous: proposal),
                       .items(["0": [alex], "1": [maya], "2": [maya], "3": [alex, maya, me]]))
        XCTAssertEqual(interpret("Actually, Alex owes $14.01", previous: .amounts(fixed: [alex: 1500, maya: 2000], remainder: [me])),
                       .amounts(fixed: [alex: 1401, maya: 2000], remainder: [me]))
    }

    func testDinnerIncludingSomethingWeAllShared() {
        let dishes = ["Salmon", "Pasta", "Fries", "Soda"]
        let split = PurchaseInterpretation.items(["0": [alex], "1": [maya], "2": [me, alex, maya], "3": [me]])
        XCTAssertEqual(interpret("Alex had the salmon, Maya had the pasta, I had the soda, and we all shared the fries.",
                                 items: dishes), split)
        XCTAssertEqual(interpret("Alex ordered salmon. Maya ordered pasta. I got soda and we split the fries.",
                                 items: dishes), split)
        XCTAssertNil(interpret("We all shared the fries except Maya", items: ["Fries"]))
    }

    func testSharingWithANamedPersonKeepsTheTwoPairsSeparate() {
        let jordan = UUID()
        let diners = people + [.init(id: jordan, name: "Jordan", isMe: false)]
        let dishes = ["Burrata", "Calamari", "Lobster Mac", "Chocolate Fondue"]
        let instruction = "We all split the burrata and calamari. I shared the lobster mac with Alex, and Maya and Jordan split the chocolate fondue."
        let everyone: Set<UUID> = [me, alex, maya, jordan]
        XCTAssertEqual(interpret(instruction, items: dishes, people: diners),
                       .items(["0": everyone, "1": everyone, "2": [me, alex], "3": [maya, jordan]]))
        XCTAssertEqual(interpret("Alex Tran split a pizza with me. Maya got an espresso.", items: ["Pizza", "Espresso"]),
                       .items(["0": [me, alex], "1": [maya]]))
        XCTAssertEqual(interpret("I had a menu and Maya had the rest", items: ["A Menu", "Menu"]),
                       .items(["0": [me], "1": [maya]]))
    }

    func testSharingTheRestOfTheReceiptKeepsExistingItemClaims() {
        XCTAssertEqual(interpret("Alex had tea, split the rest between Maya and me", items: ["Tea", "Lunch"]),
                       .items(["0": [alex], "1": [maya, me]]))
    }

    func testSharedItemRequiresADistinctUnambiguousPartner() {
        let roster = people + [.init(id: UUID(), name: "Alex Lee", isMe: false)]
        for text in ["I shared pie", "I split pie with", "I shared pie with me", "I split pie with Alex",
                     "I split pie with Sam", "I shared pie with Maya and Alex Tran had pie"] {
            guard case .clarification = interpret(text, items: ["Pie"], people: roster) else {
                return XCTFail("Ask for clarification before assigning: \(text)")
            }
        }
        XCTAssertEqual(interpret("I shared pie with Alex Tran", items: ["Pie"], people: roster),
                       .items(["0": [me, alex]]))
        XCTAssertNil(interpret("I shared pie with Maya except the crust", items: ["Pie"]))
    }

    func testDinnerCorrectionMovesOnlyTheSharedDishesAndTheirTaxAndTip() throws {
        let receipt = try ReceiptReader.read("""
            Juniper Table
            12/12/2026 7:30 PM
            Burrata $22.00
            Calamari $26.00
            Filet $68.00
            Old Fashioned $18.00
            Salmon $46.00
            Lemonade $8.00
            Short Rib $56.00
            Merlot $16.00
            Ravioli $39.00
            Espresso $6.00
            Lobster Mac $42.00
            Chocolate Fondue $28.00
            Subtotal $375.00
            Tax $30.00
            Tip $75.00
            Total $480.00
            """)
        XCTAssertEqual(receipt.warnings, [])
        XCTAssertEqual(receipt.items.count, 12)
        let total = try XCTUnwrap(receipt.totalMinor)
        XCTAssertEqual(total, 48000)
        let jordan = UUID()
        let diners = people + [.init(id: jordan, name: "Jordan", isMe: false)]
        func split(_ text: String, after prior: PurchaseInterpretation? = nil) throws -> PurchaseInterpretation {
            try XCTUnwrap(SplitInstructions.interpret(.init(instruction: text, totalMinor: total,
                people: diners, items: receipt.items, previous: prior)))
        }
        func shares(_ plan: PurchaseInterpretation) throws -> [UUID: Int64] {
            guard case .items(let assignments) = plan else {
                XCTFail("Expected item assignments, got \(plan)")
                return [:]
            }
            return try ReceiptItemSplit.allocate(items: receipt.items, assignments: assignments,
                taxMinor: XCTUnwrap(receipt.taxMinor), tipMinor: XCTUnwrap(receipt.tipMinor),
                discountMinor: 0, participantIDs: diners.map(\.id))
        }
        let original = try split("""
            We all split the burrata and calamari. I got the filet and old fashioned. \
            Alex had salmon and lemonade. Maya had short rib and merlot. Jordan had ravioli and espresso. \
            Alex and I shared the lobster mac. Maya and Jordan split the chocolate fondue.
            """)
        XCTAssertEqual(try shares(original), [me: 15232, alex: 11136, maya: 12544, jordan: 9088])

        let correction = try split("Actually I shared the lobster mac with Maya. Alex and Jordan shared the chocolate fondue.", after: original)
        XCTAssertEqual(try shares(correction), [me: 15232, alex: 10240, maya: 13440, jordan: 9088])
    }

    func testHotelShowsTheExactAmountToFix() {
        let proposal = PurchaseInterpretation.amounts(fixed: [alex: 4215], remainder: [me, maya])
        func revised(_ text: String) -> PurchaseInterpretation? {
            SplitInstructions.interpret(.init(instruction: text, totalMinor: 20476, people: people,
                                               items: [], previous: proposal))
        }
        XCTAssertEqual(revised("Alex $40, Maya $80, me $80"),
                       .clarification("Who covers the remaining $4.76?"))
        XCTAssertEqual(revised("Alex $205 and I cover the rest"),
                       .clarification("The shares are $0.24 over the total."))
        XCTAssertEqual(revised("Alex $50, Maya $80, me $80"),
                       .clarification("The shares are $5.24 over the total."))
        XCTAssertEqual(revised("Alex $45, Maya $80, I cover the rest"),
                       .amounts(fixed: [alex: 4500, maya: 8000], remainder: [me]))
    }

    func testNamedSharedItemAndRemainingItems() {
        XCTAssertEqual(interpret("Alex and I shared the fries, Maya had the rest", items: ["Fries", "Pie", "Tea"]),
                       .items(["0": [me, alex], "1": [maya], "2": [maya]]))
        XCTAssertEqual(interpret("I had The Green Cafe and Alex had Bob’s Deli", items: ["The Green Cafe", "Bob's Deli"]),
                       .items(["0": [me], "1": [alex]]))
        XCTAssertEqual(interpret("I had 7 Eleven and Blue Bottle. Alex had the rest.", items: ["7 Eleven", "Blue Bottle", "Cafe"]),
                       .items(["0": [me], "1": [me], "2": [alex]]))
    }

    func testShortItemNamesNeedASingleMatch() {
        let plan = interpret("We all shared the market, Alex and I split the cab, Maya had parking.",
                             items: ["Harbor Market", "City Cab", "Parking"])
        XCTAssertEqual(plan, .items(["0": [me, alex, maya], "1": [me, alex], "2": [maya]]))
        guard case .clarification = interpret("Alex had the tea and I had the rest",
                                               items: ["Black Tea", "Ginger Tea"]) else {
            return XCTFail("The person needs to identify which tea")
        }
        XCTAssertNil(interpret("Maya had the pie", items: ["Pineapple"]))
    }

    func testChargeFirstAndPersonFirstClausesCanBeMixed() {
        let charges = ["Harbor Market", "City Cab", "Parking"]
        let expected = PurchaseInterpretation.items(["0": [me, alex, maya], "1": [me, alex], "2": [maya]])
        for words in [
            "Harbor Market was for all three of us. Alex and I shared the cab, and the parking was just for Maya.",
            "Parking for Maya, the cab for Alex and me, the market for everyone.",
            "We shared the market. The cab was for me and Alex. Parking was only for Maya.",
            "The market was for all of us. Alex and I shared the cab. Maya had parking."
        ] {
            XCTAssertEqual(interpret(words, items: charges), expected, words)
        }
        XCTAssertEqual(interpret("Actually, parking was for me.", items: charges, previous: expected),
                       .items(["0": [me, alex, maya], "1": [me, alex], "2": [me]]))
        for text in ["Parking was for all two of us", "Parking was for the four of us", "Parking was for all 4 of us"] {
            guard case .clarification = interpret(text, items: ["Parking"]) else {
                return XCTFail("A named headcount must match the selected group.")
            }
        }
        XCTAssertNil(interpret("Parking was for all of us except Alex.", items: ["Parking"]))
        XCTAssertNil(interpret("Parking was for Maya and a guest.", items: ["Parking"]))
        XCTAssertNil(interpret("Parking was just for Maya, the cab for me and Alex, and the market for everyone but me.",
                               items: charges))
    }

    func testOnlyPartialFollowUpsReusePreviousShares() {
        let shares = PurchaseInterpretation.amounts(fixed: [alex: 2000], remainder: [maya, me])
        XCTAssertEqual(interpret("Maya owes $10", previous: shares),
                       .amounts(fixed: [alex: 2000, maya: 1000], remainder: [me]))
        XCTAssertEqual(interpret("Maya owes $54", previous: shares), .amounts(fixed: [maya: 5400], remainder: []))
        XCTAssertEqual(interpret("Maya had tea", items: ["Tea", "Pie"], previous: .items(["0": [alex], "1": [me]])),
                       .items(["0": [maya], "1": [me]]))
    }

    func testAmbiguousMatchesNeedClarification() {
        let roster = people + [.init(id: UUID(), name: "Alex Lee", isMe: false)]
        guard case .clarification = interpret("Alex owes $54", people: roster),
              case .clarification = interpret("Alex had soup and salad, Maya had the rest",
                                             items: ["Soup", "Salad", "Soup and Salad"]),
              case .clarification = interpret("I had tea and Maya had the rest", items: ["Tea", "TEA"]) else {
            return XCTFail("Ambiguous references need clarification")
        }
        XCTAssertEqual(interpret("Alex Tran owes $54", people: roster), .amounts(fixed: [alex: 5400], remainder: []))
    }

    func testUnsupportedInstructionsNeverUseOnlyTheRecognizedPart() {
        for text in ["", "split equally except Alex", "Alex owes $54 plus tip", "Alex owes $54 and",
                     "split 75/25", "split equally, Maya owes $12", "Maya had tea but not pie"] {
            XCTAssertNil(interpret(text, items: ["Tea", "Pie"]), text)
        }
    }

    func testNoUnassignedConflictingInvalidOrStaleShares() {
        for text in ["Alex owes $18", "Alex $55 and I cover the rest", "Alex $-1, Maya $55",
                     "Alex $1.005 and I cover the rest", "Alex $21, Alex $33", "Alex $11, Alex covers the rest",
                     "Alex had tea", "Alex had tea and I had tea, Maya had pie", "Alex had tea and Maya owes $54",
                     "Alex had tea and Ali had pie", "Alex had tea, split the rest between me and me",
                     "Alex shared tea and Maya had pie", "Maya had the rest"] {
            let result = interpret(text, items: ["Tea", "Pie"])
            if case .clarification = result { continue }
            XCTAssertNil(result, text)
        }
        let stale = PurchaseInterpretation.items(["0": [UUID()], "1": [me]])
        guard case .clarification = interpret("Actually, Alex had pie", items: ["Tea", "Pie"], previous: stale) else {
            return XCTFail("A correction must not retain former participants")
        }
    }
}
