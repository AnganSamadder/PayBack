import XCTest
@testable import PayBack

@MainActor
final class PurchaseInboxStateTests: XCTestCase {
    private func makeStore(service: any PurchaseCloudService,
                           expenses: any ExpenseCloudService = NoopExpenseCloudService()) -> AppStore {
        let store = AppStore(persistence: MockPersistenceService(), accountService: MockAccountService(),
            purchaseCloudService: service, expenseCloudService: expenses,
            groupCloudService: NoopGroupCloudService(), linkRequestService: MockLinkRequestServiceForAppStore(),
            inviteLinkService: MockInviteLinkServiceForTests(), emailAuthService: MockEmailAuthService(), skipClerkInit: true)
        store.session = UserSession(account: UserAccount(id: "A", email: "a@example.test", displayName: "A"))
        return store
    }

    private func receiptInput() throws -> ReceiptPurchaseInput {
        try ReceiptPurchaseInput(merchant: "Cafe", date: "2026-11-17", amountMinor: 100,
            items: [ReceiptPurchaseItem(id: "item", name: "Coffee", amountMinor: 100)])
    }

    func testFractionalCentsShowTheBankAmountAndNeverOfferASplit() throws {
        let data = Data("""
        {"id":"subcent","connection_id":"bank","merchant":"Sample","description":"Purchase",
         "currency_code":"USD","date":"2026-12-13","amount_minor":0,"unrounded_amount":"12.345",
         "pending":false,"removed":false,"review_status":"new","revision":1,"updated_at":1}
        """.utf8)
        let purchase = try JSONDecoder().decode(ImportedPurchase.self, from: data)
        XCTAssertFalse(purchase.canDraft)
        XCTAssertEqual(purchase.unrounded_amount, "12.345")
        XCTAssertEqual(purchase.unavailableReason, "Only whole cents can be split.")
    }

    func testBankLinkingNeedsAnExplicitEnvironmentAndShowsTestModeOnlyInSandbox() throws {
        let payload = #"{"connections":[],"purchases":[],"has_more":false,"bank_configured":true,"bank_environment":"sandbox"}"#
        let inbox = try JSONDecoder().decode(PurchaseInboxSnapshot.self, from: Data(payload.utf8))
        XCTAssertTrue(inbox.canLinkBank)
        XCTAssertTrue(inbox.isBankSandbox)
        let live = PurchaseInboxSnapshot(connections: [], purchases: [], bank_configured: true, bank_environment: "production")
        XCTAssertTrue(live.canLinkBank)
        XCTAssertFalse(live.isBankSandbox)
        XCTAssertFalse(PurchaseInboxSnapshot.empty.canLinkBank)
        for environment in [nil, "unknown"] {
            XCTAssertFalse(PurchaseInboxSnapshot(connections: [], purchases: [], bank_configured: true,
                                                 bank_environment: environment).canLinkBank)
        }
    }

    func testAccountShortcutKeepsTheTestWarningWithoutHidingARequiredReconnect() {
        let active = PurchaseConnection(id: "one", institution_name: "Cafe Bank", status: "active", last_synced_at: 1)
        let expired = PurchaseConnection(id: "two", institution_name: "Bank B", status: "reauth_required", last_synced_at: 2)
        func subtitle(_ connections: [PurchaseConnection], in environment: String?) -> String {
            PurchaseInboxSnapshot(connections: connections, purchases: [], bank_configured: environment != nil,
                                  bank_environment: environment).bankAccountsSubtitle
        }
        XCTAssertEqual(subtitle([], in: "sandbox"), "Plaid Sandbox · Test accounts only")
        XCTAssertEqual(subtitle([active, expired], in: "sandbox"), "Plaid Sandbox · Reconnect a test account")
        XCTAssertEqual(subtitle([active, expired], in: "production"), "Reconnect to resume imports")
        XCTAssertEqual(subtitle([active], in: "production"), "Cafe Bank")
        XCTAssertEqual(subtitle([expired], in: nil), "Linking unavailable")
        let stopped = PurchaseConnection(id: "old", institution_name: "Old Bank", status: "disconnected", last_synced_at: 1)
        let mixed = PurchaseInboxSnapshot(connections: [expired, stopped], purchases: [],
                                          bank_configured: true, bank_environment: "sandbox")
        XCTAssertTrue(mixed.inactiveBankReason(for: expired.id).contains("Reconnect"))
        XCTAssertTrue(mixed.inactiveBankReason(for: stopped.id).contains("disconnected"))
        XCTAssertFalse(PurchaseInboxSnapshot.empty.inactiveBankReason(for: expired.id).contains("Reconnect"))
    }

