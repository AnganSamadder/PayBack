import Foundation

extension AppStore {
    @MainActor
    func resetPurchaseInbox() {
        purchaseRequestID = UUID()
        purchaseDataGeneration = UUID()
        purchaseInbox = .empty
        purchaseInboxError = nil
        isLoadingPurchases = false
    }

    @MainActor
    func loadPurchaseInbox(refresh: Bool = false) async {
        guard let accountID = session?.account.id, !isClearingAllData else { return }
        let epoch = dataEpoch
        let requestID = UUID()
        purchaseRequestID = requestID
        isLoadingPurchases = true
        purchaseInboxError = nil
        defer {
            if purchaseRequestID == requestID, dataEpoch == epoch, session?.account.id == accountID {
                isLoadingPurchases = false
            }
        }
        do {
            var refreshWarning: String?
            if refresh {
                do { try await purchaseCloudService.refresh(expectedAccountID: accountID) }
                catch {
                    guard !(error is CancellationError), !Task.isCancelled else { throw CancellationError() }
                    refreshWarning = PurchaseFlowError.message(for: error)
                }
            }
            try Task.checkCancellation()
            guard purchaseRequestID == requestID, dataEpoch == epoch, session?.account.id == accountID else { return }
            let result = try await purchaseCloudService.fetchInbox(expectedAccountID: accountID)
            guard purchaseRequestID == requestID, dataEpoch == epoch, session?.account.id == accountID,
                  !Task.isCancelled else { return }
            purchaseInbox = result
            purchaseInboxError = refreshWarning
        } catch {
            guard purchaseRequestID == requestID, dataEpoch == epoch, session?.account.id == accountID,
                  !Task.isCancelled, !(error is CancellationError) else { return }
            purchaseInboxError = PurchaseFlowError.message(for: error)
        }
    }

    @MainActor
    func loadMorePurchaseInbox() async {
        guard let accountID = session?.account.id, !isClearingAllData, !isLoadingPurchases,
              purchaseInbox.has_more, let cursor = purchaseInbox.next_cursor else { return }
        let epoch = dataEpoch
        let generation = purchaseDataGeneration
        let requestID = UUID()
        purchaseRequestID = requestID
        isLoadingPurchases = true
        defer {
            if purchaseRequestID == requestID, dataEpoch == epoch, session?.account.id == accountID {
                isLoadingPurchases = false
            }
        }
        do {
            let page = try await purchaseCloudService.fetchInbox(expectedAccountID: accountID, cursor: cursor)
            guard purchaseRequestID == requestID, dataEpoch == epoch, session?.account.id == accountID,
                  generation == purchaseDataGeneration, !Task.isCancelled, !isClearingAllData else { return }
            let existingIDs = Set(purchaseInbox.purchases.map(\.id))
            purchaseInbox = PurchaseInboxSnapshot(connections: page.connections,
                purchases: purchaseInbox.purchases + page.purchases.filter { !existingIDs.contains($0.id) },
                has_more: page.has_more, next_cursor: page.next_cursor,
                bank_configured: page.bank_configured, bank_environment: page.bank_environment)
        } catch {
            guard purchaseRequestID == requestID, dataEpoch == epoch, session?.account.id == accountID,
                  generation == purchaseDataGeneration, !Task.isCancelled, !(error is CancellationError) else { return }
            purchaseInboxError = PurchaseFlowError.message(for: error)
        }
    }

    @MainActor
    private func withCurrentPurchaseSession<Value: Sendable>(
        _ operation: @Sendable (String) async throws -> Value
    ) async throws -> Value {
        guard let accountID = session?.account.id, !isClearingAllData else { throw PayBackError.authSessionMissing }
        let epoch = dataEpoch
        let generation = purchaseDataGeneration
        func isCurrent() -> Bool {
            session?.account.id == accountID && dataEpoch == epoch &&
                purchaseDataGeneration == generation && !Task.isCancelled && !isClearingAllData
        }
        do {
            let value = try await operation(accountID)
            guard isCurrent() else { throw CancellationError() }
            return value
        } catch {
            guard isCurrent() else { throw CancellationError() }
            throw error
        }
    }

    @MainActor
    func importReceipt(_ input: ReceiptPurchaseInput) async throws -> ImportedPurchase {
        let service = purchaseCloudService
        let accountID = session?.account.id
        let epoch = dataEpoch
        let generation = purchaseDataGeneration
        let result = try await withCurrentPurchaseSession {
            try await service.createReceipt(input: input, expectedAccountID: $0)
        }
        await loadPurchaseInbox()
        guard session?.account.id == accountID, dataEpoch == epoch,
              purchaseDataGeneration == generation, !Task.isCancelled, !isClearingAllData else { throw CancellationError() }
        return result
    }

    @MainActor
    func purchaseDuplicateCandidates(for purchase: ImportedPurchase) async throws -> PurchaseDuplicateCandidates {
        let service = purchaseCloudService
        let result = try await withCurrentPurchaseSession {
            try await service.duplicateCandidates(purchaseID: purchase.id, expectedAccountID: $0)
        }
        guard result.purchase_revision == purchase.revision else {
            throw PurchaseFlowError.actionable("This purchase changed. Refresh before reviewing duplicates.")
        }
        return result
    }

    @MainActor
    func resolvePurchaseDuplicate(_ purchase: ImportedPurchase, candidate: PurchaseDuplicateCandidate,
                                  resolution: PurchaseDuplicateResolution) async throws -> ImportedPurchase {
        let service = purchaseCloudService
        let accountID = session?.account.id
        let epoch = dataEpoch
        let generation = purchaseDataGeneration
        let result = try await withCurrentPurchaseSession {
            try await service.resolveDuplicate(purchaseID: purchase.id, purchaseRevision: purchase.revision,
                candidateID: candidate.id, candidateRevision: candidate.revision, resolution: resolution, expectedAccountID: $0)
        }
        await loadPurchaseInbox()
        guard session?.account.id == accountID, dataEpoch == epoch,
              purchaseDataGeneration == generation, !Task.isCancelled, !isClearingAllData else { throw CancellationError() }
        return result
    }

    @MainActor
    func createPurchaseConnection(reconnecting connectionID: String? = nil) async throws -> URL {
        let service = purchaseCloudService
        return try await withCurrentPurchaseSession {
            try await service.createHostedLink(expectedAccountID: $0, connectionID: connectionID)
        }
    }

    @MainActor
    func dismissPurchase(_ purchaseID: String) async throws {
        let service = purchaseCloudService
        try await withCurrentPurchaseSession { try await service.dismiss(purchaseID: purchaseID, expectedAccountID: $0) }
        await loadPurchaseInbox()
    }

    @MainActor
    func disconnectPurchaseConnection(_ connectionID: String) async throws {
        let service = purchaseCloudService
        let accountID = session?.account.id
        let epoch = dataEpoch
        var failure: Error?
        do {
            try await withCurrentPurchaseSession {
                try await service.disconnect(connectionID: connectionID, expectedAccountID: $0)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // The server stops imports before asking Plaid to remove access. Read back even
            // when that request fails or its response was lost.
            failure = error
        }
        resetPurchaseInbox()
        let generation = purchaseDataGeneration
        await loadPurchaseInbox()
        guard accountID == session?.account.id, epoch == dataEpoch, generation == purchaseDataGeneration,
              !Task.isCancelled, !isClearingAllData else { throw CancellationError() }
        if let failure, !purchaseInbox.connections.contains(where: { $0.id == connectionID && $0.status == "disconnected" }) {
            throw failure
        }
    }
}
