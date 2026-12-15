import XCTest
@testable import PayBack
#if !PAYBACK_CI_NO_CONVEX
private actor ReceiptRecordingTransport: ConvexServiceTransport {
    struct Call: Sendable { let name: String; let arguments: [String: String] }
    private var calls: [Call] = []
    func recordedCalls() -> [Call] { calls }
    func query<Response: Decodable & Sendable>(_ name: String, arguments: [String: String], yielding: Response.Type) async throws -> Response {
        calls.append(Call(name: name, arguments: arguments))
        let json = name == "purchases:duplicateCandidates" ?
            #"{"purchase_revision":7,"candidates":[{"id":"old","merchant":"Cafe","amount_minor":400,"currency_code":"USD","date":"2026-11-17","review_status":"new","revision":3,"source":"inactive_bank","same_transaction":true}],"has_more":false}"# :
            "{\"connections\":[],\"purchases\":[],\"has_more\":false}"
        return try JSONDecoder().decode(Response.self, from: Data(json.utf8))
    }
    func mutation<Response: Decodable & Sendable>(_ name: String, arguments: [String: String], yielding: Response.Type) async throws -> Response {
        calls.append(Call(name: name, arguments: arguments))
        return try JSONDecoder().decode(Response.self, from: Data("""
        {"id":"receipt","connection_id":"manual","merchant":"Cafe","description":"Cafe","amount_minor":400,"currency_code":"USD","date":"2026-11-17","pending":false,"removed":false,"review_status":"new","revision":7,"updated_at":1}
        """.utf8))
    }
}

final class ConvexPurchaseTransportTests: XCTestCase {
    func testReceiptCarriesReviewedSourceAndAllAmountsAsConvexNumbers() async throws {
        let transport = ReceiptRecordingTransport()
        let input = try ReceiptPurchaseInput(requestID: "retry-key", merchant: "Cafe", date: "2026-11-17", amountMinor: 400,
            receiptText: "Coffee 3.50", items: [ReceiptPurchaseItem(id: "coffee", name: "Coffee", amountMinor: 350)],
            taxMinor: 25, tipMinor: 50, discountMinor: 25)
        let result = try await ConvexPurchaseService(transport: transport).createReceipt(input: input, expectedAccountID: "A")
        XCTAssertEqual(result.id, "receipt")
        let calls = await transport.recordedCalls()
        let call = try XCTUnwrap(calls.first)
        XCTAssertEqual(call.name, "purchases:createReceipt")
        XCTAssertEqual(call.arguments["expected_account_id"], "\"A\"")
        XCTAssertEqual(call.arguments["request_id"], "\"retry-key\"")
        XCTAssertEqual(call.arguments["receipt_text"], "\"Coffee 3.50\"")
        for (key, cents) in [("amount_minor", 400), ("tax_minor", 25), ("tip_minor", 50), ("discount_minor", 25)] {
            XCTAssertEqual(try JSONDecoder().decode(Double.self, from: Data(try XCTUnwrap(call.arguments[key]).utf8)), Double(cents))
            XCTAssertFalse(call.arguments[key, default: ""].contains("$integer"))
        }
        struct Item: Decodable { let id: String; let name: String; let amount_minor: Double }
        let items = try JSONDecoder().decode([Item].self, from: Data(try XCTUnwrap(call.arguments["items"]).utf8))
        XCTAssertEqual(items.first?.amount_minor, 350)
        XCTAssertFalse(call.arguments["items", default: ""].contains("$integer"))
    }

    func testDuplicateResolutionBindsBothRevisionsAndActor() async throws {
        let transport = ReceiptRecordingTransport()
        let service = ConvexPurchaseService(transport: transport)
        _ = try await service.duplicateCandidates(purchaseID: "new", expectedAccountID: "A")
        _ = try await service.resolveDuplicate(purchaseID: "new", purchaseRevision: 7, candidateID: "old", candidateRevision: 3,
            resolution: .distinct, expectedAccountID: "A")
        let calls = await transport.recordedCalls()
        XCTAssertEqual(calls.map(\.name), ["purchases:duplicateCandidates", "purchases:resolveDuplicate"])
        XCTAssertEqual(calls.last?.arguments["purchase_revision"], "7")
        XCTAssertEqual(calls.last?.arguments["candidate_revision"], "3")
        XCTAssertEqual(calls.last?.arguments["resolution"], "\"distinct\"")
        XCTAssertEqual(calls.last?.arguments["expected_account_id"], "\"A\"")
    }

    func testReconnectedBankCopyCanBeKeptUsingBothRevisions() async throws {
        let transport = ReceiptRecordingTransport()
        let service = ConvexPurchaseService(transport: transport)
        let review = try await service.duplicateCandidates(purchaseID: "new", expectedAccountID: "A")
        let duplicate = try XCTUnwrap(review.candidates.first)
        XCTAssertEqual(duplicate.source, "inactive_bank")
        XCTAssertEqual(duplicate.same_transaction, true)
        _ = try await service.resolveDuplicate(purchaseID: "new", purchaseRevision: review.purchase_revision,
            candidateID: duplicate.id, candidateRevision: duplicate.revision, resolution: .keepSelected, expectedAccountID: "A")
        let calls = await transport.recordedCalls()
        XCTAssertEqual(calls.last?.arguments["resolution"], "\"keep_selected\"")
        XCTAssertEqual(calls.last?.arguments["candidate_revision"], "3")
        XCTAssertEqual(calls.last?.arguments["purchase_revision"], "7")
    }

    func testPagingOmitsAbsentCursorAndEncodesPresentCursor() async throws {
        let transport = ReceiptRecordingTransport()
        let service = ConvexPurchaseService(transport: transport)
        _ = try await service.fetchInbox(expectedAccountID: "A")
        _ = try await service.fetchInbox(expectedAccountID: "A", cursor: "next-page")
        let calls = await transport.recordedCalls()
        XCTAssertNil(calls.first?.arguments["cursor"])
        XCTAssertEqual(calls.last?.arguments["cursor"], "\"next-page\"")
    }
}
#endif
