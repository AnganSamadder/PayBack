#if DEBUG && targetEnvironment(simulator)
import SwiftUI

/// Explicit opt-in local UI fixture. Never used by release builds or real accounts.
struct PurchaseJourneyFixture: View {
    // A dedicated bundle never starts Clerk or connects to a shared deployment,
    // even if iOS relaunches it without its original arguments after Hosted Link.
    static let isPlaidSandbox = Bundle.main.bundleIdentifier == "com.angansamadder.PayBack.plaid-sandbox"

    @StateObject private var store: AppStore
    @State private var profilePath: [ProfileRoute] = []
    private let assistantDemo = ProcessInfo.processInfo.arguments.contains("--purchase-assistant-demo")
    private let walkthrough = ProcessInfo.processInfo.arguments.contains("--purchase-fixture-walkthrough")

    init() {
        let service = PurchaseJourneyFixtureService(includeSampleBank: walkthrough || assistantDemo)
        var purchases: any PurchaseCloudService = service
        var expenses: any ExpenseCloudService = service
        #if !PAYBACK_CI_NO_CONVEX
        if Self.isPlaidSandbox {
            let local = PurchaseSandboxTransport()
            purchases = ConvexPurchaseService(transport: local)
            expenses = ConvexExpenseService(transport: local)
        }
        #endif
        let store = AppStore(persistence: PersistenceService.isolatedForTesting(),
            accountService: MockAccountService(), purchaseCloudService: purchases,
            expenseCloudService: expenses, groupCloudService: NoopGroupCloudService(),
            linkRequestService: MockLinkRequestService(), inviteLinkService: MockInviteLinkService(),
            emailAuthService: MockEmailAuthService(), skipClerkInit: true)
        store.session = UserSession(account: UserAccount(id: "purchase-fixture", email: "fixture@example.test", displayName: "You"))
        store.isCheckingAuth = false
        store.groups = [SpendingGroup(name: walkthrough ? "Dinner with Alex" : "Fixture dinner",
                                      members: [store.currentUser, GroupMember(name: "Alex")])]
        if assistantDemo || Self.isPlaidSandbox {
            let me = GroupMember(id: UUID(uuidString: "00000000-0000-4000-8000-000000000001")!, name: "You", isCurrentUser: true)
            let alex = GroupMember(id: UUID(uuidString: "00000000-0000-4000-8000-000000000002")!, name: "Alex")
            let maya = GroupMember(id: UUID(uuidString: "00000000-0000-4000-8000-000000000003")!, name: "Maya")
            store.currentUser = me
            store.friends = [alex, maya].map { AccountFriend(memberId: $0.id, name: $0.name, hasLinkedAccount: false, status: "manual", linkState: "unlinked") }
            if Self.isPlaidSandbox {
                store.groups = []
            } else {
                let jordan = GroupMember(id: UUID(uuidString: "00000000-0000-4000-8000-000000000004")!, name: "Jordan")
                store.groups = [
                    SpendingGroup(name: "Weekend crew", members: [me, alex, maya]),
                    SpendingGroup(name: "Dinner club", members: [me, alex, maya, jordan])
                ]
            }
        }
        _store = StateObject(wrappedValue: store)
    }

    var body: some View {
        VStack(spacing: 0) {
            Text(Self.isPlaidSandbox ? "Plaid Sandbox · Disposable test profile" : "Sample data · Local only · No bank connection")
                .font(.caption2.weight(.medium)).foregroundStyle(.secondary).padding(4).frame(maxWidth: .infinity)
                .background(.regularMaterial)
            if assistantDemo && ProcessInfo.processInfo.arguments.contains("--purchase-from-add") {
                RootView(pendingInviteToken: .constant(nil))
            } else if walkthrough {
                ProfileView(path: $profilePath)
            } else {
                PurchaseInboxView()
            }
        }
        .environmentObject(store)
    }
}