    func testReturnFromBrowserDistinguishesACancelledLinkFromANewBankAndARepair() {
        let first = PurchaseConnection(id: "one", institution_name: "A", status: "active", last_synced_at: nil)
        let expired = PurchaseConnection(id: "two", institution_name: "B", status: "reauth_required", last_synced_at: 1)
        let repaired = PurchaseConnection(id: "two", institution_name: "B", status: "active", last_synced_at: 2)
        let before = PurchaseInboxSnapshot(connections: [first, expired], purchases: [])
        let after = PurchaseInboxSnapshot(connections: [first, repaired], purchases: [])
        var initial = PurchaseBankLink(previous: [first], reconnecting: nil)
        initial.update(from: before)
        XCTAssertTrue(initial.message.contains("No new account"))
        XCTAssertEqual(initial.state, .waiting)
        initial.update(from: after)
        XCTAssertEqual(initial.state, .connected)
        XCTAssertTrue(initial.message.contains("B connected"))

        var repair = PurchaseBankLink(previous: before.connections, reconnecting: expired.id)
        repair.update(from: before)
        XCTAssertEqual(repair.state, .waiting)
        XCTAssertTrue(repair.message.contains("hasn’t finished"))
        repair.update(from: after)
        XCTAssertEqual(repair.state, .connected)
        XCTAssertTrue(repair.message.contains("B reconnected"))
    }

    func testSwitchingAwayAndBackCannotConfirmTheWrongBankOrKeepWaitingAfterExpiry() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let expired = PurchaseConnection(id: "one", institution_name: "A", status: "reauth_required", last_synced_at: 1)
        let other = PurchaseConnection(id: "two", institution_name: "B", status: "active", last_synced_at: 2)
        let snapshot = PurchaseInboxSnapshot(connections: [expired, other], purchases: [],
                                             bank_configured: true, bank_environment: "sandbox")
        XCTAssertTrue(snapshot.requiresBankSignIn)
        var repair = PurchaseBankLink(previous: [expired], reconnecting: expired.id, now: now)
        repair.update(from: snapshot, now: now.addingTimeInterval(30))
        XCTAssertEqual(repair.state, .waiting)
        repair.update(from: snapshot, now: now.addingTimeInterval(1800))
        XCTAssertEqual(repair.state, .expired)
        XCTAssertTrue(repair.message.contains("expired"))

