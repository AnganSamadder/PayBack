#if DEBUG && targetEnvironment(simulator)
import SwiftUI

/// An opt-in, in-memory rehearsal of Add Expense. Relaunch to clear the sample.
struct ExpenseAssistantFixture: View {
    nonisolated static var isEnabled: Bool {
        Bundle.main.bundleIdentifier == "com.angansamadder.PayBack.ai-splits"
            || ProcessInfo.processInfo.arguments.contains("--expense-assistant-demo")
    }

    @StateObject private var store: AppStore

    init() {
        let store = AppStore(persistence: PersistenceService.isolatedForTesting(),
            accountService: MockAccountService(), expenseCloudService: SampleExpenses(),
            groupCloudService: NoopGroupCloudService(), linkRequestService: MockLinkRequestService(),
            inviteLinkService: MockInviteLinkService(), emailAuthService: MockEmailAuthService(), skipClerkInit: true)
        store.session = UserSession(account: UserAccount(id: "split-fixture", email: "fixture@example.test", displayName: "You"))
        store.isCheckingAuth = false
        let me = GroupMember(id: UUID(uuidString: "00000000-0000-4000-8000-000000000001")!, name: "You", isCurrentUser: true)
        let alex = GroupMember(id: UUID(uuidString: "00000000-0000-4000-8000-000000000002")!, name: "Alex")
        let maya = GroupMember(id: UUID(uuidString: "00000000-0000-4000-8000-000000000003")!, name: "Maya")
        store.currentUser = me
        store.friends = [alex, maya].map { AccountFriend(memberId: $0.id, name: $0.name, hasLinkedAccount: false, status: "manual", linkState: "unlinked") }
        let jordan = GroupMember(id: UUID(uuidString: "00000000-0000-4000-8000-000000000004")!, name: "Jordan")
        store.groups = [
            SpendingGroup(name: "Weekend crew", members: [me, alex, maya]),
            SpendingGroup(name: "Dinner club", members: [me, alex, maya, jordan])
        ]
        _store = StateObject(wrappedValue: store)
    }

    var body: some View {
        VStack(spacing: 0) {
            Text("Sample data · Local only")
                .font(.caption2.weight(.medium)).foregroundStyle(.secondary).padding(4).frame(maxWidth: .infinity)
                .background(.regularMaterial)
            RootView(pendingInviteToken: .constant(nil))
        }
        .environmentObject(store)
    }
}

private actor SampleExpenses: ExpenseCloudService {
    private var expenses: [UUID: Expense] = [:]
    func fetchExpenses() async throws -> [Expense] { Array(expenses.values) }
    func upsertExpense(_ expense: Expense, participants: [ExpenseParticipant]) async throws {
        if ProcessInfo.processInfo.arguments.contains("--slow-sample-save") {
            try await Task.sleep(for: .seconds(8))
        }
        expenses[expense.id] = expense
    }

    func setSettlementState(expenseId: UUID, splitIds: Set<UUID>, settled: Bool,
                            expectedAccountId: String) async throws -> Expense {
        guard expectedAccountId == "split-fixture", var expense = expenses[expenseId],
              splitIds.isSubset(of: Set(expense.splits.map(\.id))) else {
            throw PurchaseFlowError.actionable("Reopen this sample expense.")
        }
        for index in expense.splits.indices where splitIds.contains(expense.splits[index].id) {
            expense.splits[index].isSettled = settled
        }
        expense.isSettled = expense.splits.allSatisfy(\.isSettled)
        expenses[expenseId] = expense
        return expense
    }

    func setSettlementState(expenseId: UUID, memberIds: Set<UUID>, settled: Bool) async throws -> Expense { throw PurchaseFlowError.actionable("Settlement is unavailable in this sample.") }
    func upsertDebugExpense(_ expense: Expense, participants: [ExpenseParticipant]) async throws {}
    func deleteExpense(_ id: UUID) async throws { expenses.removeValue(forKey: id) }
    func deleteDebugExpenses() async throws {}
    func clearLegacyMockExpenses() async throws {}
}
#endif
