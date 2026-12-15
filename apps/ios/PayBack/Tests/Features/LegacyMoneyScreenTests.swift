import XCTest
import SwiftUI
import Vision
@testable import PayBack

/// Render real screens with older records alongside the current save format.
@MainActor
final class LegacyMoneyScreenTests: XCTestCase {
    private func makeStore() -> AppStore {
        AppStore(
            persistence: MockPersistenceService(), accountService: MockAccountServiceForAppStore(),
            expenseCloudService: MockExpenseCloudServiceForAppStore(), groupCloudService: MockGroupCloudServiceForAppStore(),
            linkRequestService: MockLinkRequestServiceForAppStore(), inviteLinkService: MockInviteLinkServiceForTests(),
            skipClerkInit: true
        )
    }

    private func makeWindow() throws -> (UIWindow, UIWindow?) {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        let previousWindow = scene.windows.first(where: \.isKeyWindow)
        previousWindow?.endEditing(true)
        return (window, previousWindow)
    }

    func testHistoryAndFriendBalanceShowPayersOutsideTheirOwnSplit() async throws {
        let store = makeStore()
        let me = store.currentUser
        let friend = GroupMember(name: "Alex")
        let ledger = SpendingGroup(name: "Alex", members: [me, friend], isDirect: true)
        store.groups = [ledger]
        store.friends = [AccountFriend(memberId: friend.id, name: friend.name, status: "manual")]
        // The older record omits the payer. A new record includes the payer with a zero share.
        let coffee = try XCTUnwrap(AddExpenseFlowLogic.saveSelection(
            group: ledger, participants: [me], splits: [ExpenseSplit(memberId: me.id, amount: 15)],
            payerId: friend.id
        ))
        store.expenses = [
            Expense(groupId: ledger.id, description: "Dinner", totalAmount: 40.88,
                    paidByMemberId: me.id, involvedMemberIds: [friend.id],
                    splits: [ExpenseSplit(memberId: friend.id, amount: 40.88)],
                    contextKind: .direct, currencyCode: "USD"),
            Expense(groupId: ledger.id, description: "Coffee", totalAmount: 15,
                    paidByMemberId: friend.id, involvedMemberIds: coffee.members.map(\.id),
                    splits: coffee.splits, contextKind: .direct, currencyCode: "USD")
        ]

        let (window, previousWindow) = try makeWindow()
        defer { window.isHidden = true; previousWindow?.makeKey() }

        let history = HistoryView(onExpenseTap: { _ in }).environmentObject(store)
        let historyText = try await render(history, in: window, name: "History with two payers")
        XCTAssertTrue(historyText.contains("Dinner"), historyText)
        XCTAssertTrue(historyText.contains("Coffee"), historyText)
        let detail = FriendDetailView(friend: friend).environmentObject(store)
        let detailText = try await render(detail, in: window, name: "Friend balance after Coffee")
        XCTAssertTrue(detailText.contains("You get"), detailText)
        XCTAssertTrue(detailText.contains("25.88"), detailText)

        // Converting the backing group does not convert earlier direct purchases.
        var trip = ledger
        trip.isDirect = false
        trip.name = "Trip"
        store.groups = [trip]
        store.expenses.append(Expense(
            groupId: trip.id, description: "Parking", totalAmount: 8, paidByMemberId: friend.id,
            involvedMemberIds: [me.id], splits: [ExpenseSplit(memberId: me.id, amount: 8)],
            contextKind: .group
        ))
        XCTAssertEqual(store.expenses(forFriend: friend).map(\.description).sorted(), ["Coffee", "Dinner"])
        let groups = GroupExpensesView(friend: friend, onExpenseTap: { _ in }).environmentObject(store)
        let groupText = try await render(groups, in: window, name: "Group history after conversion")
        XCTAssertTrue(groupText.contains("Parking"), groupText)
        XCTAssertFalse(groupText.contains("Coffee"), groupText)
        XCTAssertFalse(groupText.contains("Dinner"), groupText)

        let picker = SettleModal(group: trip).environmentObject(store)
        let pickerText = try await render(picker, in: window, name: "Unpaid shares after conversion")
        XCTAssertTrue(pickerText.contains("Coffee"), pickerText)
        XCTAssertFalse(pickerText.contains("1/2 settled"), pickerText)
    }

