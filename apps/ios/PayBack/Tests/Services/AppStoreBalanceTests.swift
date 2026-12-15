import XCTest
@testable import PayBack

@MainActor
final class AppStoreBalanceTests: XCTestCase {
    var sut: AppStore!
    var mockPersistence: MockPersistenceService!
    var mockAccountService: MockAccountServiceForAppStore!
    var mockExpenseCloudService: MockExpenseCloudServiceForAppStore!
    var mockGroupCloudService: MockGroupCloudServiceForAppStore!
    var mockLinkRequestService: MockLinkRequestServiceForAppStore!
    var mockInviteLinkService: MockInviteLinkServiceForTests!

    override func setUp() async throws {
        try await super.setUp()

        mockPersistence = MockPersistenceService()
        mockAccountService = MockAccountServiceForAppStore()
        mockExpenseCloudService = MockExpenseCloudServiceForAppStore()
        mockGroupCloudService = MockGroupCloudServiceForAppStore()
        mockLinkRequestService = MockLinkRequestServiceForAppStore()
        mockInviteLinkService = MockInviteLinkServiceForTests()

        sut = AppStore(
            persistence: mockPersistence,
            accountService: mockAccountService,
            expenseCloudService: mockExpenseCloudService,
            groupCloudService: mockGroupCloudService,
            linkRequestService: mockLinkRequestService,
            inviteLinkService: mockInviteLinkService,
            skipClerkInit: true
        )

        // Setup initial user not needed for sync logic tests as they use sut.currentUser dynamic ID
        // Not calling completeAuthentication avoids triggering loadRemoteData race condition
    }


    override func tearDown() async throws {
        mockPersistence.reset()
        await mockAccountService.reset()
        await mockExpenseCloudService.reset()
        await mockGroupCloudService.reset()
        await mockLinkRequestService.reset()
        await mockInviteLinkService.reset()
        sut = nil
        try await super.tearDown()
    }

    // MARK: - Net Balance (Single Group) Tests

    func testFriendPayerWithoutOwnSplitCountsAgainstExistingCredit() async throws {
        let friend = GroupMember(name: "Friend")
        let cards = Expense(
            groupId: UUID(), description: "Cards", totalAmount: 15,
            paidByMemberId: friend.id, involvedMemberIds: [sut.currentUser.id],
            splits: [ExpenseSplit(memberId: sut.currentUser.id, amount: 15)],
            contextKind: .direct, currencyCode: nil
        )
        let dinner = Expense(
            groupId: UUID(), description: "Dinner", totalAmount: 40.88,
            paidByMemberId: sut.currentUser.id, involvedMemberIds: [sut.currentUser.id, friend.id],
            splits: [ExpenseSplit(memberId: friend.id, amount: 40.88)],
            contextKind: .groupedIndividual, currencyCode: nil
        )
        // Exercise already-saved records without rewriting their selected split participants.
        let data = try JSONEncoder().encode([cards, dinner])
        sut.expenses = try JSONDecoder().decode([Expense].self, from: data)

        XCTAssertEqual(sut.netBalance(forFriend: friend), 25.88, accuracy: 0.001)
        XCTAssertEqual(Set(sut.expenses(forFriend: friend).map(\.id)), [cards.id, dinner.id])
        XCTAssertEqual(sut.overallNetBalance(), 25.88, accuracy: 0.001)
        XCTAssertEqual(sut.expenses.first?.involvedMemberIds, [sut.currentUser.id])

        try await sut.settleExpenseForCurrentUser(cards)
        XCTAssertEqual(sut.netBalance(forFriend: friend), 40.88, accuracy: 0.001)
        XCTAssertEqual(sut.expenses(forFriend: friend).count, 2)
        let settled = try XCTUnwrap(sut.expenses.first { $0.id == cards.id })
        XCTAssertTrue(settled.isSettled)
        try await sut.unsettleExpenseForCurrentUser(settled)
        XCTAssertEqual(sut.netBalance(forFriend: friend), 25.88, accuracy: 0.001)
        XCTAssertEqual(sut.expenses.first { $0.id == cards.id }, cards)
    }

