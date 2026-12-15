import Foundation
@testable import PayBack

/// Mock expense cloud service for testing AppStore
actor MockExpenseCloudServiceForAppStore: ExpenseCloudService {
    private enum QueuedSettlementResponse {
        case success(Expense, delayNanoseconds: UInt64)
        case failure(PayBackError, delayNanoseconds: UInt64)

        var delayNanoseconds: UInt64 {
            switch self {
            case .success(_, let delayNanoseconds), .failure(_, let delayNanoseconds):
                return delayNanoseconds
            }
        }
    }

    private var expenses: [UUID: Expense] = [:]
    private var participantsByExpenseId: [UUID: [ExpenseParticipant]] = [:]
    private var shouldFail: Bool = false
    private var upsertDelaysNanoseconds: [UInt64] = []
    private var upsertInvocationCount = 0
    private var shouldSuspendUpsert = false
    private var shouldSuspendAfterUpsertCommit = false
    private var checksCancellationBeforeUpsertCommit = false
    private var upsertContinuation: CheckedContinuation<Void, Never>?
    private var settlementInvocationCount = 0
    private var queuedSettlementResponses: [QueuedSettlementResponse] = []
    private var shouldSuspendSettlement = false
    private var settlementContinuation: CheckedContinuation<Void, Never>?
    private var clearAllInvocationCount = 0
    private var deleteDebugInvocationCount = 0
    private var shouldSuspendClearAll = false
    private var clearAllContinuation: CheckedContinuation<Void, Never>?

    private var canonicalSaveResult: SavedExpenseResult?
    private var savedExpectedActorIds: [String] = []
    private(set) var savedPurchaseSources: [[PurchaseSourceReference]] = []
    func configureCanonicalSaveResult(_ result: SavedExpenseResult) { canonicalSaveResult = result }
    func expectedSaveActors() -> [String] { savedExpectedActorIds }
    func saveExpense(_ expense: Expense, participants: [ExpenseParticipant], expectedAccountId: String) async throws -> SavedExpenseResult {
        savedExpectedActorIds.append(expectedAccountId)
        try await upsertExpense(expense, participants: participants)
        return canonicalSaveResult ?? SavedExpenseResult(expense: expense, group: nil)
    }

    func saveExpense(_ expense: Expense, participants: [ExpenseParticipant], expectedAccountId: String,
                     purchaseSources: [PurchaseSourceReference]) async throws -> SavedExpenseResult {
        savedPurchaseSources.append(purchaseSources)
        return try await saveExpense(expense, participants: participants, expectedAccountId: expectedAccountId)
    }

    func upsertExpense(_ expense: Expense, participants: [ExpenseParticipant]) async throws {
        if shouldFail {
            throw PayBackError.authSessionMissing
        }
        upsertInvocationCount += 1
        if shouldSuspendUpsert {
            shouldSuspendUpsert = false
            await withCheckedContinuation { continuation in
                upsertContinuation = continuation
            }
        }
        let delay = upsertDelaysNanoseconds.isEmpty ? 0 : upsertDelaysNanoseconds.removeFirst()
        if delay > 0 {
            try await Task.sleep(nanoseconds: delay)
        }
        if checksCancellationBeforeUpsertCommit { try Task.checkCancellation() }
        expenses[expense.id] = expense
        participantsByExpenseId[expense.id] = participants
        if shouldSuspendAfterUpsertCommit {
            shouldSuspendAfterUpsertCommit = false
            await withCheckedContinuation { upsertContinuation = $0 }
        }
    }

    func fetchExpenses() async throws -> [Expense] {
        if shouldFail {
            throw PayBackError.authSessionMissing
        }
        return Array(expenses.values)
    }

    func setSettlementState(expenseId: UUID, memberIds: Set<UUID>, settled: Bool) async throws -> Expense {
        guard let expense = expenses[expenseId] else { throw PayBackError.expenseNotFound(id: expenseId) }
        let splitIds = Set(expense.splits.filter { memberIds.contains($0.memberId) }.map(\.id))
        return try await setSettlementState(expenseId: expenseId, splitIds: splitIds, settled: settled, expectedAccountId: "mock")
    }

    func setSettlementState(expenseId: UUID, splitIds: Set<UUID>, settled: Bool, expectedAccountId: String) async throws -> Expense {
        settlementInvocationCount += 1
        if !queuedSettlementResponses.isEmpty {
            let response = queuedSettlementResponses.removeFirst()
            if response.delayNanoseconds > 0 {
                try await Task.sleep(nanoseconds: response.delayNanoseconds)
            }
            switch response {
            case .success(let expense, _):
                return expense
            case .failure(let error, _):
                throw error
            }
        }
        if shouldSuspendSettlement {
            await withCheckedContinuation { continuation in
                settlementContinuation = continuation
            }
        }
        if shouldFail {
            throw PayBackError.authSessionMissing
        }
        guard var expense = expenses[expenseId] else {
            throw PayBackError.expenseNotFound(id: expenseId)
        }

        expense.splits = expense.splits.map { split in
            guard splitIds.contains(split.id) else { return split }
            var updatedSplit = split
            updatedSplit.isSettled = settled
            return updatedSplit
        }
        expense.isSettled = expense.splits.allSatisfy(\.isSettled)
        expenses[expenseId] = expense
        return expense
    }

    func deleteExpense(_ expenseId: UUID) async throws {
        if shouldFail {
            throw PayBackError.authSessionMissing
        }
        expenses.removeValue(forKey: expenseId)
        participantsByExpenseId.removeValue(forKey: expenseId)
    }

    func clearLegacyMockExpenses() async throws {
        // No-op for mock
    }

    func upsertDebugExpense(_ expense: Expense, participants: [ExpenseParticipant]) async throws {
        if shouldFail {
            throw PayBackError.authSessionMissing
        }
        expenses[expense.id] = expense
        participantsByExpenseId[expense.id] = participants
    }

    func deleteDebugExpenses() async throws {
        deleteDebugInvocationCount += 1
    }

    func clearAllData() async throws {
        clearAllInvocationCount += 1
        if shouldSuspendClearAll {
            await withCheckedContinuation { continuation in
                clearAllContinuation = continuation
            }
        }
        if shouldFail {
            throw PayBackError.networkUnavailable
        }
        expenses.removeAll()
        participantsByExpenseId.removeAll()
    }

    // Test helpers
    func addExpense(_ expense: Expense) {
        expenses[expense.id] = expense
    }

    func setShouldFail(_ fail: Bool) {
        shouldFail = fail
    }

    func setUpsertDelaysNanoseconds(_ delays: [UInt64]) {
        upsertDelaysNanoseconds = delays
    }

    func currentUpsertInvocationCount() -> Int {
        upsertInvocationCount
    }

    func suspendNextUpsert() {
        shouldSuspendUpsert = true
    }

    func suspendNextUpsertAfterCommit() { shouldSuspendAfterUpsertCommit = true }
    func setCancellationBeforeUpsertCommit(_ enabled: Bool) { checksCancellationBeforeUpsertCommit = enabled }
    func isUpsertSuspended() -> Bool { upsertContinuation != nil }

    func resumeUpsert() {
        shouldSuspendUpsert = false
        upsertContinuation?.resume()
        upsertContinuation = nil
    }

    func currentSettlementInvocationCount() -> Int {
        settlementInvocationCount
    }

    func enqueueSettlementSuccess(_ expense: Expense, delayNanoseconds: UInt64 = 0) {
        queuedSettlementResponses.append(.success(expense, delayNanoseconds: delayNanoseconds))
    }

    func enqueueSettlementFailure(_ error: PayBackError, delayNanoseconds: UInt64 = 0) {
        queuedSettlementResponses.append(.failure(error, delayNanoseconds: delayNanoseconds))
    }

    func suspendNextSettlement() {
        shouldSuspendSettlement = true
    }

    func resumeSettlement() {
        shouldSuspendSettlement = false
        settlementContinuation?.resume()
        settlementContinuation = nil
    }

    func currentClearAllInvocationCount() -> Int {
        clearAllInvocationCount
    }

    func currentDeleteDebugInvocationCount() -> Int {
        deleteDebugInvocationCount
    }

    func suspendNextClearAll() {
        shouldSuspendClearAll = true
    }

    func resumeClearAll() {
        shouldSuspendClearAll = false
        clearAllContinuation?.resume()
        clearAllContinuation = nil
    }

    func reset() {
        canonicalSaveResult = nil
        savedExpectedActorIds = []
        expenses.removeAll()
        participantsByExpenseId.removeAll()
        shouldFail = false
        upsertDelaysNanoseconds.removeAll()
        upsertInvocationCount = 0
        shouldSuspendUpsert = false
        shouldSuspendAfterUpsertCommit = false
        checksCancellationBeforeUpsertCommit = false
        upsertContinuation?.resume()
        upsertContinuation = nil
        settlementInvocationCount = 0
        queuedSettlementResponses.removeAll()
        shouldSuspendSettlement = false
        settlementContinuation?.resume()
        settlementContinuation = nil
        clearAllInvocationCount = 0
        deleteDebugInvocationCount = 0
        shouldSuspendClearAll = false
        clearAllContinuation?.resume()
        clearAllContinuation = nil
    }

    func participants(for expenseId: UUID) -> [ExpenseParticipant]? {
        participantsByExpenseId[expenseId]
    }
}
