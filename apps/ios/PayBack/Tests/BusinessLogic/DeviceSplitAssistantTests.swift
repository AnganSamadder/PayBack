import XCTest
@testable import PayBack

final class DeviceSplitAssistantTests: XCTestCase {
    private let me = UUID(), alex = UUID(), sam = UUID()
    private let items = [
        ReceiptPurchaseItem(id: "a", name: "Market", amountMinor: 3000),
        ReceiptPurchaseItem(id: "b", name: "Cafe", amountMinor: 2400)
    ]

    private func validate(_ instruction: String, _ rows: [(String, [String])],
                          items: [ReceiptPurchaseItem] = [], previous: PurchaseInterpretation? = nil,
                          samName: String = "Sam") -> PurchaseInterpretation {
        let request = PurchaseSplitRequest(instruction: instruction, totalMinor: 5400, people: [
            .init(id: alex, name: "Alex Lee", isMe: false),
            .init(id: me, name: "Casey", isMe: true),
            .init(id: sam, name: samName, isMe: false)
        ], items: items, previous: previous)
        return DeviceSplitAssistant.validate(rows, for: request)
    }

    private func assertClarifies(_ result: PurchaseInterpretation, line: UInt = #line) {
        guard case .clarification(let question) = result else {
            return XCTFail("Unexpected split \(result)", line: line)
        }
        XCTAssertFalse(question.isEmpty, line: line)
        XCTAssertFalse(question.contains("Private"), line: line)
    }

    func testMapsSpeakerAndLiteralAmountsWithoutModelArithmetic() {
        XCTAssertEqual(validate("Go halves with Alex and me", [("rest", ["Alex", "me"])]),
                       .amounts(fixed: [:], remainder: [alex, me]))
        XCTAssertEqual(validate("Put $12.45 on Alex's tab, Sam and I cover the balance",
                                [("12.45", ["Alex"]), ("rest", ["Sam", "me"])]),
                       .amounts(fixed: [alex: 1245], remainder: [me, sam]))
        XCTAssertEqual(validate("Alex pays 20, I pay 34", [("20", ["Alex"]), ("34", ["me"])]),
                       .amounts(fixed: [alex: 2000, me: 3400], remainder: []))
        XCTAssertEqual(validate("Alex pays 20 and everyone else splits the rest",
                                [("20", ["Alex"]), ("rest", ["everyone"])]),
                       .amounts(fixed: [alex: 2000], remainder: [me, sam]))
    }

    func testModelCannotRelabelOtherCurrenciesAsDollars() {
        let rows = [("10", ["Alex"]), ("rest", ["me"])]
        for amount in ["CAD 10", "10 euros", "₹10", "10 sek", "CHF 10", "C$10", "10 GBP"] {
            assertClarifies(validate("Put \(amount) on Alex’s tab, I cover the rest.", rows))
        }
        XCTAssertEqual(validate("Put USD 10 on Alex’s tab, I cover the rest.", rows),
                       .amounts(fixed: [alex: 1000], remainder: [me]))
    }

    func testAnIncidentalWeCannotExpandTheAudience() {
        let text = "We ordered dinner. Just split it between Alex and me."
        assertClarifies(validate(text, [("rest", ["everyone"])]))
        assertClarifies(validate("Everyone was there but split this between Alex and me.", [("rest", ["everyone"])]))
        XCTAssertEqual(validate(text, [("rest", ["Alex", "me"])]), .amounts(fixed: [:], remainder: [alex, me]))
        XCTAssertEqual(validate("Can we all split this?", [("rest", ["everyone"])]),
                       .amounts(fixed: [:], remainder: [me, alex, sam]))
    }

    func testValidateBindsPeopleToTheirAmountsAndItems() {
        for phrase in ["Alex’s portion is $10, mine is $44.", "$10 for Alex and $44 for me",
                       "Alex gets $10. My part is $44.", "Mine is $44 while Alex’s is $10."] {
            assertClarifies(validate(phrase, [("44", ["Alex"]), ("10", ["me"])]))
            XCTAssertEqual(validate(phrase, [("44", ["me"]), ("10", ["Alex"])]),
                           .amounts(fixed: [alex: 1000, me: 4400], remainder: []), phrase)
        }
        assertClarifies(validate("Alex gets $10, the rest is mine.", [("rest", ["Alex"]), ("10", ["me"])]))
        let reversed = [("Market", ["me"]), ("Cafe", ["Alex"])]
        assertClarifies(validate("I took Cafe. Alex got Market.", reversed, items: items))
        assertClarifies(validate("Market for Alex, Cafe for myself", reversed, items: items))
        assertClarifies(validate("I took Cafe. Alex got Market.",
                                 [("Market", ["Alex", "me"]), ("Cafe", ["me"])], items: items))
    }

