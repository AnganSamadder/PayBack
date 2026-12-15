import Foundation

protocol PurchaseCloudService: Sendable {
    func createReceipt(input: ReceiptPurchaseInput, expectedAccountID: String) async throws -> ImportedPurchase
    func duplicateCandidates(purchaseID: String, expectedAccountID: String) async throws -> PurchaseDuplicateCandidates
    func resolveDuplicate(purchaseID: String, purchaseRevision: Double, candidateID: String, candidateRevision: Double,
                          resolution: PurchaseDuplicateResolution, expectedAccountID: String) async throws -> ImportedPurchase
    func fetchInbox(expectedAccountID: String) async throws -> PurchaseInboxSnapshot
    func fetchInbox(expectedAccountID: String, cursor: String?) async throws -> PurchaseInboxSnapshot
    func createHostedLink(expectedAccountID: String, connectionID: String?) async throws -> URL
    func refresh(expectedAccountID: String) async throws
    func disconnect(connectionID: String, expectedAccountID: String) async throws
    func dismiss(purchaseID: String, expectedAccountID: String) async throws
}

struct UnavailablePurchaseCloudService: PurchaseCloudService {
    private var unavailable: PurchaseFlowError {
        .actionable("Bank connections are not available yet. Try again later or contact support.")
    }
    func fetchInbox(expectedAccountID: String) async throws -> PurchaseInboxSnapshot { throw unavailable }
    func createHostedLink(expectedAccountID: String, connectionID: String?) async throws -> URL { throw unavailable }
    func refresh(expectedAccountID: String) async throws { throw unavailable }
    func disconnect(connectionID: String, expectedAccountID: String) async throws { throw unavailable }
    func dismiss(purchaseID: String, expectedAccountID: String) async throws { throw unavailable }
}

// Defaults preserve older mocks and implementations while keeping unsupported operations explicit.
extension PurchaseCloudService {
    func fetchInbox(expectedAccountID: String, cursor: String?) async throws -> PurchaseInboxSnapshot {
        guard cursor == nil else { throw PurchaseFlowError.actionable("More purchases cannot be loaded. Refresh and try again.") }
        return try await fetchInbox(expectedAccountID: expectedAccountID)
    }
    func createReceipt(input: ReceiptPurchaseInput, expectedAccountID: String) async throws -> ImportedPurchase {
        throw PurchaseFlowError.actionable("Receipt import is not available. Try again later.")
    }
    func duplicateCandidates(purchaseID: String, expectedAccountID: String) async throws -> PurchaseDuplicateCandidates {
        throw PurchaseFlowError.actionable("Duplicate review is not available. Try again later.")
    }
    func resolveDuplicate(purchaseID: String, purchaseRevision: Double, candidateID: String, candidateRevision: Double,
                          resolution: PurchaseDuplicateResolution, expectedAccountID: String) async throws -> ImportedPurchase {
        throw PurchaseFlowError.actionable("Duplicate review is not available. Try again later.")
    }
}