    func testDirectSaveSendsBothIdentitiesAndReusesLedgerWhenPayerTakesNoShare() async throws {
        let me = GroupMember(name: "Me", isCurrentUser: true)
        let friend = GroupMember(name: "Alex")
        let account = UserAccount(id: "owner", email: "owner@example.com", displayName: me.name, linkedMemberId: me.id)
        sut.session = UserSession(account: account)
        sut.currentUser = me
        sut.friends = [AccountFriend(memberId: friend.id, name: friend.name, status: "friend")]

        for (payer, debtor, amount) in [(me, friend, 40.88), (friend, me, 15.0)] {
            let ledger = sut.directExpenseTarget(for: friend)
            let selection = try XCTUnwrap(AddExpenseFlowLogic.saveSelection(
                group: ledger, participants: [debtor],
                splits: [ExpenseSplit(memberId: debtor.id, amount: amount)], payerId: payer.id
            ))
            let expense = Expense(
                groupId: ledger.id, description: "Lunch", totalAmount: amount,
                paidByMemberId: payer.id, involvedMemberIds: selection.members.map(\.id),
                splits: selection.splits, contextKind: .direct,
                participantNames: Dictionary(uniqueKeysWithValues: selection.members.map { ($0.id, $0.name) }),
                currencyCode: "USD"
            )
            XCTAssertFalse(sut.hasSettledDebtor(in: expense))
            try await sut.addExpenseAndSync(expense, directExpenseLedger: ledger)
            let participants = await mockExpenseCloudService.participants(for: expense.id)
            XCTAssertEqual(Set(try XCTUnwrap(participants).map(\.memberId)), [me.id, friend.id])
            XCTAssertEqual(sut.groups.map(\.id), [ledger.id])
        }

        let saved = try await mockExpenseCloudService.fetchExpenses()
        XCTAssertEqual(saved.count, 2)
        XCTAssertEqual(Set(saved.map(\.groupId)).count, 1)
        XCTAssertEqual(sut.expenses(forFriend: friend).count, 2)
        XCTAssertEqual(sut.balanceByCurrency(forFriend: friend), ["USD": 25.88])
    }

    func testExplicitZeroPayerShareDoesNotLeaveARepaidExpensePartiallySettled() async throws {
        let me = sut.currentUser
        let friend = GroupMember(name: "Alex")
        sut.session = UserSession(account: UserAccount(
            id: "owner", email: "owner@example.com", displayName: me.name, linkedMemberId: me.id
        ))
        sut.friends = [AccountFriend(memberId: friend.id, name: friend.name, status: "manual")]
        let ledger = sut.directExpenseTarget(for: friend)
        // Keep both people selected and allocate 100% to me instead of deselecting the payer.
        let amounts = try ExpenseMoneyLogic.allocate(total: 15, weights: [me.id: 100, friend.id: 0])
        let splits = try ledger.members.map { member in
            ExpenseSplit(memberId: member.id, amount: try XCTUnwrap(amounts[member.id]))
        }
        let selection = try XCTUnwrap(AddExpenseFlowLogic.saveSelection(
            group: ledger, participants: ledger.members, splits: splits, payerId: friend.id
        ))
        let expense = Expense(
            groupId: ledger.id, description: "Coffee", totalAmount: 15, paidByMemberId: friend.id,
            involvedMemberIds: selection.members.map(\.id), splits: selection.splits, contextKind: .direct
        )
        try await sut.addExpenseAndSync(expense, directExpenseLedger: ledger)
        XCTAssertEqual(sut.balanceByCurrency(forFriend: friend), ["USD": -15])
        XCTAssertFalse(sut.hasSettledDebtor(in: expense))

        try await sut.settleExpenseForCurrentUser(expense)
        sut.expenses = try await mockExpenseCloudService.fetchExpenses()
        let repaid = try XCTUnwrap(sut.expenses(forFriend: friend).first)
        XCTAssertTrue(repaid.isSettled)
        XCTAssertEqual(sut.balanceByCurrency(forFriend: friend), ["USD": 0])

        try await sut.unsettleExpenseForCurrentUser(repaid)
        sut.expenses = try await mockExpenseCloudService.fetchExpenses()
        let reopened = try XCTUnwrap(sut.expenses(forFriend: friend).first)
        XCTAssertFalse(reopened.isSettled)
        XCTAssertFalse(sut.hasSettledDebtor(in: reopened))
        XCTAssertEqual(reopened.splits, selection.splits)
        XCTAssertEqual(sut.balanceByCurrency(forFriend: friend), ["USD": -15])
    }

    func testNewSplitCanSettleAllDebtsWhenPayerHadAShareOrPaidForOthers() async throws {
        let me = sut.currentUser
        let alex = GroupMember(name: "Alex")
        let maya = GroupMember(name: "Maya")
        sut.session = UserSession(account: UserAccount(
            id: "owner", email: "owner@example.com", displayName: me.name, linkedMemberId: me.id
        ))
        sut.friends = [alex, maya].map { AccountFriend(memberId: $0.id, name: $0.name, status: "manual") }
        for kind in [ExpenseContextKind.group, .groupedIndividual] {
            for ownShare in [0.0, 13.75] {
                let group = SpendingGroup(name: "Dinner", members: [me, alex, maya])
                if kind == .group { sut.groups.append(group) }
                let shares = [ExpenseSplit(memberId: me.id, amount: ownShare),
                              ExpenseSplit(memberId: alex.id, amount: 9.79),
                              ExpenseSplit(memberId: maya.id, amount: 23.69)]
                let selected = try XCTUnwrap(AddExpenseFlowLogic.saveSelection(
                    group: group, participants: group.members, splits: shares, payerId: me.id
                ))
                let submission = ExpenseSaveIdentity(members: selected.members)
                let rows = try XCTUnwrap(submission.rows(for: selected.splits, payerID: me.id))
                let expense = Expense(id: submission.id, groupId: group.id, description: "Dinner",
                    totalAmount: 33.48 + ownShare, paidByMemberId: me.id, involvedMemberIds: selected.members.map(\.id),
                    splits: rows, contextKind: kind, currencyCode: "USD")
                try await sut.addExpenseAndSync(expense)
                XCTAssertEqual(rows.filter(\.isSettled).map(\.memberId), [me.id])
                XCTAssertFalse(sut.hasSettledDebtor(in: expense))
                XCTAssertNil(sut.groupSettlementProgress(in: expense))
                try await sut.settleExpenseForMember(expense, memberId: alex.id)
                let partial = try XCTUnwrap(sut.expenses.first { $0.id == expense.id })
                XCTAssertEqual(sut.groupSettlementProgress(in: partial), "1/2 settled")
                try await sut.settleExpenseForMember(partial, memberId: maya.id)
                let saved = try await mockExpenseCloudService.fetchExpenses()
                let repaid = try XCTUnwrap(saved.first { $0.id == expense.id })
                XCTAssertTrue(repaid.splits.allSatisfy(\.isSettled))
                XCTAssertTrue(sut.isSettledForDisplay(repaid))
                XCTAssertNil(sut.groupSettlementProgress(in: repaid))
            }
        }
    }