    func testJoiningTwoClaimsCannotSwapItemsOrExpandAShare() {
        let correct = [("Market", ["Alex"]), ("Cafe", ["me"])]
        for phrase in ["I took Cafe and Alex got Market.", "Market for Alex and Cafe for myself",
                       "I took Cafe AND Alex got Market."] {
            assertClarifies(validate(phrase, [("Market", ["me"]), ("Cafe", ["Alex"])], items: items))
            assertClarifies(validate(phrase, [("Market", ["Alex", "me"]), ("Cafe", ["me"])], items: items))
            XCTAssertEqual(validate(phrase, correct, items: items), .items(["a": [alex], "b": [me]]))
        }
        let phrase = "Alex and I took Cafe and Sam got Market."
        XCTAssertEqual(validate(phrase, [("Market", ["Sam"]), ("Cafe", ["Alex", "me"])], items: items),
                       .items(["a": [sam], "b": [alex, me]]))
        assertClarifies(validate(phrase, [("Market", ["Alex"]), ("Cafe", ["Sam", "me"])], items: items))
        XCTAssertEqual(validate("I took Cafe and Market.", [("Market", ["me"]), ("Cafe", ["me"])], items: items),
                       .items(["a": [me], "b": [me]]))
    }

    func testANameInASharedItemCannotMoveToADifferentClaim() {
        let correct = [("Market", ["Sam"]), ("Cafe", ["Alex", "me"])]
        let misplaced = [("Market", ["Sam", "Alex"]), ("Cafe", ["me"])]
        let repeated = [("Market", ["Sam", "Alex"]), ("Cafe", ["me", "Alex"])]
        for phrase in ["Alex and I took Cafe and Sam got Market.",
                       "Sam took Market and Alex and I got Cafe.",
                       "Market for Sam and Cafe for Alex and me.",
                       "Cafe for me and Alex and Market for Sam."] {
            assertClarifies(validate(phrase, misplaced, items: items))
            assertClarifies(validate(phrase, repeated, items: items))
            XCTAssertEqual(validate(phrase, correct, items: items), .items(["a": [sam], "b": [alex, me]]), phrase)
        }
        assertClarifies(validate("Alex took Market and I got Cafe.",
                                 [("Market", ["Alex", "me"]), ("Cafe", ["me"])], items: items))
    }

    func testRejectsUnknownInventedOrAmbiguousNames() {
        assertClarifies(validate("Split with Private and me", [("rest", ["Private", "me"])]))
        assertClarifies(validate("Split with Sammy and me", [("rest", ["Sam", "me"])]))
        assertClarifies(validate("Split Alex and me", [("rest", ["Alex", "me"])], samName: "Alex Doe"))
        assertClarifies(validate("Split Alex and me", [("rest", ["Alex Lee", "me"])], samName: "Alex Doe"))
        assertClarifies(validate("Split Alex and me", [("rest", ["Alex", "Alex", "me"])]))
        assertClarifies(validate("Split Alex and me", [("rest", ["everyone"])]))
        assertClarifies(validate("Split Alex and Sam", [("rest", ["Alex", "me"])]))
        assertClarifies(validate("Split Alex and Sam and me", [("rest", ["Alex", "me"])]))
        assertClarifies(validate("How much does Alex owe me?", [("rest", ["Alex"])]))
        assertClarifies(validate("Alex does $8.50 and the two of us split the rest",
                                 [("8.50", ["Alex"]), ("rest", ["me"])]))
        assertClarifies(validate("Private", []))
    }

