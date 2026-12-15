import Foundation

#if !PAYBACK_CI_NO_CONVEX
import ConvexMobile

struct ConvexPurchaseService: PurchaseCloudService {
    private let transport: any ConvexServiceTransport
    init(client: ConvexClient) { transport = LiveConvexServiceTransport(client: client) }
    init(transport: any ConvexServiceTransport) { self.transport = transport }

    private func arguments(_ accountID: String, extra: [String: ConvexEncodable?] = [:]) throws -> [String: String] {
        guard !accountID.isEmpty else { throw ConvexServiceTransportError.expectedActorRequired }
        var args = extra
        args["expected_account_id"] = accountID
        return try ConvexTransportArguments.encode(args)
    }

    private struct ReceiptItemArgument: Codable, ConvexEncodable {
        let id: String
        let name: String
        let amount_minor: Double
    }

    func createReceipt(input: ReceiptPurchaseInput, expectedAccountID: String) async throws -> ImportedPurchase {
        let items: [ConvexEncodable?] = input.items.map {
            ReceiptItemArgument(id: $0.id, name: $0.name, amount_minor: Double($0.amountMinor))
        }
        return try await transport.mutation("purchases:createReceipt", arguments: arguments(expectedAccountID, extra: [
            "request_id": input.requestID, "merchant": input.merchant, "date": input.date,
            "amount_minor": Double(input.amountMinor), "receipt_text": input.receiptText, "items": items,
            "tax_minor": Double(input.taxMinor), "tip_minor": Double(input.tipMinor), "discount_minor": Double(input.discountMinor)
        ]), yielding: ImportedPurchase.self)
    }

    func duplicateCandidates(purchaseID: String, expectedAccountID: String) async throws -> PurchaseDuplicateCandidates {
        try await transport.query("purchases:duplicateCandidates",
            arguments: arguments(expectedAccountID, extra: ["purchase_id": purchaseID]), yielding: PurchaseDuplicateCandidates.self)
    }

    func resolveDuplicate(purchaseID: String, purchaseRevision: Double, candidateID: String, candidateRevision: Double,
                          resolution: PurchaseDuplicateResolution, expectedAccountID: String) async throws -> ImportedPurchase {
        try await transport.mutation("purchases:resolveDuplicate", arguments: arguments(expectedAccountID, extra: [
            "purchase_id": purchaseID, "purchase_revision": purchaseRevision, "candidate_id": candidateID,
            "candidate_revision": candidateRevision, "resolution": resolution.rawValue
        ]), yielding: ImportedPurchase.self)
    }

    func fetchInbox(expectedAccountID: String) async throws -> PurchaseInboxSnapshot {
        try await fetchInbox(expectedAccountID: expectedAccountID, cursor: nil)
    }

    func fetchInbox(expectedAccountID: String, cursor: String?) async throws -> PurchaseInboxSnapshot {
        var extra: [String: ConvexEncodable?] = [:]
        if let cursor { extra["cursor"] = cursor }
        return try await transport.query("purchases:list", arguments: arguments(expectedAccountID, extra: extra), yielding: PurchaseInboxSnapshot.self)
    }

    private struct SafeErrorPayload: Decodable { let code: String }

    private func mapped<Value>(_ operation: () async throws -> Value) async throws -> Value {
        do { return try await operation() }
        catch {
            if let error = error as? ClientError, case .ConvexError(let data) = error,
               let payload = try? JSONDecoder().decode(SafeErrorPayload.self, from: Data(data.utf8)) {
                switch payload.code {
                case "PURCHASES_NOT_CONFIGURED":
                    throw PurchaseFlowError.actionable("Bank connections are not configured. Ask support to finish bank connection setup.")
                case "PURCHASES_REAUTH_REQUIRED":
                    throw PurchaseFlowError.actionable("Your bank needs you to sign in again. Tap Reconnect account in Bank accounts.")
                case "PURCHASES_SYNC_LIMIT":
                    throw PurchaseFlowError.actionable("This bank returned more purchase history than PayBack can sync at once. Contact support for help.")
                case "PURCHASES_UNAVAILABLE":
                    throw PurchaseFlowError.actionable("Your bank could not be reached. Try refreshing in a few minutes.")
                default: break
                }
            }
            throw error
        }
    }

    private struct HostedLink: Decodable, Sendable { let url: String }
    func createHostedLink(expectedAccountID: String, connectionID: String?) async throws -> URL {
        var extra: [String: ConvexEncodable?] = [:]
        if let connectionID { extra["connection_id"] = connectionID }
        let response = try await mapped {
            try await transport.action("purchaseConnections:createHostedLink",
                arguments: arguments(expectedAccountID, extra: extra), yielding: HostedLink.self)
        }
        guard let url = URL(string: response.url), url.scheme == "https", let host = url.host,
              url.user == nil, url.password == nil, url.port == nil || url.port == 443,
              host == "plaid.com" || host.hasSuffix(".plaid.com") else {
            throw PayBackError.underlying(message: "The bank connection link was invalid. Try again.")
        }
        return url
    }

    func refresh(expectedAccountID: String) async throws {
        _ = try await mapped {
            try await transport.action("purchaseConnections:refresh", arguments: arguments(expectedAccountID), yielding: ConvexIgnoredResult.self)
        }
    }

    func disconnect(connectionID: String, expectedAccountID: String) async throws {
        _ = try await mapped {
            try await transport.action("purchaseConnections:disconnect",
                arguments: arguments(expectedAccountID, extra: ["connection_id": connectionID]), yielding: ConvexIgnoredResult.self)
        }
    }

    func dismiss(purchaseID: String, expectedAccountID: String) async throws {
        _ = try await transport.mutation("purchases:dismiss",
            arguments: arguments(expectedAccountID, extra: ["purchase_id": purchaseID]), yielding: ConvexIgnoredResult.self)
    }
}
#endif