    func testDirectReceiptIgnoresOnlyThePayersOpenZeroShare() {
        let payer = UUID()
        let payerAlias = UUID()
        let me = sut.currentUser.id
        var expense = Expense(
            groupId: UUID(), description: "Coffee", totalAmount: 15,
            paidByMemberId: payer, involvedMemberIds: [payerAlias, me],
            splits: [
                ExpenseSplit(memberId: payerAlias, amount: 0),
                ExpenseSplit(memberId: me, amount: 10, isSettled: true),
                ExpenseSplit(memberId: me, amount: 5)
            ],
            contextKind: .direct, financialIdentityMap: [payerAlias: payer]
        )
        XCTAssertFalse(sut.isSettledForDisplay(expense), "A second debt is still open")
        XCTAssertEqual(sut.groupSettlementProgress(in: expense), "1/2 settled")
        expense.splits[2].isSettled = true
        XCTAssertTrue(sut.isSettledForDisplay(expense))
        XCTAssertNil(sut.groupSettlementProgress(in: expense))
        XCTAssertFalse(expense.isSettled)
        expense.contextKind = .group
        XCTAssertFalse(sut.isSettledForDisplay(expense), "Group settlement rules are unchanged")
        XCTAssertEqual(sut.groupSettlementProgress(in: expense), "2/3 settled")
    }

    func testHistoryIgnoresSettledPayerAliasUntilADebtorPays() {
        let payer = UUID()
        let alias = UUID()
        let me = sut.currentUser.id
        let friend = UUID()
        var expense = Expense(
            groupId: UUID(), description: "Lunch", totalAmount: 15,
            paidByMemberId: payer, involvedMemberIds: [alias, me, friend],
            splits: [
                ExpenseSplit(memberId: alias, amount: 0, isSettled: true),
                ExpenseSplit(memberId: me, amount: 10),
                ExpenseSplit(memberId: friend, amount: 5)
            ],
            financialIdentityMap: [alias: payer]
        )

        XCTAssertFalse(sut.hasSettledDebtor(in: expense))
        expense.splits[1].isSettled = true
        XCTAssertTrue(sut.hasSettledDebtor(in: expense))
    }

    func testCurrentUserPayerWithoutOwnSplitAppearsInFriendAndActivityLists() {
        let friend = GroupMember(name: "Friend")
        let expense = Expense(
            groupId: UUID(), description: "Gift repayment", totalAmount: 15,
            paidByMemberId: sut.currentUser.id, involvedMemberIds: [friend.id],
            splits: [ExpenseSplit(memberId: friend.id, amount: 15)], contextKind: .direct
        )
        sut.expenses = [expense]

        XCTAssertEqual(sut.netBalance(forFriend: friend), 15, accuracy: 0.001)
        XCTAssertEqual(sut.expenses(forFriend: friend).map(\.id), [expense.id])
        XCTAssertEqual(sut.expensesInvolvingCurrentUser().map(\.id), [expense.id])
    }

    func testFriendLedgerRecognizesSplitMembersMissingFromLegacyInvolvedIds() {
        let friend = GroupMember(name: "Friend")
        let expense = Expense(
            groupId: UUID(), description: "Legacy debt", totalAmount: 15,
            paidByMemberId: friend.id, involvedMemberIds: [],
            splits: [ExpenseSplit(memberId: sut.currentUser.id, amount: 15)], contextKind: .direct
        )
        sut.expenses = [expense]

        XCTAssertEqual(sut.netBalance(forFriend: friend), -15, accuracy: 0.001)
        XCTAssertEqual(sut.expenses(forFriend: friend).map(\.id), [expense.id])
        XCTAssertEqual(sut.expensesInvolvingCurrentUser().map(\.id), [expense.id])
    }