    func testRepaidDirectExpenseDoesNotAskPayerToCollectAgainForAnOldZeroShare() async throws {
        let store = makeStore()
        let me = store.currentUser
        let friend = GroupMember(name: "Alex")
        let ledger = SpendingGroup(name: "Alex", members: [me, friend], isDirect: true)
        store.groups = [ledger]
        // An older client left the payer's explicit $0 row open after the debtor paid.
        let expense = Expense(
            groupId: ledger.id, description: "Coffee", totalAmount: 15, paidByMemberId: me.id,
            involvedMemberIds: [me.id, friend.id],
            splits: [
                ExpenseSplit(memberId: me.id, amount: 0),
                ExpenseSplit(memberId: friend.id, amount: 15, isSettled: true)
            ],
            contextKind: .direct
        )
        store.expenses = [expense]
        let (window, previousWindow) = try makeWindow()
        defer { window.isHidden = true; previousWindow?.makeKey() }
        let view = ExpenseDetailView(expense: expense).environmentObject(store)
        let text = try await render(view, in: window, name: "Repaid direct expense")
        XCTAssertTrue(text.contains("Alex repaid"), text)
        XCTAssertFalse(text.contains("Alex owes"), text)
        XCTAssertTrue(text.contains("15.00"), text)
        XCTAssertTrue(text.contains("Expense Settled"), text)
        XCTAssertFalse(text.contains("Settle Expense"), text)
        XCTAssertTrue(text.contains("Unsettle"), text)
        XCTAssertEqual(store.expenses, [expense], "Reading the receipt must preserve the saved rows")
    }

    func testDashboardOnlyShowsTheGroupHeadingWithVisibleGroups() async throws {
        let store = makeStore()
        let alex = GroupMember(name: "Alex")
        let members = [store.currentUser, alex]
        store.groups = [SpendingGroup(name: "Alex", members: members, isDirect: true)]
        store.friends = []
        store.expenses = []

        let (window, previousWindow) = try makeWindow()
        defer { window.isHidden = true; previousWindow?.makeKey() }
        let dashboard = DashboardView().environmentObject(store)
        let directOnly = try await render(dashboard, in: window, name: "Direct ledger only")
        XCTAssertFalse(directOnly.localizedCaseInsensitiveContains("Your Groups"))
        XCTAssertTrue(directOnly.localizedCaseInsensitiveContains("Add a friend"))

        store.groups.append(SpendingGroup(name: "Weekend crew", members: members))
        let withGroup = try await render(dashboard, in: window, name: "Named group and direct ledger")
        XCTAssertTrue(withGroup.localizedCaseInsensitiveContains("Your Groups"))
        XCTAssertTrue(withGroup.localizedCaseInsensitiveContains("Weekend crew"))
        XCTAssertFalse(withGroup.localizedCaseInsensitiveContains("Alex"))
        XCTAssertTrue(withGroup.localizedCaseInsensitiveContains("Use the Add button"))
    }