    func testHalvesDoesNotMeanAnyNumberOfPeopleOrIgnoreAnException() {
        assertClarifies(validate("Can Alex, Sam and I go halves?", [("rest", ["Alex", "Sam", "me"])]))
        assertClarifies(validate("Go halves with Alex", [("rest", ["Alex"])]))
        assertClarifies(validate("Put $16 on Alex’s tab, Sam and I go halves on the rest except drinks",
                                 [("16", ["Alex"]), ("rest", ["Sam", "me"])]))
        assertClarifies(validate("Alex and I will go halves on what’s left.", [("rest", ["Alex", "me"])]))
    }

    func testSpeakerPronounsMustBeGroundedAndEveryoneCannotOverrideAnExclusion() {
        let plan = PurchaseInterpretation.items(["a": [alex], "b": [me]])
        XCTAssertEqual(validate("I took Cafe. Alex got Market.",
                                [("Market", ["Alex"]), ("Cafe", ["I"])], items: items), plan)
        XCTAssertEqual(validate("Market for Alex, Cafe for myself",
                                [("Market", ["Alex"]), ("Cafe", ["myself"])], items: items), plan)
        assertClarifies(validate("Alex took Market and Sam had Cafe",
                                 [("Market", ["Alex"]), ("Cafe", ["I"])], items: items))
        assertClarifies(validate("Everyone except Alex", [("rest", ["everyone"])]))
        assertClarifies(validate("We split it, leave Sam out", [("rest", ["everyone"])]))
        assertClarifies(validate("Alex covers all of it", [("rest", ["everyone"])]))
    }

    func testRejectsUnstatedOrUnsupportedAmountsAndOverlappingShares() {
        for amount in ["10.001", "10.50", "-10", ".10", "10%", "10 percent", "10 cents",
                       "€10", "10/44", "60", "10 and Sam 2"] {
            assertClarifies(validate("Alex pays \(amount), rest for me", [("10", ["Alex"]), ("rest", ["me"])]))
        }
        assertClarifies(validate("Alex pays 10", [("10", ["Alex"])]))
        assertClarifies(validate("Alex pays 10 and Alex and I split the rest",
                                 [("10", ["Alex"]), ("rest", ["Alex", "me"])]))
    }

    func testModelClarifiesAnImbalanceInExactCents() {
        XCTAssertEqual(validate("Alex gets $20 and Sam gets $29.24", [("20", ["Alex"]), ("29.24", ["Sam"])]),
                       .clarification("Who covers the remaining $4.76?"))
        XCTAssertEqual(validate("Alex gets $54.01", [("54.01", ["Alex"])]),
                       .clarification("The shares are $0.01 over the total."))
    }

    func testPatchesPreviousProposalWithoutKeepingStaleIDs() {
        let previous = PurchaseInterpretation.amounts(fixed: [alex: 1800], remainder: [me, sam])
        XCTAssertEqual(validate("Change Alex to $16.50", [("16.50", ["Alex"])], previous: previous),
                       .amounts(fixed: [alex: 1650], remainder: [me, sam]))
        assertClarifies(validate("Change Alex to $16.50", [("16.50", ["Alex"])],
                                 previous: .amounts(fixed: [alex: 1800], remainder: [UUID()])))
        let purchases = PurchaseInterpretation.items(["a": [alex], "b": [me, sam]])
        XCTAssertEqual(validate("Market went to Alex and Sam and I shared Cafe",
                                [("Market", ["Alex"]), ("Cafe", ["Sam", "me"])], items: items), purchases)
        XCTAssertEqual(validate("Actually Cafe was mine", [("Cafe", ["me"])], items: items, previous: purchases),
                       .items(["a": [alex], "b": [me]]))
        assertClarifies(validate("Actually Cafe was mine", [("Cafe", ["me"])], items: items,
                                 previous: .items(["a": [UUID()], "b": [me, sam]])))
    }

    func testRemainderCorrectionPreservesNamedFixedSharesButFullEqualSplitReplacesThem() {
        let original = PurchaseInterpretation.amounts(fixed: [alex: 1800], remainder: [me, sam])
        let rows = [("rest", ["Sam", "me"])]
        XCTAssertEqual(validate("Actually split the rest between Sam and me", rows, previous: original), original)
        XCTAssertEqual(validate("Split the whole total between Sam and me", rows, previous: original),
                       .amounts(fixed: [:], remainder: [me, sam]))
        assertClarifies(validate("Sam and I will take the remainder", rows,
                                 previous: .amounts(fixed: [UUID(): 1800], remainder: [sam, me])))
        assertClarifies(validate("The rest goes to Alex and me", [("rest", ["Alex", "me"])], previous: original))
    }