    func testFriendPayerUsesImportedPointerAndCurrentUserAlias() {
        let friend = GroupMember(name: "Friend")
        let importedFriend = GroupMember(name: "Imported friend", accountFriendMemberId: friend.id)
        let myAlias = UUID()
        sut.session = UserSession(account: UserAccount(
            id: "current-account", email: "current@example.com", displayName: "Current User",
            equivalentMemberIds: [myAlias]
        ))
        let group = SpendingGroup(name: "Legacy ledger", members: [sut.currentUser, importedFriend], isDirect: true)
        sut.groups = [group]
        let expense = Expense(
            groupId: group.id, description: "Legacy debt", totalAmount: 15,
            paidByMemberId: importedFriend.id, involvedMemberIds: [myAlias],
            splits: [ExpenseSplit(memberId: myAlias, amount: 15)], ownerAccountId: "current-account"
        )
        sut.expenses = [expense]

        XCTAssertEqual(sut.netBalance(forFriend: friend), -15, accuracy: 0.001)
        XCTAssertEqual(sut.expenses(forFriend: friend).map(\.id), [expense.id])
    }

    func testPayerOnlyMatchingDoesNotIncludeUnrelatedExpensesOrSameNamePeople() {
        let friend = GroupMember(name: "Friend")
        let sameName = GroupMember(name: "Friend")
        sut.expenses = [
            Expense(
                groupId: UUID(), description: "Someone else's debt", totalAmount: 15,
                paidByMemberId: friend.id, involvedMemberIds: [sameName.id],
                splits: [ExpenseSplit(memberId: sameName.id, amount: 15)], contextKind: .direct
            ),
            Expense(
                groupId: UUID(), description: "Different person", totalAmount: 20,
                paidByMemberId: sameName.id, involvedMemberIds: [sut.currentUser.id],
                splits: [ExpenseSplit(memberId: sut.currentUser.id, amount: 20)], contextKind: .direct
            )
        ]

        XCTAssertEqual(sut.netBalance(forFriend: friend), 0)
        XCTAssertTrue(sut.expenses(forFriend: friend).isEmpty)
    }

    func testGroupPayerWithoutOwnSplitUsesSharedFriendFilter() {
        let friend = GroupMember(name: "Friend")
        let thirdPerson = GroupMember(name: "Third person")
        let group = SpendingGroup(name: "Trip", members: [sut.currentUser, friend, thirdPerson])
        sut.groups = [group]
        let shared = Expense(
            groupId: group.id, description: "Shared debt", totalAmount: 15,
            paidByMemberId: friend.id, involvedMemberIds: [sut.currentUser.id],
            splits: [ExpenseSplit(memberId: sut.currentUser.id, amount: 15)]
        )
        let unrelated = Expense(
            groupId: group.id, description: "Other members only", totalAmount: 20,
            paidByMemberId: friend.id, involvedMemberIds: [thirdPerson.id],
            splits: [ExpenseSplit(memberId: thirdPerson.id, amount: 20)]
        )
        sut.expenses = [shared, unrelated]

        XCTAssertTrue(FriendExpenseIdentity(store: sut, expense: shared, friend: friend).involvesFriend)
        XCTAssertFalse(FriendExpenseIdentity(store: sut, expense: unrelated, friend: friend).involvesFriend)
        XCTAssertTrue(sut.expenses(forFriend: friend).isEmpty, "Group expenses stay out of the Individual tab")
        XCTAssertEqual(sut.netBalance(forFriend: friend), -15, accuracy: 0.001)
    }

    func testFriendRowMatchingIncludesSparseLinkedAndImportedIdentities() {
        let friend = GroupMember(name: "Friend")
        let linkedId = UUID()
        let imported = GroupMember(name: "Imported friend", accountFriendMemberId: linkedId)
        sut.friends = [AccountFriend(memberId: friend.id, name: friend.name, linkedMemberId: linkedId)]
        sut.groups = [SpendingGroup(name: "Trip", members: [sut.currentUser, imported])]

        XCTAssertTrue(sut.isFriendMember(linkedId, friendId: friend.id))
        XCTAssertTrue(sut.isFriendMember(imported.id, friendId: friend.id))
        XCTAssertFalse(sut.isFriendMember(UUID(), friendId: friend.id))
    }

    func testThirdPartyPayerDoesNotBecomeDebtToViewedFriend() {
        let friend = GroupMember(name: "Friend")
        let payer = GroupMember(name: "Alex")
        let expense = Expense(
            groupId: UUID(), description: "Shared dinner", totalAmount: 30,
            paidByMemberId: payer.id, involvedMemberIds: [sut.currentUser.id, friend.id, payer.id],
            splits: [
                ExpenseSplit(memberId: sut.currentUser.id, amount: 15),
                ExpenseSplit(memberId: friend.id, amount: 15)
            ], contextKind: .groupedIndividual, participantNames: [payer.id: payer.name]
        )
        sut.expenses = [expense]

        XCTAssertEqual(sut.expenses(forFriend: friend).map(\.id), [expense.id])
        XCTAssertEqual(sut.netBalance(forFriend: friend), 0)
        XCTAssertEqual(FriendExpenseIdentity(store: sut, expense: expense, friend: friend).payerName, "Alex")
    }