        var initial = PurchaseBankLink(previous: [other], reconnecting: nil, now: now)
        initial.update(from: snapshot, now: now)
        XCTAssertEqual(initial.state, .waiting)
        initial.update(from: snapshot, now: now.addingTimeInterval(1900))
        XCTAssertEqual(initial.state, .expired)
        initial.update(from: PurchaseInboxSnapshot(connections: [
            PurchaseConnection(id: "three", institution_name: "C", status: "active", last_synced_at: 4)
        ], purchases: []), now: now.addingTimeInterval(2100))
        XCTAssertEqual(initial.state, .expired)
    }

    func testBankAccessEndingDuringRepairStopsTheBrowserPrompt() throws {
        let original = PurchaseConnection(id: "bank", institution_name: "Test Bank", status: "reauth_required", last_synced_at: 1)
        let ended = try JSONDecoder().decode(PurchaseInboxSnapshot.self, from: Data(
            #"{"connections":[{"id":"bank","institution_name":"Test Bank","status":"disconnected","disconnect_reason":"revoked"}],"purchases":[],"has_more":false,"bank_configured":true,"bank_environment":"sandbox"}"#.utf8))
        var attempt = PurchaseBankLink(previous: [original], reconnecting: original.id)
        attempt.update(from: ended)
        XCTAssertNotEqual(attempt.state, .waiting)
        XCTAssertNotEqual(attempt.state, .connected)
        XCTAssertTrue(attempt.message.contains("ended"))
        XCTAssertFalse(attempt.message.contains("Reconnect"))
        XCTAssertFalse(ended.requiresBankSignIn)
        attempt.update(from: PurchaseInboxSnapshot(connections: [original], purchases: []))
        XCTAssertTrue(attempt.message.contains("ended"))
    }

    func testUnsupportedFirstBankSuggestsADifferentAccountWithoutBlockingLaterAttempts() throws {
        let rejected = try JSONDecoder().decode(PurchaseInboxSnapshot.self, from: Data(
            #"{"connections":[{"id":"no","institution_name":"Test Bank","status":"disconnected","disconnect_reason":"unsupported","revocation_pending":true}],"purchases":[],"has_more":false,"bank_configured":true,"bank_environment":"sandbox"}"#.utf8))
        var attempt = PurchaseBankLink(previous: [], reconnecting: nil)
        attempt.update(from: rejected)
        XCTAssertNotEqual(attempt.state, .waiting)
        XCTAssertNotEqual(attempt.state, .connected)
        XCTAssertTrue(attempt.message.contains("another"))
        XCTAssertTrue(attempt.message.contains("credit card"))
        XCTAssertTrue(try XCTUnwrap(rejected.connections.first).revocation_pending == true)
        var next = PurchaseBankLink(previous: rejected.connections, reconnecting: nil)
        next.update(from: rejected)
        XCTAssertEqual(next.state, .waiting)
        let active = PurchaseConnection(id: "new", institution_name: "New Bank", status: "active", last_synced_at: 3)
        next.update(from: PurchaseInboxSnapshot(connections: rejected.connections + [active], purchases: []))
        XCTAssertEqual(next.state, .connected)
        XCTAssertTrue(next.message.contains("New Bank connected"))
    }

    func testMismatchedBankConsentStopsLinkWithoutAskingForAnotherSignIn() throws {
        let rejected = try JSONDecoder().decode(PurchaseInboxSnapshot.self, from: Data(
            #"{"connections":[{"id":"bank","institution_name":"Test Bank","status":"disconnected","disconnect_reason":"consent","revocation_pending":true}],"purchases":[],"has_more":false,"bank_configured":true,"bank_environment":"production"}"#.utf8))
        let bank = try XCTUnwrap(rejected.connections.first)
        XCTAssertEqual(bank.disconnectedTitle, "Bank permissions don’t match")
        for id in [nil, "bank"] as [String?] {
            var attempt = PurchaseBankLink(previous: [], reconnecting: id)
            attempt.update(from: rejected)
            XCTAssertEqual(attempt.state, .ended)
            XCTAssertTrue(attempt.message.contains("permissions"))
            XCTAssertTrue(attempt.message.contains("support"))
            XCTAssertFalse(attempt.message.contains("sign in"))
        }
    }

    func testDisconnectFailureReadsBackWhetherImportsHaveAlreadyStopped() async throws {
        let service = ReceiptStatePurchaseService(removalPending: true)
        let store = makeStore(service: service)
        try await store.disconnectPurchaseConnection("bank")
        let bank = try XCTUnwrap(store.purchaseInbox.connections.first)
        XCTAssertEqual(bank.status, "disconnected")
        XCTAssertEqual(bank.revocation_pending, true)
        XCTAssertNil(store.purchaseInboxError)
    }

    func testDisconnectFailureIsNotSilencedForAnUnconfirmedRemoval() async {
        let store = makeStore(service: ReceiptStatePurchaseService(removalPending: false))
        do {
            try await store.disconnectPurchaseConnection("bank")
            XCTFail("A failure without a confirmed disconnect must be surfaced")
        } catch {
            XCTAssertEqual(error.localizedDescription, "Unable to remove bank.")
        }
    }

    func testSwitchDuringDisconnectReadbackDoesNotPublishThePreviousAccountsBank() async {
        let started = expectation(description: "reading back bank removal")
        let service = SuspendedPurchaseService { _ in started.fulfill() }
        let store = makeStore(service: service)
        let task = Task { try await store.disconnectPurchaseConnection("bank") }
        await fulfillment(of: [started], timeout: 2)
        store.session = UserSession(account: UserAccount(id: "B", email: "b@example.test", displayName: "B"))
        store.resetPurchaseInbox()
        await service.finish(0, name: "Bank A")
        do {
            try await task.value
            XCTFail("An old removal must not be confirmed in a new account.")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(store.purchaseInbox, .empty)
        XCTAssertNil(store.purchaseInboxError)
    }

    func testReceiptSuccessRefreshesPrivateInboxWithoutPublishingDebt() async throws {
        let service = ReceiptStatePurchaseService()
        let store = makeStore(service: service)
        let purchase = try await store.importReceipt(receiptInput())
        XCTAssertEqual(purchase.id, "receipt")
        XCTAssertEqual(store.purchaseInbox.purchases.map(\.id), ["receipt"])
        XCTAssertTrue(store.expenses.isEmpty)
        XCTAssertTrue(store.groups.isEmpty)
        let actors = await service.recordedActors()
        XCTAssertEqual(actors, ["A", "A"])
    }

    func testReceiptCompletionAfterAccountSwitchIsCancelledBeforeFetch() async throws {
        let started = expectation(description: "receipt suspended")
        let service = ReceiptStatePurchaseService(suspendReceipt: true, onCreate: { started.fulfill() })
        let store = makeStore(service: service)
        let input = try receiptInput()
        let task = Task { try await store.importReceipt(input) }
        await fulfillment(of: [started], timeout: 2)
        store.session = UserSession(account: UserAccount(id: "B", email: "b@example.test", displayName: "B"))
        store.resetPurchaseInbox()
        try await service.finishReceipt()
        do { _ = try await task.value; XCTFail("Stale receipt must not be returned") }
        catch is CancellationError {}
        XCTAssertTrue(store.purchaseInbox.purchases.isEmpty)
        let actors = await service.recordedActors()
        XCTAssertEqual(actors, ["A"])
    }

    func testReceiptFailureAfterClearBoundaryIsCancelled() async throws {
        let started = expectation(description: "receipt suspended")
        let service = ReceiptStatePurchaseService(suspendReceipt: true, onCreate: { started.fulfill() })
        let store = makeStore(service: service)
        let input = try receiptInput()
        let task = Task { try await store.importReceipt(input) }
        await fulfillment(of: [started], timeout: 2)
        store.resetPurchaseInbox()
        await service.failReceipt()
        do { _ = try await task.value; XCTFail("Stale error must be suppressed") }
        catch is CancellationError {}
        XCTAssertNil(store.purchaseInboxError)
    }

    func testPartialRefreshStillFetchesHealthyPurchasesAndShowsWarning() async {
        let service = ReceiptStatePurchaseService(refreshFails: true)
        let store = makeStore(service: service)
        await store.loadPurchaseInbox(refresh: true)
        XCTAssertEqual(store.purchaseInbox.purchases.map(\.id), ["receipt"])
        XCTAssertEqual(store.purchaseInboxError, "One bank needs you to reconnect.")
        XCTAssertFalse(store.isLoadingPurchases)
    }

    func testPagingPreservesFirstPageAndDeduplicatesOverlap() async {
        let service = ReceiptStatePurchaseService(paged: true)
        let store = makeStore(service: service)
        await store.loadPurchaseInbox()
        XCTAssertTrue(store.purchaseInbox.has_more)
        await store.loadMorePurchaseInbox()
        XCTAssertEqual(store.purchaseInbox.purchases.map(\.id), ["receipt", "older"])
        XCTAssertFalse(store.purchaseInbox.has_more)
        XCTAssertNil(store.purchaseInbox.next_cursor)
    }

    func testDuplicateCandidatesRejectChangedSourceRevision() async throws {
        let service = ReceiptStatePurchaseService()
        let store = makeStore(service: service)
        do {
            _ = try await store.purchaseDuplicateCandidates(for: receiptStatePurchase())
            XCTFail("Candidate review must use the displayed source revision")
        } catch let error as PurchaseFlowError {
            XCTAssertEqual(error.localizedDescription, "This purchase changed. Refresh before reviewing duplicates.")
        }
    }

    func testOldAccountResponseCannotPublish() async {
        let started = expectation(description: "inbox suspended")
        let service = SuspendedPurchaseService(onFetch: { _ in started.fulfill() })
        let store = makeStore(service: service)
        let task = Task { await store.loadPurchaseInbox() }
        await fulfillment(of: [started], timeout: 2)
        store.session = UserSession(account: UserAccount(id: "B", email: "b@example.test", displayName: "B"))
        store.resetPurchaseInbox()
        await service.finish(0, name: "Private bank A")
        await task.value
        XCTAssertTrue(store.purchaseInbox.connections.isEmpty)
        XCTAssertNil(store.purchaseInboxError)
        XCTAssertFalse(store.isLoadingPurchases)
    }

    func testFailureFromOldAccountCannotPublish() async {
        let started = expectation(description: "inbox suspended")
        let service = SuspendedPurchaseService(onFetch: { _ in started.fulfill() })
        let store = makeStore(service: service)
        let task = Task { await store.loadPurchaseInbox() }
        await fulfillment(of: [started], timeout: 2)
        store.session = UserSession(account: UserAccount(id: "B", email: "b@example.test", displayName: "B"))
        store.resetPurchaseInbox()
        await service.fail(0)
        await task.value
        XCTAssertNil(store.purchaseInboxError)
        XCTAssertFalse(store.isLoadingPurchases)
    }

    func testImportedExpenseCannotUseOfflineSaveFallback() async {
        let store = makeStore(service: UnavailablePurchaseCloudService())
        store.session = nil
        let me = store.currentUser
        let group = SpendingGroup(name: "Draft", members: [me], isDirect: true)
        let expense = Expense(groupId: group.id, description: "Purchase", date: Date(), totalAmount: 10,
            paidByMemberId: me.id, involvedMemberIds: [me.id], splits: [ExpenseSplit(memberId: me.id, amount: 10)], currencyCode: "USD")
        do {
            try await store.addExpenseAndSync(expense, directExpenseLedger: group, purchaseSources: [.init(id: "purchase", revision: 1)])
            XCTFail("Imported purchases require an authenticated transaction")
        } catch {}
        XCTAssertTrue(store.expenses.isEmpty)
        XCTAssertTrue(store.groups.isEmpty)
    }

    func testConfirmedLinkedFriendAllocationMapsToAuthoringIdentity() throws {
        let canonicalID = UUID()
        let localID = UUID()
        let service = UnavailablePurchaseCloudService()
        let store = makeStore(service: service)
        store.friends = [AccountFriend(memberId: localID, name: "Alex", hasLinkedAccount: true,
            linkedAccountId: "friend-account", linkedMemberId: canonicalID)]
        let friend = GroupMember(id: localID, name: "Alex", accountFriendMemberId: localID)
        let group = store.directExpenseTarget(for: friend)
        let purchase = try JSONDecoder().decode(ImportedPurchase.self, from: Data("""
        {"id":"p1","connection_id":"c1","merchant":"Dinner","description":"Dinner","amount_minor":3000,"currency_code":"USD","date":"2026-11-17","pending":false,"removed":false,"review_status":"new","revision":1,"updated_at":1}
        """.utf8))
        let draft = try PurchaseBill([purchase]).draft(.amounts(fixed: [localID: 3000], remainder: []), group: group,
                                                   payerID: store.currentUser.id, roundingIDs: store.purchaseRoundingIDs(for: group))
        XCTAssertEqual(draft.roundingIDs[localID], canonicalID)
        XCTAssertEqual(draft.amounts[localID], 30)
        XCTAssertEqual(draft.amounts[store.currentUser.id], 0)
        XCTAssertTrue(store.groups.isEmpty)
        XCTAssertTrue(store.expenses.isEmpty)
    }

    func testLocalItemRoundingUsesCanonicalIDsForLinkedFriend() throws {
        let me = UUID(uuidString: "80000000-0000-4000-8000-000000000001")!
        let local = UUID(uuidString: "10000000-0000-4000-8000-000000000002")!
        let canonical = UUID(uuidString: "F0000000-0000-4000-8000-000000000003")!
        let purchase = try JSONDecoder().decode(ImportedPurchase.self, from: Data("""
        {"id":"receipt","connection_id":"manual","merchant":"Bakery","description":"Bakery","amount_minor":1001,"currency_code":"USD","date":"2026-12-12","pending":false,"removed":false,"review_status":"new","revision":4,"updated_at":1,"source_kind":"receipt","items":[{"id":"pie","name":"Pie","amount_minor":1001}]}
        """.utf8))
        let store = makeStore(service: UnavailablePurchaseCloudService())
        store.currentUser = GroupMember(id: me, name: "You", isCurrentUser: true)
        store.friends = [AccountFriend(memberId: local, name: "Alex", hasLinkedAccount: true,
            linkedAccountId: "friend-account", linkedMemberId: canonical, status: "accepted")]
        let group = store.directExpenseTarget(for: GroupMember(id: local, name: "Alex", accountFriendMemberId: local))
        let draft = try PurchaseBill([purchase]).draft(.items(["pie": [me, local]]), group: group,
                                                   payerID: me, roundingIDs: store.purchaseRoundingIDs(for: group))
        XCTAssertEqual(draft.amounts, [me: 5.01, local: 5.00])
        XCTAssertEqual(draft.interpretation, .items(["pie": [me, local]]))
        XCTAssertEqual(draft.itemSubtotals, [me: 501, local: 500])
        XCTAssertTrue(store.expenses.isEmpty)
        XCTAssertTrue(store.groups.isEmpty)
    }

    func testRemovedFriendCannotReceiveAReviewedPurchase() {
        let store = makeStore(service: UnavailablePurchaseCloudService())
        let friend = GroupMember(name: "Maya")
        store.friends = [AccountFriend(memberId: friend.id, name: friend.name, hasLinkedAccount: false,
                                      status: "manual", linkState: "unlinked")]
        let group = store.directExpenseTarget(for: friend)
        XCTAssertTrue(store.purchaseAudienceIsCurrent(group))
        store.friends = []
        XCTAssertFalse(store.purchaseAudienceIsCurrent(group))
    }

    func testOrdinarySelectionOnlyAcceptsCurrentConfirmedFriendsWithoutCreatingAGroup() {
        let store = makeStore(service: UnavailablePurchaseCloudService())
        let others = [GroupMember(name: "Alex"), GroupMember(name: "Maya")]
        store.friends = others.map {
            AccountFriend(memberId: $0.id, name: $0.name, hasLinkedAccount: false, status: "manual", linkState: "unlinked")
        }
        let draft = store.groupedIndividualDraftGroup(with: others)
        XCTAssertTrue(store.purchaseAudienceIsCurrent(draft, individuallySelected: true))
        XCTAssertFalse(store.purchaseAudienceIsCurrent(draft))
        store.friends.removeLast()
        XCTAssertFalse(store.purchaseAudienceIsCurrent(draft, individuallySelected: true))
        XCTAssertTrue(store.groups.isEmpty)
        XCTAssertTrue(store.expenses.isEmpty)
    }

    func testFriendPaidRideUsesOrdinarySaveWithNoBankNoPromptAndNoLedgerDuringReview() async throws {
        let cloud = MockExpenseCloudServiceForAppStore()
        let store = makeStore(service: UnavailablePurchaseCloudService(), expenses: cloud)
        let me = store.currentUser.id
        let alex = GroupMember(name: "Alex")
        store.friends = [AccountFriend(memberId: alex.id, name: alex.name, hasLinkedAccount: false,
                                      status: "manual", linkState: "unlinked")]
        let ledger = store.directExpenseTarget(for: alex)
        let people = ledger.members.map { PurchaseSplitRequest.Person(id: $0.id, name: $0.name, isMe: $0.id == me) }
        let context = try ExpenseSplitContext(total: 43.87, payerID: alex.id, people: people, kind: .direct)
        let request = context.request("I owe Alex $17.30")
        let (plan, method) = try await PurchaseAssistant.interpret(request)
        let review = try context.review(plan, method: method)
        XCTAssertEqual(review.balanceDescription, "You owe Alex $17.30")
        let iPaid = try context.changingPayer(to: me).review(plan, method: method)
        XCTAssertEqual(iPaid.balanceDescription, "You get back $26.57")
        XCTAssertTrue(store.groups.isEmpty)
        XCTAssertTrue(store.expenses.isEmpty)
        let calls = await cloud.currentUpsertInvocationCount()
        XCTAssertEqual(calls, 0)

        let expense = Expense(groupId: ledger.id, description: "Cab", totalAmount: 43.87,
            paidByMemberId: review.context.payerID, involvedMemberIds: ledger.members.map(\.id),
            splits: try ledger.members.map { ExpenseSplit(memberId: $0.id, amount: try XCTUnwrap(review.amounts[$0.id])) },
            contextKind: .direct, participantNames: Dictionary(uniqueKeysWithValues: people.map { ($0.id, $0.name) }),
            currencyCode: "USD")
        try await store.addExpenseAndSync(expense, directExpenseLedger: ledger)
        let sources = await cloud.savedPurchaseSources
        let saved = try await cloud.fetchExpenses()
        XCTAssertEqual(sources.count, 1)
        XCTAssertTrue(try XCTUnwrap(sources.first).isEmpty)
        XCTAssertEqual(saved.count, 1)
        let record = try XCTUnwrap(saved.first)
        XCTAssertEqual(record.paidByMemberId, alex.id)
        XCTAssertEqual(record.splits.first { $0.memberId == me }?.amount, 17.30)
        XCTAssertEqual(record.splits.first { $0.memberId == alex.id }?.amount, 26.57)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(record), as: UTF8.self).contains(request.instruction))
        XCTAssertEqual(store.groups.map(\.id), [ledger.id])
        XCTAssertEqual(store.expenses.map(\.id), [record.id])
        XCTAssertTrue(store.purchaseInbox.purchases.isEmpty)
    }

    func testLatestOverlappingRefreshWins() async {
        let first = expectation(description: "first fetch")
        let second = expectation(description: "second fetch")
        let service = SuspendedPurchaseService(onFetch: { count in
            if count == 0 { first.fulfill() } else { second.fulfill() }
        })
        let store = makeStore(service: service)
        let old = Task { await store.loadPurchaseInbox() }
        await fulfillment(of: [first], timeout: 2)
        let latest = Task { await store.loadPurchaseInbox() }
        await fulfillment(of: [second], timeout: 2)
        await service.finish(1, name: "Current bank")
        await latest.value
        await service.finish(0, name: "Stale bank")
        await old.value
        XCTAssertEqual(store.purchaseInbox.connections.first?.institution_name, "Current bank")
        XCTAssertFalse(store.isLoadingPurchases)
    }

    func testClearBoundaryDiscardsInflightInbox() async {
        let started = expectation(description: "fetch suspended")
        let service = SuspendedPurchaseService(onFetch: { _ in started.fulfill() })
        let store = makeStore(service: service)
        let task = Task { await store.loadPurchaseInbox() }
        await fulfillment(of: [started], timeout: 2)
        store.resetPurchaseInbox()
        await service.finish(0, name: "Cleared bank")
        await task.value
        XCTAssertTrue(store.purchaseInbox.connections.isEmpty)
    }
}

private actor SuspendedPurchaseService: PurchaseCloudService {
    private var fetches: [CheckedContinuation<PurchaseInboxSnapshot, Error>] = []
    private let onFetch: @Sendable (Int) -> Void
    init(onFetch: @escaping @Sendable (Int) -> Void) { self.onFetch = onFetch }
    func fetchInbox(expectedAccountID: String) async throws -> PurchaseInboxSnapshot {
        try await withCheckedThrowingContinuation { continuation in
            fetches.append(continuation)
            onFetch(fetches.count - 1)
        }
    }
    func finish(_ index: Int, name: String) {
        fetches[index].resume(returning: PurchaseInboxSnapshot(connections: [
            PurchaseConnection(id: "bank", institution_name: name, status: "active", last_synced_at: nil)
        ], purchases: []))
    }
    func fail(_ index: Int) { fetches[index].resume(throwing: PurchaseFlowError.actionable("Private stale failure")) }
    func createHostedLink(expectedAccountID: String, connectionID: String?) async throws -> URL { throw CancellationError() }
    func refresh(expectedAccountID: String) async throws {}
    func disconnect(connectionID: String, expectedAccountID: String) async throws {}
    func dismiss(purchaseID: String, expectedAccountID: String) async throws {}
}

private func receiptStatePurchase(id: String = "receipt") throws -> ImportedPurchase {
    try JSONDecoder().decode(ImportedPurchase.self, from: Data("""
    {"id":"\(id)","connection_id":"manual","merchant":"Cafe","description":"Cafe","amount_minor":100,"currency_code":"USD","date":"2026-11-17","pending":false,"removed":false,"review_status":"new","revision":1,"updated_at":1,"source_kind":"receipt"}
    """.utf8))
}

private actor ReceiptStatePurchaseService: PurchaseCloudService {
    private let suspendReceipt: Bool
    private let refreshFails: Bool
    private let removalPending: Bool?
    private let paged: Bool
    private let onCreate: @Sendable () -> Void
    private var receiptContinuation: CheckedContinuation<ImportedPurchase, Error>?
    private var actors: [String] = []
    init(suspendReceipt: Bool = false, refreshFails: Bool = false, paged: Bool = false, removalPending: Bool? = nil,
         onCreate: @escaping @Sendable () -> Void = {}) {
        self.suspendReceipt = suspendReceipt
        self.refreshFails = refreshFails
        self.removalPending = removalPending
        self.paged = paged
        self.onCreate = onCreate
    }
    func recordedActors() -> [String] { actors }
    func createReceipt(input: ReceiptPurchaseInput, expectedAccountID: String) async throws -> ImportedPurchase {
        actors.append(expectedAccountID)
        if suspendReceipt {
            return try await withCheckedThrowingContinuation { continuation in
                receiptContinuation = continuation
                onCreate()
            }
        }
        return try receiptStatePurchase()
    }
    func finishReceipt() throws { receiptContinuation?.resume(returning: try receiptStatePurchase()); receiptContinuation = nil }
    func failReceipt() { receiptContinuation?.resume(throwing: PurchaseFlowError.actionable("Private stale error")); receiptContinuation = nil }
    func fetchInbox(expectedAccountID: String) async throws -> PurchaseInboxSnapshot {
        actors.append(expectedAccountID)
        if removalPending == true {
            let payload = #"{"connections":[{"id":"bank","institution_name":"Demo","status":"disconnected","revocation_pending":true}],"purchases":[],"has_more":false}"#
            return try JSONDecoder().decode(PurchaseInboxSnapshot.self, from: Data(payload.utf8))
        }
        return PurchaseInboxSnapshot(connections: [], purchases: [try receiptStatePurchase()], has_more: paged,
            next_cursor: paged ? "next" : nil)
    }
    func fetchInbox(expectedAccountID: String, cursor: String?) async throws -> PurchaseInboxSnapshot {
        if cursor == nil { return try await fetchInbox(expectedAccountID: expectedAccountID) }
        return PurchaseInboxSnapshot(connections: [], purchases: [try receiptStatePurchase(), try receiptStatePurchase(id: "older")])
    }
    func refresh(expectedAccountID: String) async throws {
        if refreshFails { throw PurchaseFlowError.actionable("One bank needs you to reconnect.") }
    }
    func duplicateCandidates(purchaseID: String, expectedAccountID: String) async throws -> PurchaseDuplicateCandidates {
        PurchaseDuplicateCandidates(purchase_revision: 2, candidates: [], has_more: false)
    }
    func createHostedLink(expectedAccountID: String, connectionID: String?) async throws -> URL { throw CancellationError() }
    func disconnect(connectionID: String, expectedAccountID: String) async throws {
        if removalPending != nil { throw PurchaseFlowError.actionable("Unable to remove bank.") }
    }
    func dismiss(purchaseID: String, expectedAccountID: String) async throws {}
}