    /// Ordinary model fixtures default to USD. Use the pre-currency shape to test upgrades.
    func testLegacyFriendsAndDashboardKeepCompactBalances() async throws {
        let store = makeStore()
        let friend = GroupMember(name: "Alex")
        let emptyFriend = GroupMember(name: "Chris")
        let group = SpendingGroup(name: "Weekend Trip", members: [store.currentUser, friend])
        store.groups = [group]
        store.friends = [AccountFriend(memberId: friend.id, name: friend.name, status: "manual"), AccountFriend(memberId: emptyFriend.id, name: emptyFriend.name, status: "manual")]
        store.expenses = (0..<12).map { index in
            Expense(groupId: group.id, description: "Legacy Dinner \(index)", totalAmount: 20,
                    paidByMemberId: store.currentUser.id, involvedMemberIds: [store.currentUser.id, friend.id],
                    splits: [ExpenseSplit(memberId: store.currentUser.id, amount: 10), ExpenseSplit(memberId: friend.id, amount: 10)],
                    currencyCode: nil)
        }

        let (window, previousWindow) = try makeWindow()
        defer { window.isHidden = true; previousWindow?.makeKey() }

        let friends = FriendsTabView(path: .constant([]), selectedRootTab: .constant(0)).environmentObject(store)
        let friendsText = try await render(friends, in: window, name: "Legacy Friends")
        XCTAssertTrue(friendsText.contains("Alex"))
        XCTAssertTrue(friendsText.contains("Chris"), "A second friend should remain visible without scrolling")
        XCTAssertFalse(friendsText.contains("Legacy Dinner"), "Expense descriptions must never fill friend balance labels")
        XCTAssertFalse(friendsText.lowercased().contains("currency unknown"))

        let dashboard = DashboardView().environmentObject(store)
        let dashboardText = try await render(dashboard, in: window, name: "Legacy Dashboard")
        XCTAssertTrue(dashboardText.contains("TOTAL BALANCE"))
        XCTAssertFalse(dashboardText.lowercased().contains("currency unknown"))
        XCTAssertTrue(dashboardText.contains("You are owed overall"))

        let friendText = try await render(FriendDetailView(friend: friend).environmentObject(store), in: window, name: "Legacy Friend Detail")
        XCTAssertTrue(friendText.contains("You get"))
        _ = try await render(GroupDetailView(group: group, onMemberTap: { _ in }, onExpenseTap: { _ in }).environmentObject(store), in: window, name: "Legacy Group Detail")
        let largeText = try await render(friends.dynamicTypeSize(.accessibility2), in: window, name: "Legacy Friends Large Text")
        XCTAssertFalse(largeText.lowercased().contains("currency unknown"))
        XCTAssertFalse(largeText.contains("Legacy Dinner"))

        let legacyExpenses = store.expenses
        store.expenses = [Expense(groupId: group.id, description: "One cent", totalAmount: 0.01,
                                  paidByMemberId: store.currentUser.id, involvedMemberIds: [store.currentUser.id, friend.id],
                                  splits: [ExpenseSplit(memberId: friend.id, amount: 0.01)], currencyCode: nil)]
        let centText = try await render(FriendDetailView(friend: friend).environmentObject(store), in: window, name: "Legacy One Cent")
        XCTAssertTrue(centText.contains("You get"), "A positive one-cent balance must not say You owe")
        store.expenses.append(Expense(groupId: group.id, description: "Opposite cent", totalAmount: 0.01,
                                      paidByMemberId: friend.id, involvedMemberIds: [store.currentUser.id, friend.id],
                                      splits: [ExpenseSplit(memberId: store.currentUser.id, amount: 0.01)], currencyCode: nil))
        let offsetText = try await render(FriendDetailView(friend: friend).environmentObject(store), in: window, name: "Legacy Offset Balances")
        XCTAssertTrue(offsetText.contains("Balances offset"))
        XCTAssertFalse(offsetText.contains("All Settled"))
        store.expenses = legacyExpenses

        // An opt-in manual review window uses the same in-memory fixture. It is
        // never compiled into the app or connected to a live backend.
        if let seconds = ProcessInfo.processInfo.environment["PAYBACK_SCREEN_REVIEW_SECONDS"].flatMap(Double.init), seconds > 0 {
            _ = try await render(RootView(pendingInviteToken: .constant(nil)).environmentObject(store), in: window, name: "Legacy Full App")
            try await Task.sleep(for: .seconds(min(seconds, 180)))
        }
    }

    private func render<V: View>(_ view: V, in window: UIWindow, name: String) async throws -> String {
        let host = UIHostingController(rootView: view.preferredColorScheme(.dark))
        window.rootViewController = host
        window.makeKeyAndVisible()
        try await Task.sleep(for: .milliseconds(500))
        window.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        try VNImageRequestHandler(cgImage: XCTUnwrap(image.cgImage)).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }
}