    func testPayerOnlyMatchUsesExpenseOwnerAliasesAndKeepsCurrenciesSeparate() {
        let friend = GroupMember(name: "Friend")
        let alias = UUID()
        let myID = sut.currentUser.id
        func expense(_ currency: String?, mappedTo: UUID) -> Expense {
            Expense(
                groupId: UUID(), description: "Train", totalAmount: 15,
                paidByMemberId: alias, involvedMemberIds: [myID],
                splits: [ExpenseSplit(memberId: myID, amount: 15)], contextKind: .direct,
                ownerAccountId: "other", currencyCode: currency,
                financialIdentityMap: [alias: mappedTo]
            )
        }
        let unknown = expense(nil, mappedTo: friend.id)
        let otherCurrency = unknown.displayCurrencyCode == "EUR" ? "CAD" : "EUR"
        let foreign = expense(otherCurrency, mappedTo: friend.id)
        let unrelated = expense(otherCurrency, mappedTo: UUID())
        sut.expenses = [foreign, unknown, unrelated]
        let totals = sut.balanceByCurrency(forFriend: friend)
        XCTAssertEqual(totals[otherCurrency], -15)
        XCTAssertEqual(totals[unknown.displayCurrencyCode], -15)
        XCTAssertEqual(totals.count, 2)
        XCTAssertEqual(sut.unknownCurrencyExpenses(forFriend: friend).map(\.id), [unknown.id])
        XCTAssertTrue(sut.hasUnsettledBalanceExposure(forFriend: friend))
    }

    func testNetBalanceForFriendIncludesImportedGroupMemberPointerIdentity() {
        let friendMemberId = UUID()
        let importedGroupMemberId = UUID()
        let group = SpendingGroup(
            name: "Imported Trip",
            members: [
                sut.currentUser,
                GroupMember(
                    id: importedGroupMemberId,
                    name: "Friend",
                    accountFriendMemberId: friendMemberId
                )
            ]
        )
        sut.groups = [group]
        sut.expenses = [
            Expense(
                groupId: group.id,
                description: "Dinner",
                totalAmount: 20,
                paidByMemberId: sut.currentUser.id,
                involvedMemberIds: [sut.currentUser.id, importedGroupMemberId],
                splits: [
                    ExpenseSplit(memberId: sut.currentUser.id, amount: 10),
                    ExpenseSplit(memberId: importedGroupMemberId, amount: 10)
                ]
            )
        ]

        let mergePreviewFriend = GroupMember(
            id: friendMemberId,
            name: "Friend",
            accountFriendMemberId: friendMemberId
        )

        XCTAssertEqual(sut.netBalance(forFriend: mergePreviewFriend), 10, accuracy: 0.01)
    }

    func testNetBalanceForFriendIncludesSparseLinkedMemberIdentity() {
        let localFriendMemberId = UUID()
        let linkedMemberId = UUID()
        let friend = AccountFriend(
            memberId: localFriendMemberId,
            name: "Friend",
            hasLinkedAccount: true,
            linkedMemberId: linkedMemberId
        )
        let group = SpendingGroup(
            name: "Legacy Trip",
            members: [
                sut.currentUser,
                GroupMember(id: linkedMemberId, name: "Friend")
            ]
        )
        sut.friends = [friend]
        sut.groups = [group]
        sut.expenses = [
            Expense(
                groupId: group.id,
                description: "Dinner",
                totalAmount: 20,
                paidByMemberId: sut.currentUser.id,
                involvedMemberIds: [sut.currentUser.id, linkedMemberId],
                splits: [
                    ExpenseSplit(memberId: sut.currentUser.id, amount: 10),
                    ExpenseSplit(memberId: linkedMemberId, amount: 10)
                ]
            )
        ]

        let previewFriend = GroupMember(id: localFriendMemberId, name: "Friend")

        XCTAssertEqual(sut.netBalance(forFriend: previewFriend), 10, accuracy: 0.01)
    }

    func testNetBalanceForFriendSumsAllUnsettledEquivalentFriendSplits() {
        let friendMemberId = UUID()
        let friendAliasId = UUID()
        sut.friends = [
            AccountFriend(
                memberId: friendMemberId,
                name: "Friend",
                aliasMemberIds: [friendAliasId]
            )
        ]
        sut.expenses = [
            Expense(
                groupId: UUID(),
                description: "Legacy dinner",
                totalAmount: 45,
                paidByMemberId: sut.currentUser.id,
                involvedMemberIds: [sut.currentUser.id, friendMemberId, friendAliasId],
                splits: [
                    ExpenseSplit(memberId: sut.currentUser.id, amount: 20),
                    ExpenseSplit(memberId: friendMemberId, amount: 10, isSettled: true),
                    ExpenseSplit(memberId: friendAliasId, amount: 15, isSettled: false)
                ]
            )
        ]

        let previewFriend = GroupMember(id: friendMemberId, name: "Friend")

        XCTAssertEqual(sut.netBalance(forFriend: previewFriend), 15, accuracy: 0.01)
    }