private actor PurchaseJourneyFixtureService: PurchaseCloudService, ExpenseCloudService {
    private var purchases: [String: ImportedPurchase] = [:]
    private var expenses: [UUID: Expense] = [:]
    private var connections: [PurchaseConnection] = []

    init(includeSampleBank: Bool) {
        if includeSampleBank {
            let bank = PurchaseConnection(id: "sample-bank", institution_name: "Demo Bank",
                                          status: "active", last_synced_at: nil)
            connections = [bank]
            let sample = """
            [
              {"id":"sample-posted","connection_id":"sample-bank","merchant":"Harbor Market","description":"Groceries","amount_minor":3600,"currency_code":"USD","date":"2026-12-11","pending":false,"removed":false,"review_status":"new","revision":1,"updated_at":1},
              {"id":"sample-pending","connection_id":"sample-bank","merchant":"Beacon Coffee","description":"Coffee","amount_minor":650,"currency_code":"USD","date":"2026-12-10","pending":true,"removed":false,"review_status":"new","revision":1,"updated_at":1}
            ]
            """
            if let rows = try? JSONDecoder().decode([ImportedPurchase].self, from: Data(sample.utf8)) {
                purchases = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
            }
        }
        if ProcessInfo.processInfo.arguments.contains("--purchase-assistant-demo") {
            purchases.removeAll()
            let demo = [("Harbor Market", 6743), ("City Cab", 2618), ("Parking", 1450),
                        ("Lakeside Hotel", 20476), ("Beacon Coffee", 650)]
            for (index, row) in demo.enumerated() {
                let name = "sample-\(index)"
                let data: [String: Any] = [
                    "id": name, "connection_id": "sample-bank", "merchant": row.0, "description": row.0,
                    "amount_minor": row.1, "currency_code": "USD", "date": index < 3 ? "2026-12-12" : "2026-12-11",
                    "pending": index == 4, "removed": false, "review_status": "new",
                    "revision": 1, "updated_at": 1
                ]
                purchases[name] = try? JSONDecoder().decode(ImportedPurchase.self, from: JSONSerialization.data(withJSONObject: data))
            }
        }
        if ProcessInfo.processInfo.arguments.contains("--purchase-fixture-seeded") {
            let json = """
            {"id":"fixture-seed","connection_id":"fixture-receipts","merchant":"Fixture Cafe","description":"Synthetic dinner receipt","amount_minor":2200,"currency_code":"USD","date":"2026-11-17","pending":false,"removed":false,"review_status":"new","revision":1,"updated_at":1,"source_kind":"receipt","items":[{"id":"dinner","name":"Dinner","amount_minor":2000}],"tax_minor":200,"tip_minor":0,"discount_minor":0}
            """
            if let source = try? JSONDecoder().decode(ImportedPurchase.self, from: Data(json.utf8)) {
                purchases[source.id] = source
            }
        }
    }

    func fetchInbox(expectedAccountID: String) async throws -> PurchaseInboxSnapshot {
        // Show the test-bank disclosure without ever opening a real browser or claiming a link succeeded.
        let preview = ProcessInfo.processInfo.arguments.contains("--purchase-bank-sandbox-preview")
        return PurchaseInboxSnapshot(connections: connections, purchases: purchases.values.sorted {
            ($0.date, $0.id) > ($1.date, $1.id)
        }, bank_configured: preview, bank_environment: preview ? "sandbox" : nil)
    }

    func createReceipt(input: ReceiptPurchaseInput, expectedAccountID: String) async throws -> ImportedPurchase {
        if let existing = purchases[input.requestID] { return existing }
        let value: [String: Any] = [
            "id": input.requestID, "connection_id": "fixture-receipts", "merchant": input.merchant,
            "description": input.merchant, "amount_minor": input.amountMinor, "currency_code": "USD",
            "date": input.date, "pending": false, "removed": false, "review_status": "new",
            "revision": 1, "updated_at": 1, "source_kind": "receipt", "receipt_text": input.receiptText,
            "items": input.items.map { ["id": $0.id, "name": $0.name, "amount_minor": $0.amountMinor] as [String: Any] },
            "tax_minor": input.taxMinor, "tip_minor": input.tipMinor, "discount_minor": input.discountMinor
        ]
        let purchase = try JSONDecoder().decode(ImportedPurchase.self, from: JSONSerialization.data(withJSONObject: value))
        purchases[purchase.id] = purchase
        return purchase
    }

    func duplicateCandidates(purchaseID: String, expectedAccountID: String) async throws -> PurchaseDuplicateCandidates {
        let data = Data("{\"purchase_revision\":1,\"candidates\":[],\"has_more\":false}".utf8)
        return try JSONDecoder().decode(PurchaseDuplicateCandidates.self, from: data)
    }

    func createHostedLink(expectedAccountID: String, connectionID: String?) async throws -> URL { throw unavailable }
    func refresh(expectedAccountID: String) async throws {}
    func disconnect(connectionID: String, expectedAccountID: String) async throws {
        connections.removeAll { $0.id == connectionID }
    }
    func dismiss(purchaseID: String, expectedAccountID: String) async throws { purchases.removeValue(forKey: purchaseID) }
    private var unavailable: PurchaseFlowError { .actionable("The demo uses sample purchases. Bank linking is off.") }

    func saveExpense(_ expense: Expense, participants: [ExpenseParticipant], expectedAccountId: String,
                     purchaseSources: [PurchaseSourceReference]) async throws -> SavedExpenseResult {
        if let prior = expenses[expense.id] { return SavedExpenseResult(expense: prior, group: nil) }
        if purchaseSources.isEmpty {
            // Ordinary Add Expense uses this same service without touching the sample inbox.
            try await upsertExpense(expense, participants: participants)
            return SavedExpenseResult(expense: expense, group: nil)
        }
        var updated = purchases
        var cents = 0.0
        for ref in purchaseSources {
            guard let source = updated[ref.id], source.revision == ref.revision, source.canDraft else {
                throw PurchaseFlowError.actionable("Refresh these sample purchases before saving.")
            }
            cents += source.amount_minor
            let encoded = try JSONEncoder().encode(FixtureConsumedSource(id: source.id, connection_id: source.connection_id,
                merchant: source.merchant, description: source.description, amount_minor: source.amount_minor,
                currency_code: source.currency_code, date: source.date, source_kind: source.source_kind,
                expense_id: expense.id.uuidString))
            updated[ref.id] = try JSONDecoder().decode(ImportedPurchase.self, from: encoded)
        }
        guard expense.totalAmount == cents / 100 else { throw unavailable }
        purchases = updated
        expenses[expense.id] = expense
        return SavedExpenseResult(expense: expense, group: nil)
    }
    func fetchExpenses() async throws -> [Expense] { Array(expenses.values) }
    func upsertExpense(_ expense: Expense, participants: [ExpenseParticipant]) async throws { expenses[expense.id] = expense }
    func setSettlementState(expenseId: UUID, memberIds: Set<UUID>, settled: Bool) async throws -> Expense { throw unavailable }
    func upsertDebugExpense(_ expense: Expense, participants: [ExpenseParticipant]) async throws {}
    func deleteExpense(_ id: UUID) async throws { expenses.removeValue(forKey: id) }
    func deleteDebugExpenses() async throws {}
    func clearLegacyMockExpenses() async throws {}
}

private struct FixtureConsumedSource: Encodable {
    let id: String
    let connection_id: String
    let merchant: String
    let description: String
    let amount_minor: Double
    let currency_code: String
    let date: String
    let source_kind: String?
    let expense_id: String
    let pending = false
    let removed = false
    let review_status = "converted"
    let revision = 2
    let updated_at = 2
}
#endif