    func testModelCorrectionCannotInheritAnOmittedPersonFromOtherItems() {
        let original = PurchaseInterpretation.items(["a": [me], "b": [sam]])
        let change = "Actually put the Market on Alex and Sam."
        assertClarifies(validate(change, [("Market", ["Alex"])], items: items, previous: original))
        XCTAssertEqual(validate(change, [("Market", ["Alex", "Sam"])], items: items, previous: original),
                       .items(["a": [alex, sam], "b": [sam]]))
    }

    func testModelCanUseAnUnambiguousShortItemMentionOnly() {
        let lines = [ReceiptPurchaseItem(id: "trip", name: "City Cab", amountMinor: 1000),
                     ReceiptPurchaseItem(id: "store", name: "Harbor Market", amountMinor: 4400)]
        let rows = [("Cab", ["me", "Alex"]), ("Market", ["everyone"])]
        XCTAssertEqual(validate("The cab was for Alex and me. We all shared the market.", rows, items: lines),
                       .items(["trip": [me, alex], "store": [me, alex, sam]]))
        assertClarifies(validate("Alex and I took the bus and we all shared the market.", rows, items: lines))
        assertClarifies(validate("Alex and I took the cab and we all shared the market.", rows, items: lines + [
            ReceiptPurchaseItem(id: "other", name: "Night Cab", amountMinor: 1000)
        ]))
    }

    func testMentionedChargesCannotBeDroppedFromAModelCorrection() {
        let charges = [ReceiptPurchaseItem(id: "trip", name: "City Cab", amountMinor: 1050),
                       ReceiptPurchaseItem(id: "spot", name: "Parking", amountMinor: 1250),
                       ReceiptPurchaseItem(id: "store", name: "Harbor Market", amountMinor: 3100)]
        let previous = PurchaseInterpretation.items(["trip": [me], "spot": [me], "store": [alex, sam, me]])
        let edit = "Move the cab to Alex and parking to Sam."
        assertClarifies(validate(edit, [("Parking", ["Sam"])], items: charges, previous: previous))
        assertClarifies(validate("We shared the cab and market but only Alex used parking.",
                                 [("rest", ["everyone"])], items: charges))
        XCTAssertEqual(validate(edit, [("Parking", ["Sam"]), ("Cab", ["Alex"])], items: charges,
                                previous: previous),
                       .items(["trip": [alex], "spot": [sam], "store": [alex, sam, me]]))
        let teas = [ReceiptPurchaseItem(id: "a", name: "Black Tea", amountMinor: 1200),
                    ReceiptPurchaseItem(id: "b", name: "Green Tea", amountMinor: 4200)]
        XCTAssertEqual(validate("Give Alex the black tea", [("Black Tea", ["Alex"])], items: teas,
                                previous: .items(["a": [me], "b": [sam]])),
                       .items(["a": [alex], "b": [sam]]))
    }

    func testRequiresEveryItemExactlyOnceAndRejectsInventedAssignments() {
        let rows = [("Market", ["Alex"]), ("Cafe", ["me"])]
        assertClarifies(validate("Alex got Market", rows, items: items))
        assertClarifies(validate("Alex got Market, Cafe was mine", [rows[0]], items: items))
        assertClarifies(validate("Alex got Market, Cafe was mine", rows + [rows[0]], items: items))
        assertClarifies(validate("Alex and Sam got Market, Cafe was mine", rows, items: items))
        assertClarifies(validate("Alex got Market, Cafe was mine and $5 on Sam", rows, items: items))
        assertClarifies(validate("Alex got Market, Cafe was mine", [rows[0]], items: items,
                                 previous: .items(["a": [alex], "b": [sam]])))
        assertClarifies(validate("Alex got Market, Cafe was mine", rows, items: items + [
            ReceiptPurchaseItem(id: "c", name: "CAFE", amountMinor: 1)
        ]))
        assertClarifies(validate("Alex got Market and I cover the rest", [rows[0], ("rest", ["me"])], items: items))
    }
}