    func testNetBalanceForFriendSumsAllUnsettledEquivalentCurrentUserSplits() {
        let currentUserAliasId = UUID()
        let friendMemberId = UUID()
        sut.session = UserSession(account: UserAccount(
            id: "current-account",
            email: "current@example.com",
            displayName: "Current User",
            equivalentMemberIds: [currentUserAliasId]
        ))
        sut.expenses = [
            Expense(
                groupId: UUID(),
                description: "Imported lunch",
                totalAmount: 42,
                paidByMemberId: friendMemberId,
                involvedMemberIds: [sut.currentUser.id, currentUserAliasId, friendMemberId],
                splits: [
                    ExpenseSplit(memberId: sut.currentUser.id, amount: 10, isSettled: true),
                    ExpenseSplit(memberId: currentUserAliasId, amount: 12, isSettled: false),
                    ExpenseSplit(memberId: friendMemberId, amount: 20)
                ]
            )
        ]

        let previewFriend = GroupMember(id: friendMemberId, name: "Friend")

        XCTAssertEqual(sut.netBalance(forFriend: previewFriend), -12, accuracy: 0.01)
    }

    func testNetBalance_NoExpenses_ReturnsZero() {
        // Given
        let group = SpendingGroup(name: "Test Group", members: [sut.currentUser])
        sut.addGroup(name: group.name, memberNames: [])

        // When
        let remoteGroup = sut.groups.first!
        let balance = sut.netBalance(for: remoteGroup)

        // Then
        XCTAssertEqual(balance, 0)
    }

    func testNetBalance_UserPaid_FriendOwes_ReturnsPositive() {
        // Given
        sut.addGroup(name: "Test Group", memberNames: ["Friend"])
        guard let group = sut.groups.first else { return XCTFail("Group not created") }
        guard let friendMember = group.members.first(where: { $0.id != sut.currentUser.id }) else { return XCTFail("Friend not found") }

        let expense = Expense(
            groupId: group.id,
            description: "Dinner",
            totalAmount: 100,
            paidByMemberId: sut.currentUser.id,
            involvedMemberIds: [sut.currentUser.id, friendMember.id],
            splits: [
                ExpenseSplit(memberId: sut.currentUser.id, amount: 50, isSettled: false),
                ExpenseSplit(memberId: friendMember.id, amount: 50, isSettled: false)
            ]
        )
        sut.addExpense(expense)

        // When
        let balance = sut.netBalance(for: group)

        // Then
        XCTAssertEqual(balance, 50, "User paid 100, split 50/50. Friend owes 50.")
    }

    func testNetBalance_FriendPaid_UserOwes_ReturnsNegative() {
        // Given
        sut.addGroup(name: "Test Group", memberNames: ["Friend"])
        guard let group = sut.groups.first else { return XCTFail("Group not created") }
        guard let friendMember = group.members.first(where: { $0.id != sut.currentUser.id }) else { return XCTFail("Friend not found") }

        let expense = Expense(
            groupId: group.id,
            description: "Dinner",
            totalAmount: 100,
            paidByMemberId: friendMember.id,
            involvedMemberIds: [sut.currentUser.id, friendMember.id],
            splits: [
                ExpenseSplit(memberId: sut.currentUser.id, amount: 50, isSettled: false),
                ExpenseSplit(memberId: friendMember.id, amount: 50, isSettled: false)
            ]
        )
        sut.addExpense(expense)

        // When
        let balance = sut.netBalance(for: group)

        // Then
        XCTAssertEqual(balance, -50, "Friend paid 100, split 50/50. User owes 50.")
    }

    func testNetBalance_SettledExpenses_Ignored() {
        // Given
        sut.addGroup(name: "Test Group", memberNames: ["Friend"])
        guard let group = sut.groups.first else { return XCTFail("Group not created") }
        guard let friendMember = group.members.first(where: { $0.id != sut.currentUser.id }) else { return XCTFail("Friend not found") }

        // Expense 1: User paid, settled (Should be ignored)
        let settledExpense = Expense(
            groupId: group.id,
            description: "Settled Dinner",
            totalAmount: 100,
            paidByMemberId: sut.currentUser.id,
            involvedMemberIds: [sut.currentUser.id, friendMember.id],
            splits: [
                ExpenseSplit(memberId: sut.currentUser.id, amount: 50, isSettled: true),
                ExpenseSplit(memberId: friendMember.id, amount: 50, isSettled: true)
            ],
            isSettled: true
        )
        sut.addExpense(settledExpense)

        // Expense 2: Friend paid, unsettled (Should be counted)
        let activeExpense = Expense(
            groupId: group.id,
            description: "Active Lunch",
            totalAmount: 20,
            paidByMemberId: friendMember.id,
            involvedMemberIds: [sut.currentUser.id, friendMember.id],
            splits: [
                ExpenseSplit(memberId: sut.currentUser.id, amount: 10, isSettled: false),
                ExpenseSplit(memberId: friendMember.id, amount: 10, isSettled: false)
            ]
        )
        sut.addExpense(activeExpense)

        // When
        let balance = sut.netBalance(for: group)

        // Then
        XCTAssertEqual(balance, -10, "Only unfinished splits should count.")
    }

    // MARK: - Overall Net Balance Tests

