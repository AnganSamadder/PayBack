import XCTest
@testable import PayBack

final class PurchaseAssistantTests: XCTestCase {
    private let me = UUID()
    private let alex = UUID()

    private func request(_ text: String) -> PurchaseSplitRequest {
        PurchaseSplitRequest(instruction: text, totalMinor: 1865, people: [
            .init(id: me, name: "You", isMe: true),
            .init(id: alex, name: "Alex", isMe: false)
        ], items: [])
    }

    func testForeignCurrencyNeedsClarificationBeforeAnyModelCall() async throws {
        for text in ["Alex gets CAD 10, I have the rest", "Put 10 euros on Alex’s tab",
                     "Alex owes ₹10", "Alex owes 10 Canadian dollars"] {
            let (result, _) = try await PurchaseAssistant.interpret(request(text)) { _ in
                XCTFail("Currency checks precede interpretation")
                return .amounts(fixed: [self.alex: 1000], remainder: [self.me])
            }
            guard case .clarification(let message) = result else { return XCTFail(text) }
            XCTAssertTrue(message.contains("USD"), text)
        }
    }

    func testSimpleSplitsAndClarificationsNeverNeedAModel() async throws {
        let (first, method) = try await PurchaseAssistant.interpret(request("Alex $7, I take the rest")) { _ in
            XCTFail("Do not send a simple split to a model")
            return nil
        }
        XCTAssertEqual(first, .amounts(fixed: [alex: 700], remainder: [me]))
        XCTAssertEqual(method, .typed)
        let (second, _) = try await PurchaseAssistant.interpret(request("Alex owes $20")) { _ in
            XCTFail("A model must not correct an excessive charge")
            return nil
        }
        guard case .clarification = second else { return XCTFail("The total is only $18.65") }
    }

    func testModelOnlyGetsTheCurrentRequestAndReturnsAProposal() async throws {
        var context = request("Just put $4.25 on Alex’s tab this time")
        context.previous = .amounts(fixed: [alex: 650], remainder: [me])
        let expected = PurchaseInterpretation.amounts(fixed: [alex: 425], remainder: [me])
        let (plan, method) = try await PurchaseAssistant.interpret(context) { input in
            XCTAssertEqual(input.previous, context.previous)
            XCTAssertEqual(input.totalMinor, 1865)
            return DeviceSplitAssistant.validate([("4.25", ["Alex"])], for: input)
        }
        XCTAssertEqual(plan, expected)
        XCTAssertEqual(method, .device)
    }

    func testPaymentInstructionsCannotOverrideTheDefaultPayer() async throws {
        for phrase in ["I owe $16.25. Alex paid the whole fare.", "Alex picked up the $18.65 tab. Split equally.",
                       "Split evenly. It was on Alex’s card.", "Alex fronted it, I'll cover the rest.",
                       "It was paid by Alex. We split it evenly.", "I owe Alex $12.", "I owe $12 to Alex."] {
            let (plan, _) = try await PurchaseAssistant.interpret(request(phrase)) { _ in
                XCTFail("A share-only model cannot safely interpret who paid")
                return .amounts(fixed: [self.me: 1625], remainder: [self.alex])
            }
            guard case .clarification(let message) = plan else {
                return XCTFail("The expense would show the wrong payer for \(phrase)")
            }
            XCTAssertTrue(message.contains("Add Expense"))
        }
    }

    func testSplitAcceptsLanguageThatMatchesTheDefaultPayer() async throws {
        for text in ["Alex owes me $7, I’ll cover the rest", "I paid the bill, Alex owes $7, I cover the rest"] {
            let (plan, _) = try await PurchaseAssistant.interpret(request(text)) { _ in
                XCTFail("The payment matches the default payer")
                return nil
            }
            XCTAssertEqual(plan, .amounts(fixed: [alex: 700], remainder: [me]))
        }
    }

    func testSingleFriendShareWithAnExplicitOrDefaultPayer() async throws {
        for payer in [nil, me] as [UUID?] {
            for phrase in ["Alex owes $7", "Alex owes me $7"] {
                var bill = request(phrase)
                bill.expensePayerID = payer
                let (plan, method) = try await PurchaseAssistant.interpret(bill) { _ in
                    XCTFail("This split is unambiguous without a model")
                    return nil
                }
                XCTAssertEqual(method, .typed)
                XCTAssertEqual(plan, .amounts(fixed: [alex: 700], remainder: [me]))
                XCTAssertEqual(try plan.amountShares(totalMinor: 1865, orderedIDs: [me, alex]),
                               [alex: 700, me: 1165])
            }
        }
    }

    func testUnsupportedDeviceAndFailureGivePrivateGuidance() async {
        for fail in [false, true] {
            do {
                _ = try await PurchaseAssistant.interpret(request("Half this one with Alex")) { _ in
                    if fail { throw NSError(domain: "private-error-data", code: 1) }
                    return nil
                }
                XCTFail("No proposal should be invented")
            } catch {
                XCTAssertFalse(error.localizedDescription.contains("private-error-data"))
                XCTAssertTrue(error.localizedDescription.contains("amount"))
            }
        }
    }

    func testUnavailableModelPointsToLineAssignmentForItemizedBills() async {
        let common = request("Put the bakery run on Alex")
        let input = PurchaseSplitRequest(instruction: common.instruction, totalMinor: common.totalMinor,
            people: common.people, items: [.init(name: "Pie", amountMinor: common.totalMinor)])
        do {
            _ = try await PurchaseAssistant.interpret(input) { _ in nil }
            XCTFail("A model is unavailable and the named item is unknown")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("assign"), error.localizedDescription)
        }
    }

    func testCancellationCannotPublishALateProposal() async {
        let input = request("Half this one with Alex")
        let task = Task {
            try await PurchaseAssistant.interpret(input) { request in
                withUnsafeCurrentTask { $0?.cancel() }
                return .amounts(fixed: [:], remainder: Set(request.people.map(\.id)))
            }
        }
        do {
            _ = try await task.value
            XCTFail("A cancelled split must not reach review")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testEmptyOrOversizedTextNeverReachesAnInterpreter() async {
        for input in ["\n ", String(repeating: "🐶", count: 501)] {
            do {
                _ = try await PurchaseAssistant.interpret(request(input)) { _ in
                    XCTFail("Do not send invalid text to the device")
                    return nil
                }
                XCTFail("Expected guidance")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("1,000"))
            }
        }
    }
}