    func testOverallNetBalance_MultipleGroups_AggregatesCorrectly() {
        // Given
        // Group 1: Friend A, User paid 100 (split 50/50), Friend A owes 50
        sut.addGroup(name: "Group 1", memberNames: ["Friend A"])
        let group1 = sut.groups.last!
        let friendA = group1.members.first(where: { $0.id != sut.currentUser.id })!

        let expense1 = Expense(
            groupId: group1.id,
            description: "G1 Exp",
            totalAmount: 100,
            paidByMemberId: sut.currentUser.id,
            involvedMemberIds: [sut.currentUser.id, friendA.id],
            splits: [
                ExpenseSplit(memberId: sut.currentUser.id, amount: 50, isSettled: false),
                ExpenseSplit(memberId: friendA.id, amount: 50, isSettled: false)
            ]
        )
        sut.addExpense(expense1)

        // Group 2: Friend B, Friend B paid 40 (split 20/20), User owes 20
        sut.addGroup(name: "Group 2", memberNames: ["Friend B"])
        let group2 = sut.groups.last!
        let friendB = group2.members.first(where: { $0.id != sut.currentUser.id })!

        let expense2 = Expense(
            groupId: group2.id,
            description: "G2 Exp",
            totalAmount: 40,
            paidByMemberId: friendB.id,
            involvedMemberIds: [sut.currentUser.id, friendB.id],
            splits: [
                ExpenseSplit(memberId: sut.currentUser.id, amount: 20, isSettled: false),
                ExpenseSplit(memberId: friendB.id, amount: 20, isSettled: false)
            ]
        )
        sut.addExpense(expense2)

        // When
        let overall = sut.overallNetBalance()

        // Then
        // +50 (from G1) - 20 (from G2) = +30
        XCTAssertEqual(overall, 30, "Overall balance should sum up individual group balances.")
    }

    func testOverallNetBalance_DirectGroup_ContributesToTotal() {
        // Given
        // Normal Group: User owed 50
        sut.addGroup(name: "Normal Group", memberNames: ["Friend A"])
        let normalGroup = sut.groups.last!
        let friendA = normalGroup.members.first(where: { $0.id != sut.currentUser.id })!

         let expense1 = Expense(
            groupId: normalGroup.id,
            description: "G1 Exp",
            totalAmount: 100,
            paidByMemberId: sut.currentUser.id,
            involvedMemberIds: [sut.currentUser.id, friendA.id],
            splits: [
                ExpenseSplit(memberId: sut.currentUser.id, amount: 50, isSettled: false),
                ExpenseSplit(memberId: friendA.id, amount: 50, isSettled: false)
            ]
        )
        sut.addExpense(expense1)

        // Direct Group (Friend B): User owes 30
        // We simulate a direct group by creating one manually with isDirect=true
        let friendB = GroupMember(name: "Friend B")
        let directGroup = SpendingGroup(
            name: "Friend B",
            members: [sut.currentUser, friendB],
            isDirect: true
        )
        sut.addExistingGroup(directGroup)

        let expense2 = Expense(
            groupId: directGroup.id,
            description: "Direct Exp",
            totalAmount: 60,
            paidByMemberId: friendB.id,
            involvedMemberIds: [sut.currentUser.id, friendB.id],
            splits: [
                ExpenseSplit(memberId: sut.currentUser.id, amount: 30, isSettled: false),
                ExpenseSplit(memberId: friendB.id, amount: 30, isSettled: false)
            ]
        )
        sut.addExpense(expense2)

        // When
        let overall = sut.overallNetBalance()

        // Then
        // +50 (Normal) - 30 (Direct) = +20
        XCTAssertEqual(overall, 20, "Direct groups should count towards overall balance.")
    }

    func testOverallNetBalance_GroupedIndividualExpenseWithoutBackingGroup_ContributesToTotal() {
        let alice = GroupMember(name: "Alice")
        sut.friends = [
            AccountFriend(memberId: alice.id, name: "Alice", status: "friend")
        ]

        let groupedExpense = Expense(
            groupId: UUID(),
            description: "Ad hoc dinner",
            totalAmount: 90,
            paidByMemberId: sut.currentUser.id,
            involvedMemberIds: [sut.currentUser.id, alice.id],
            splits: [
                ExpenseSplit(memberId: sut.currentUser.id, amount: 45, isSettled: false),
                ExpenseSplit(memberId: alice.id, amount: 45, isSettled: false)
            ],
            contextKind: .groupedIndividual,
            participantNames: [
                sut.currentUser.id: sut.currentUser.name,
                alice.id: "Alice"
            ]
        )

        sut.addExpense(groupedExpense)

        XCTAssertEqual(sut.overallNetBalance(), 45, accuracy: 0.01)
    }

    func testNetBalanceForFriend_IncludesSharedGroupAndIndividualExpenses() {
        sut.addGroup(name: "Trip", memberNames: ["Alice", "Bob"])
        let sharedGroup = sut.groups.last!
        let alice = sharedGroup.members.first(where: { $0.name == "Alice" })!
        let bob = sharedGroup.members.first(where: { $0.name == "Bob" })!

        let directGroup = sut.directExpenseTarget(for: alice)

        sut.addExpense(
            Expense(
                groupId: directGroup.id,
                description: "Coffee",
                totalAmount: 10,
                paidByMemberId: sut.currentUser.id,
                involvedMemberIds: [sut.currentUser.id, alice.id],
                splits: [
                    ExpenseSplit(memberId: sut.currentUser.id, amount: 5, isSettled: false),
                    ExpenseSplit(memberId: alice.id, amount: 5, isSettled: false)
                ],
                contextKind: .direct
            )
        )

        sut.addExpense(
            Expense(
                groupId: UUID(),
                description: "Ad hoc dinner",
                totalAmount: 60,
                paidByMemberId: alice.id,
                involvedMemberIds: [sut.currentUser.id, alice.id, UUID()],
                splits: [
                    ExpenseSplit(memberId: sut.currentUser.id, amount: 20, isSettled: false),
                    ExpenseSplit(memberId: alice.id, amount: 20, isSettled: false),
                    ExpenseSplit(memberId: UUID(), amount: 20, isSettled: false)
                ],
                contextKind: .groupedIndividual,
                participantNames: [
                    sut.currentUser.id: sut.currentUser.name,
                    alice.id: "Alice"
                ]
            )
        )

        sut.addExpense(
            Expense(
                groupId: sharedGroup.id,
                description: "Trip dinner",
                totalAmount: 90,
                paidByMemberId: alice.id,
                involvedMemberIds: [sut.currentUser.id, alice.id, bob.id],
                splits: [
                    ExpenseSplit(memberId: sut.currentUser.id, amount: 30, isSettled: false),
                    ExpenseSplit(memberId: alice.id, amount: 30, isSettled: false),
                    ExpenseSplit(memberId: bob.id, amount: 30, isSettled: false)
                ],
                contextKind: .group
            )
        )

        XCTAssertEqual(
            sut.netBalance(forFriend: alice),
            -45,
            accuracy: 0.01,
            "Friend balance should include shared-group, direct, and grouped-individual expenses."
        )
    }

    func testNetBalance_WithEquivalentMemberIds_ReturnsCorrectBalance() {
        let primaryId = sut.currentUser.id
        let equivalentId = UUID()
        let friendId = UUID()

        // Mock a session with equivalent IDs
        let account = UserAccount(
            id: primaryId.uuidString, // UserAccount.id is String (Auth ID)
            email: "test@example.com",
            displayName: "Test User",
            linkedMemberId: nil,
            equivalentMemberIds: [equivalentId]
        )
        sut.session = UserSession(account: account)

        let friend = GroupMember(id: friendId, name: "Friend")
        let userAsEquivalent = GroupMember(id: equivalentId, name: "Me (Imported)", isCurrentUser: false)

        let group = SpendingGroup(
            id: UUID(),
            name: "Imported Group",
            members: [userAsEquivalent, friend],
            isDirect: false
        )
        sut.groups = [group]

        let expense = Expense(
            groupId: group.id,
            description: "Dinner",
            totalAmount: 100,
            paidByMemberId: friendId,
            involvedMemberIds: [equivalentId, friendId],
            splits: [
                ExpenseSplit(memberId: equivalentId, amount: 50, isSettled: false),
                ExpenseSplit(memberId: friendId, amount: 50, isSettled: false)
            ]
        )
        sut.addExpense(expense)

        let balance = sut.netBalance(for: group)

        XCTAssertEqual(balance, -50, "Should aggregate debt even when user is identified by equivalentId")

        let overall = sut.overallNetBalance()
        XCTAssertEqual(overall, -50, "Overall balance should also reflect equivalentId debts")
    }

    func testBalances_SumMultipleCurrentUserEquivalentSplits() {
        let primaryId = sut.currentUser.id
        let equivalentId = UUID()
        let friendId = UUID()
        sut.session = UserSession(
            account: UserAccount(
                id: primaryId.uuidString,
                email: "test@example.com",
                displayName: "Test User",
                equivalentMemberIds: [equivalentId]
            )
        )

        let group = SpendingGroup(
            id: UUID(),
            name: "Imported Group",
            members: [
                GroupMember(id: primaryId, name: "Me", isCurrentUser: true),
                GroupMember(id: equivalentId, name: "Me (Imported)"),
                GroupMember(id: friendId, name: "Friend")
            ],
            isDirect: false
        )
        sut.groups = [group]
        sut.addExpense(
            Expense(
                groupId: group.id,
                description: "Merged identities",
                totalAmount: 60,
                paidByMemberId: friendId,
                involvedMemberIds: [primaryId, equivalentId, friendId],
                splits: [
                    ExpenseSplit(memberId: primaryId, amount: 10, isSettled: false),
                    ExpenseSplit(memberId: equivalentId, amount: 20, isSettled: false),
                    ExpenseSplit(memberId: friendId, amount: 30, isSettled: false)
                ]
            )
        )

        XCTAssertEqual(sut.netBalance(for: group), -30, accuracy: 0.01)
        XCTAssertEqual(sut.overallNetBalance(), -30, accuracy: 0.01)
    }
}
