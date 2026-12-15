import SwiftUI

enum FriendNameEditingLogic {
    static func initialText(currentNickname: String?, fallbackName: String) -> String {
        currentNickname ?? fallbackName
    }

    static func shouldShowRemoveNickname(isLinked: Bool, currentNickname: String?) -> Bool {
        isLinked && currentNickname != nil
    }

    static func canSave(isLinked: Bool, text: String) -> Bool {
        isLinked || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func displayError(from error: Error) -> PayBackError {
        (error as? PayBackError) ?? .networkUnavailable
    }
}

struct FriendDetailView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss
    let friend: GroupMember
    let onBack: (() -> Void)?
    let onExpenseSelected: ((Expense) -> Void)?

    @State private var selectedTab: FriendDetailTab = .direct
    @State private var showAddExpense = false
    @State private var isGeneratingInviteLink = false
    @State private var showShareSheet = false
    @State private var inviteLinkToShare: InviteLink?
    @State private var linkError: PayBackError?
    @State private var showErrorAlert = false
    @State private var showSuccessMessage = false
    @State private var isEditingNickname = false
    @State private var nicknameText = ""
    @State private var preferNickname = false
    @State private var displayPreferenceSelection: String? = nil
    @State private var isSavingNickname = false
    @State private var showDeleteConfirmation = false
    @State private var isAddingFriend = false

    init(friend: GroupMember, onBack: (() -> Void)? = nil, onExpenseSelected: ((Expense) -> Void)? = nil) {
        self.friend = friend
        self.onBack = onBack
        self.onExpenseSelected = onExpenseSelected
    }

    enum FriendDetailTab: String, CaseIterable, Identifiable {
        case direct = "Individual"
        case groups = "Groups"

        var id: String { rawValue }
    }

    private var preferNicknames: Bool { store.session?.account.preferNicknames ?? false }
    private var preferWholeNames: Bool { store.session?.account.preferWholeNames ?? false }

    private var balances: [String: Double] {
        store.balanceByCurrency(forFriend: friend)
    }

    private var netBalance: Double {
        balances.count == 1 ? (balances.values.first ?? 0) : 0
    }

    private var hasMultipleCurrencies: Bool { balances.count > 1 }

    private var isSettled: Bool {
        !store.hasUnsettledBalanceExposure(forFriend: friend)
    }

    private var hasOffsetBalances: Bool {
        !isSettled && balances.values.allSatisfy { $0 == 0 }
    }

    private var balanceOverview: String {
        ExpenseMoneyText.overview(store.balanceByCurrency(forFriend: friend))
    }

    private var isPositive: Bool {
        netBalance > 0
    }

    private var balanceColor: Color {
        if isSettled {
            return AppTheme.brand
        } else if netBalance > 0 {
            return .green // Friend owes current user
        } else if netBalance < 0 {
            return .red // Current user owes friend
        } else {
            return .secondary // Settled up
        }
    }

    private var balanceIcon: String {
        if isSettled {
            return "checkmark.circle.fill"
        } else if hasOffsetBalances {
            return "arrow.left.arrow.right.circle.fill"
        } else if isPositive {
            return "arrow.up.circle.fill"
        } else {
            return "arrow.down.circle.fill"
        }
    }

    private var balanceText: String {
        if isSettled {
            return "All settled"
        } else if hasOffsetBalances {
            return "Balances offset"
        } else if isPositive {
            return "You get"
        } else {
            return "You owe"
        }
    }

    private var balanceAmount: String {
        if isSettled {
            return "$0"
        } else {
            return ExpenseMoneyText.format(abs(netBalance), currencyCode: balances.keys.first)
        }
    }

    // MARK: - Link Status Properties

    private var isLinked: Bool {
        store.friendHasLinkedAccount(friend)
    }

    private var linkedEmail: String? {
        store.linkedAccountEmail(for: friend)
    }

    private var hasPendingOutgoingRequest: Bool {
        store.outgoingLinkRequests.contains { request in
            store.areSamePerson(request.targetMemberId, friend.id) && request.status == .pending
        }
    }

    // MARK: - Nickname Properties

    private var accountFriend: AccountFriend? {
        store.accountFriend(for: friend)
    }

    private var isFriend: Bool {
        accountFriend != nil
    }

    private var availableTabs: [FriendDetailTab] {
        if isFriend {
            return FriendDetailTab.allCases
        } else {
            return [.groups]
        }
    }

    private var currentNickname: String? {
        sanitizedNickname(accountFriend?.nickname)
    }

    private func sanitizedNickname(_ raw: String?) -> String? {
        guard var cleaned = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !cleaned.isEmpty else {
            return nil
        }

        // Reject common placeholder quote-only values.
        if cleaned == "\"\"" || cleaned == "''" || cleaned == "“”" || cleaned == "’’" {
            return nil
        }

        if cleaned.count >= 2 {
            let first = cleaned.first
            let last = cleaned.last
            let isWrappedInQuotes =
                (first == "\"" && last == "\"") ||
                (first == "'" && last == "'") ||
                (first == "“" && last == "”") ||
                (first == "‘" && last == "’")
            if isWrappedInQuotes {
                cleaned.removeFirst()
                cleaned.removeLast()
                cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        guard !cleaned.isEmpty else { return nil }
        if cleaned.caseInsensitiveCompare(friend.name.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame {
            return nil
        }

        return cleaned
    }

    private var displayName: String {
        if isLinked {
            // For linked friends, show nickname if available, otherwise show account name
            return currentNickname ?? friend.name
        } else {
            // For unlinked friends, always show the name (which is the nickname)
            return friend.name
        }
    }

    private var realName: String? {
        // Only return real name if linked and different from nickname
        guard isLinked else { return nil }
        return friend.name
    }

    private var gradientColors: [Color] {
        if isSettled {
            return [
                AppTheme.brand.opacity(0.25),
                AppTheme.brand.opacity(0.15),
                AppTheme.brand.opacity(0.08),
                Color.clear
            ]
        } else if isPositive {
            return [
                AppTheme.brand.opacity(0.25),
                AppTheme.brand.opacity(0.15),
                AppTheme.brand.opacity(0.08),
                Color.clear
            ]
        } else {
            return [
                AppTheme.brand.opacity(0.25),
                AppTheme.brand.opacity(0.15),
                AppTheme.brand.opacity(0.08),
                Color.clear
            ]
        }
    }

    // MARK: - Invite Link Button

    private func handleBack() {
        if let onBack {
            onBack()
        } else {
            dismiss()
        }
    }

    private var addFriendButtons: some View {
        VStack(spacing: 12) {
            Button(action: {
                Haptics.selection()
                Task {
                    await addAsFriend()
                }
            }) {
                HStack(spacing: 8) {
                    Image(systemName: "person.badge.plus")
                        .font(.system(size: 16, weight: .semibold))

                    if isAddingFriend { ProgressView().tint(.white) }
                    Text(isAddingFriend ? "Adding Friend…" : "Add Friend")
                        .font(.system(.body, design: .rounded, weight: .semibold))
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(
                    RoundedRectangle(cornerRadius: 12)
                        .fill(AppTheme.brand)
                )
            }
            .buttonStyle(.plain)
            .disabled(isAddingFriend)

        }
    }

    private var inviteLinkButton: some View {
        Button(action: {
            Haptics.selection()
            Task {
                await generateInviteLink()
            }
        }) {
            HStack(spacing: 8) {
                if isGeneratingInviteLink {
                    ProgressView()
                        .progressViewStyle(CircularProgressViewStyle(tint: .white))
                        .scaleEffect(0.8)
                } else {
                    Image(systemName: "link.badge.plus")
                        .font(.system(size: 16, weight: .semibold))
                }

                Text(isGeneratingInviteLink ? "Generating Link..." : "Send Invite Link")
                    .font(.system(.body, design: .rounded, weight: .semibold))
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .fill(AppTheme.brand)
            )
        }
        .disabled(isGeneratingInviteLink)
        .buttonStyle(.plain)
        .scaleEffect(isGeneratingInviteLink ? 0.98 : 1.0)
        .animation(AppAnimation.quick, value: isGeneratingInviteLink)
    }

    private var cancelRequestButton: some View {
        Button(action: {
            Haptics.selection()
            Task {
                await cancelLinkRequest()
            }
        }) {
            HStack(spacing: 8) {
                Image(systemName: "xmark.circle")
                    .font(.system(size: 16, weight: .semibold))

                Text("Cancel Link Request")
                    .font(.system(.body, design: .rounded, weight: .semibold))
            }
            .foregroundStyle(.red)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .fill(AppTheme.card)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .strokeBorder(Color.red.opacity(0.3), lineWidth: 1.5)
                    )
            )
        }
        .buttonStyle(.plain)
    }

    private var successMessageView: some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.green)

            Text("Invite link ready to share!")
                .font(.system(.body, design: .rounded, weight: .medium))
                .foregroundStyle(.primary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(Color.green.opacity(0.1))
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(Color.green.opacity(0.3), lineWidth: 1.5)
                )
        )
        .transition(.scale.combined(with: .opacity))
    }

    // MARK: - Link Status Badge

    private var linkStatusBadge: some View {
        HStack(spacing: 6) {
            if isLinked {
                Image(systemName: "link.circle.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.green)

                if let email = linkedEmail {
                    Text(email)
                        .font(.system(.caption, design: .rounded, weight: .medium))
                        .foregroundStyle(.secondary)
                } else {
                    Text("Linked Account")
                        .font(.system(.caption, design: .rounded, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            } else if hasPendingOutgoingRequest {
                Image(systemName: "clock.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.orange)

                Text("Link Request Sent")
                    .font(.system(.caption, design: .rounded, weight: .medium))
                    .foregroundStyle(.secondary)
            } else {
                Image(systemName: "person.crop.circle.badge.questionmark")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.gray)

                Text("Unlinked")
                    .font(.system(.caption, design: .rounded, weight: .medium))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(AppTheme.card)
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(
                            isLinked ? Color.green.opacity(0.3) :
                            hasPendingOutgoingRequest ? Color.orange.opacity(0.3) :
                            Color.gray.opacity(0.2),
                            lineWidth: 1.5
                        )
                )
        )
    }

    // MARK: - Nickname Edit Sheet

    private var nicknameEditSheet: some View {
        NavigationView {
            VStack(spacing: 20) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(isLinked ? "Nickname" : "Name")
                        .font(.system(.headline, design: .rounded, weight: .semibold))
                        .foregroundStyle(.primary)

                    if isLinked {
                        Text("Set a custom nickname for \(friend.name)")
                            .font(.system(.caption, design: .rounded))
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Edit the name for this friend")
                            .font(.system(.caption, design: .rounded))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                TextField(isLinked ? "Enter nickname" : "Enter name", text: $nicknameText)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .rounded))

                if isLinked {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Display Preference")
                            .font(.system(.subheadline, design: .rounded, weight: .medium))
                            .foregroundStyle(.secondary)

                        Picker("Display Preference", selection: $displayPreferenceSelection) {
                            Text("Default").tag(Optional<String>.none)
                            Text("Nickname").tag(Optional<String>.some("nickname"))
                            Text("Real Name").tag(Optional<String>.some("real_name"))
                        }
                        .pickerStyle(.segmented)
                    }
                }

                if FriendNameEditingLogic.shouldShowRemoveNickname(
                    isLinked: isLinked,
                    currentNickname: currentNickname
                ) {
                    Button(action: {
                        Haptics.selection()
                        Task {
                            await saveNickname(nil, preferNickname: false, displayPreference: nil)
                        }
                    }) {
                        HStack(spacing: 8) {
                            Image(systemName: "xmark.circle")
                                .font(.system(size: 16, weight: .semibold))

                            Text("Remove Nickname")
                                .font(.system(.body, design: .rounded, weight: .semibold))
                        }
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(
                            RoundedRectangle(cornerRadius: 12)
                                .fill(AppTheme.card)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12)
                                        .strokeBorder(Color.red.opacity(0.3), lineWidth: 1.5)
                                )
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(
                        isSavingNickname ||
                        !FriendNameEditingLogic.canSave(isLinked: isLinked, text: nicknameText)
                    )
                }

                Spacer()
            }
            .padding()
            .navigationTitle(isLinked ? "Edit Nickname" : "Edit Name")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        isEditingNickname = false
                    }
                    .disabled(isSavingNickname)
                }

                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        Haptics.selection()
                        Task {
                            let trimmed = nicknameText.trimmingCharacters(in: .whitespacesAndNewlines)
                            await saveNickname(trimmed.isEmpty ? nil : trimmed, preferNickname: preferNickname, displayPreference: displayPreferenceSelection)
                        }
                    }
                    .disabled(isSavingNickname)
                }
            }
        }
    }

    // MARK: - Helper Functions

    private func saveNickname(_ nickname: String?, preferNickname: Bool, displayPreference: String? = nil) async {
        isSavingNickname = true

        let normalizedNickname: String? = {
            guard var cleaned = nickname?.trimmingCharacters(in: .whitespacesAndNewlines), !cleaned.isEmpty else {
                return nil
            }
            if cleaned == "\"\"" || cleaned == "''" || cleaned == "\u{201C}\u{201D}" || cleaned == "\u{2018}\u{2019}" {
                return nil
            }
            if cleaned.count >= 2 {
                let first = cleaned.first
                let last = cleaned.last
                if (first == "\"" && last == "\"") ||
                   (first == "'" && last == "'") ||
                   (first == "\u{201C}" && last == "\u{201D}") ||
                   (first == "\u{2018}" && last == "\u{2019}") {
                    cleaned.removeFirst()
                    cleaned.removeLast()
                    cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
            guard !cleaned.isEmpty else { return nil }
            if cleaned.caseInsensitiveCompare(friend.name.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame {
                return nil
            }
            return cleaned
        }()

        do {
            let accountFriendMemberId = accountFriend?.memberId ?? friend.id
            if isLinked {
                try await store.updateFriendNickname(
                    memberId: accountFriendMemberId,
                    nickname: normalizedNickname
                )
                try await store.updateFriendPreferNickname(
                    memberId: accountFriendMemberId,
                    prefer: preferNickname
                )
                try await store.updateFriendDisplayPreference(
                    memberId: accountFriendMemberId,
                    preference: displayPreference
                )
            } else {
                try await store.renameUnlinkedFriend(
                    memberId: accountFriendMemberId,
                    to: nickname ?? ""
                )
            }

            await MainActor.run {
                // Trigger success haptic
                Haptics.notify(.success)

                isSavingNickname = false
                isEditingNickname = false
            }
        } catch {
            await MainActor.run {
                // Trigger error haptic
                Haptics.notify(.error)

                self.linkError = FriendNameEditingLogic.displayError(from: error)
                self.showErrorAlert = true
                self.isSavingNickname = false
            }
        }
    }

    private func addAsFriend() async {
        guard !isAddingFriend else { return }
        isAddingFriend = true
        let accountId = store.session?.account.id
        defer { isAddingFriend = false }
        do {
            try await store.addUnlinkedFriend(friend)
            guard !Task.isCancelled, store.session?.account.id == accountId else { return }
            Haptics.notify(.success)
        } catch {
            guard !Task.isCancelled, !(error is CancellationError), store.session?.account.id == accountId else { return }
            linkError = FriendNameEditingLogic.displayError(from: error)
            showErrorAlert = true
            Haptics.notify(.error)
        }
    }

    var body: some View {
        ZStack {
            ScrollView(showsIndicators: false) {
                VStack(spacing: AppMetrics.FriendDetail.verticalStackSpacing) {
                    // Hero balance card with gradient
                    LinkingOperationStatusView()
                    heroBalanceCard

                    // Tab selector
                    tabSelector

                    // Tab content
                    tabContent
                        .transition(.opacity)
                        .animation(.easeInOut(duration: 0.25), value: selectedTab)
                }
                .padding(.vertical, AppMetrics.FriendDetail.contentVerticalPadding)
            }
            .background(Color.clear)
        }
        .navigationTitle("Friend Details")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showAddExpense) {
            AddExpenseView(group: store.directExpenseTarget(for: friend))
                .environmentObject(store)
                .interactiveDismissDisabled()
                .presentationDragIndicator(.hidden)
        }
        .onAppear {
            if isFriend {
                selectedTab = .direct
            } else {
                selectedTab = .groups
            }
        }
        .onChange(of: friend.id) { oldValue, newValue in
            if isFriend {
                selectedTab = .direct
            } else {
                selectedTab = .groups
            }
        }
        .sheet(isPresented: $showShareSheet) {
            if let inviteLink = inviteLinkToShare {
                ShareSheet(items: [inviteLink.shareText, inviteLink.url])
            }
        }
        .sheet(isPresented: $isEditingNickname) {
            nicknameEditSheet
        }
        .alert("Error", isPresented: $showErrorAlert) {
            Button("OK", role: .cancel) { }
        } message: {
            if let error = linkError {
               if let suggestion = error.recoverySuggestion {
                   Text(error.errorDescription ?? "An error occurred") + Text("\n\n") + Text(suggestion)
               } else {
                   Text(error.errorDescription ?? "An error occurred")
               }
            } else {
               Text("An unknown error occurred.")
            }
        }
        .confirmationDialog("Delete Friend?", isPresented: $showDeleteConfirmation, titleVisibility: .visible) {
            Button("Delete \(friend.name)", role: .destructive) {
                Haptics.notify(.warning)
                Task {
                    do {
                        try await store.deleteFriend(friend)
                        handleBack()
                    } catch let error as PayBackError {
                        linkError = error
                        showErrorAlert = true
                    } catch {
                        linkError = .underlying(message: error.localizedDescription)
                        showErrorAlert = true
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            let isLinked = store.friendHasLinkedAccount(friend)
            var message = ""

            if isLinked {
                message = "Remove \(displayName) as a friend? Their account will remain, but your 1:1 expenses will be deleted."
            } else {
                message = "Delete \(displayName)? This will remove them from all your groups and expenses."
            }

            if !isSettled {
                message += "\n\nUnsettled balance: \(balanceOverview)."
            }

            return Text(message)
        }
    }

    // MARK: - Invite Link Methods

    private func generateInviteLink() async {
        isGeneratingInviteLink = true
        showSuccessMessage = false
        let accountId = store.session?.account.id
        defer { isGeneratingInviteLink = false }

        do {
            let inviteLink = try await store.generateInviteLink(forFriend: friend)
            guard !Task.isCancelled, store.session?.account.id == accountId else { return }

            await MainActor.run {
                // Trigger success haptic
                Haptics.notify(.success)

                self.inviteLinkToShare = inviteLink
                self.isGeneratingInviteLink = false

                withAnimation(AppAnimation.springy) {
                    self.showSuccessMessage = true
                }

                self.showShareSheet = true

                // Hide success message after 3 seconds
                Task {
                    try? await Task.sleep(nanoseconds: 3_000_000_000)
                    await MainActor.run {
                        withAnimation(AppAnimation.fade) {
                            self.showSuccessMessage = false
                        }
                    }
                }
            }
        } catch {
            await MainActor.run {
                // Trigger error haptic
                Haptics.notify(.error)

                if let paybackError = error as? PayBackError {
                    self.linkError = paybackError
                } else {
                    self.linkError = .networkUnavailable
                }
                self.showErrorAlert = true
                self.isGeneratingInviteLink = false
            }
        }
    }

    private func cancelLinkRequest() async {
        // Find the pending request for this friend
        guard let request = store.outgoingLinkRequests.first(where: {
            store.areSamePerson($0.targetMemberId, friend.id) && $0.status == .pending
        }) else {
            return
        }

        do {
            try await store.cancelLinkRequest(request)

            await MainActor.run {
                // Trigger selection haptic
                Haptics.selection()
            }
        } catch {
            await MainActor.run {
                // Trigger error haptic
                Haptics.notify(.error)

                self.linkError = .networkUnavailable
                self.showErrorAlert = true
            }
        }
    }



    // MARK: - Hero Balance Card

    private var heroBalanceCard: some View {
        VStack(spacing: AppMetrics.FriendDetail.heroCardSpacing) {
            // Avatar and name
            VStack(spacing: AppMetrics.FriendDetail.avatarNameSpacing) {
                AvatarView(name: friend.name, size: AppMetrics.FriendDetail.avatarSize, colorHex: friend.profileColorHex)

                // Name display with nickname support
                VStack(spacing: 4) {
                    Text(accountFriend?.displayName(preferNicknames: preferNicknames, preferWholeNames: preferWholeNames) ?? friend.name)
                        .font(.system(.title2, design: .rounded, weight: .bold))
                        .foregroundStyle(.primary)
                    if let secondary = accountFriend?.secondaryDisplayName(preferNicknames: preferNicknames, preferWholeNames: preferWholeNames) {
                        Text(secondary)
                            .font(.system(.subheadline, design: .rounded, weight: .medium))
                            .foregroundStyle(.secondary)
                    }

                    // Additional info: Original name (what you called them before linking)
                    if isLinked,
                       let originalName = accountFriend?.originalName,
                       !originalName.isEmpty,
                       originalName != friend.name {
                        Text("Original name: \(originalName)")
                            .font(.system(.caption, design: .rounded))
                            .foregroundStyle(.secondary.opacity(0.8))
                    }

                    // Additional info: Previous nickname (if changed)
                    if isLinked,
                       let originalNick = accountFriend?.originalNickname,
                       !originalNick.isEmpty,
                       originalNick != currentNickname {
                        Text("Previously known as: \(originalNick)")
                            .font(.system(.caption, design: .rounded))
                            .foregroundStyle(.secondary.opacity(0.8))
                    }
                }

                // Nickname edit button
                Button(action: {
                    Haptics.selection()
                    nicknameText = FriendNameEditingLogic.initialText(
                        currentNickname: currentNickname,
                        fallbackName: friend.name
                    )
                    preferNickname = accountFriend?.preferNickname ?? false
                    displayPreferenceSelection = accountFriend?.displayPreference
                    isEditingNickname = true
                }) {
                    HStack(spacing: 4) {
                        Image(systemName: "pencil")
                            .font(.system(size: 12, weight: .medium))
                        Text(isLinked ? "Edit Nickname" : "Edit Name")
                            .font(.system(.caption, design: .rounded, weight: .medium))
                    }
                    .foregroundStyle(AppTheme.brand)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(AppTheme.brand.opacity(0.1))
                    )
                }
                .buttonStyle(.plain)

                // Link status indicator
                linkStatusBadge
            }

                         // Balance display with gradient background
             VStack(spacing: AppMetrics.FriendDetail.balanceDisplaySpacing) {
                 if isSettled {
                     Text("All Settled")
                         .font(.system(.title3, design: .rounded, weight: .semibold))
                         .foregroundStyle(AppTheme.brand)
                 } else if hasMultipleCurrencies {
                     Text("Multiple currencies")
                         .font(.system(.title3, design: .rounded, weight: .semibold))
                         .foregroundStyle(.secondary)
                         .lineLimit(1)
                         .minimumScaleFactor(0.8)
                 } else {
                     HStack(spacing: AppMetrics.FriendDetail.balanceIconSpacing) {
                         Image(systemName: balanceIcon)
                             .font(.system(size: AppMetrics.FriendDetail.balanceIconSize, weight: .semibold))
                             .foregroundStyle(balanceColor)

                         VStack(alignment: .leading, spacing: AppMetrics.FriendDetail.balanceTextSpacing) {
                             Text(balanceText)
                                 .font(.system(.body, design: .rounded, weight: .medium))
                                 .foregroundStyle(.primary)

                             Text(balanceAmount)
                                 .font(.system(.title, design: .rounded, weight: .bold))
                                 .foregroundStyle(balanceColor)
                                 .lineLimit(1)
                                 .minimumScaleFactor(0.7)
                         }

                         Spacer()
                     }
                 }
             }
             .frame(maxWidth: .infinity)
             .padding(.horizontal, AppMetrics.FriendDetail.balanceHorizontalPadding)
             .padding(.vertical, AppMetrics.FriendDetail.balanceVerticalPadding)
             .background(
                 RoundedRectangle(cornerRadius: AppMetrics.FriendDetail.balanceCardCornerRadius)
                     .fill(AppTheme.card)
                     .overlay(
                         RoundedRectangle(cornerRadius: AppMetrics.FriendDetail.balanceCardCornerRadius)
                             .strokeBorder(
                                 LinearGradient(
                                     colors: [
                                         balanceColor.opacity(0.3),
                                         balanceColor.opacity(0.15),
                                         balanceColor.opacity(0.05)
                                     ],
                                     startPoint: .topLeading,
                                     endPoint: .bottomTrailing
                                 ),
                                 lineWidth: 2.5
                             )
                     )
             )

             // Invite link button for unlinked friends
             if isFriend {
                 if !isLinked && !hasPendingOutgoingRequest {
                     inviteLinkButton
                 }

                 // Cancel request button for pending requests
                 if hasPendingOutgoingRequest {
                     cancelRequestButton
                 }
             } else {
                 addFriendButtons
             }

             // Success message
             if showSuccessMessage {
                 successMessageView
             }
        }
        .padding(AppMetrics.FriendDetail.heroCardPadding)
        .background(
            RoundedRectangle(cornerRadius: AppMetrics.FriendDetail.heroCardCornerRadius)
                .fill(AppTheme.card)
                .overlay(
                    RoundedRectangle(cornerRadius: AppMetrics.FriendDetail.heroCardCornerRadius)
                        .stroke(
                            LinearGradient(
                                colors: gradientColors,
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: AppMetrics.FriendDetail.borderWidth
                        )
                )
        )
        .overlay(alignment: .topTrailing) {
            if isFriend {
                Button(action: {
                    Haptics.selection()
                    showDeleteConfirmation = true
                }) {
                    Image(systemName: "trash.circle.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(.white, .red)
                        .padding(12)
                        .shadow(radius: 2)
                }
            }
        }
        .shadow(color: AppTheme.brand.opacity(0.1), radius: AppMetrics.FriendDetail.heroCardShadowRadius, x: 0, y: AppMetrics.FriendDetail.heroCardShadowY)
          .padding(.horizontal, AppMetrics.FriendDetail.contentHorizontalPadding)
    }

    // MARK: - Tab Selector

    private var tabSelector: some View {
        HStack(spacing: 8) {
            ForEach(availableTabs) { tab in
                Button(action: {
                    Haptics.selection()
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
                        selectedTab = tab
                    }
                }) {
                    Text(tab.rawValue)
                        .font(.system(.body, design: .rounded, weight: .medium))
                        .foregroundStyle(selectedTab == tab ? .white : .primary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, AppMetrics.FriendDetail.tabVerticalPadding)
                        .background(
                            RoundedRectangle(cornerRadius: AppMetrics.FriendDetail.tabCornerRadius)
                                .fill(selectedTab == tab ? AppTheme.brand : AppTheme.card)
                                .overlay(
                                    RoundedRectangle(cornerRadius: AppMetrics.FriendDetail.tabCornerRadius)
                                        .strokeBorder(
                                            selectedTab == tab ? AppTheme.brand : AppTheme.brand.opacity(0.2),
                                            lineWidth: 2.5
                                        )
                                )
                        )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, AppMetrics.FriendDetail.contentHorizontalPadding)
    }

    // MARK: - Tab Content

    @ViewBuilder
    private var tabContent: some View {
        switch selectedTab {
        case .direct:
            DirectExpensesView(friend: friend, onExpenseTap: onExpenseSelected)
                .transition(.asymmetric(
                    insertion: .move(edge: .leading).combined(with: .opacity),
                    removal: .move(edge: .trailing).combined(with: .opacity)
                ))
        case .groups:
            GroupExpensesView(friend: friend, onExpenseTap: onExpenseSelected)
                .transition(.asymmetric(
                    insertion: .move(edge: .trailing).combined(with: .opacity),
                    removal: .move(edge: .leading).combined(with: .opacity)
                ))
        }
    }

}

// MARK: - Direct Expenses View

struct DirectExpensesView: View {
    @EnvironmentObject var store: AppStore
    let friend: GroupMember
    let onExpenseTap: ((Expense) -> Void)?

    init(friend: GroupMember, onExpenseTap: ((Expense) -> Void)? = nil) {
        self.friend = friend
        self.onExpenseTap = onExpenseTap
    }

    fileprivate var directExpenses: [Expense] {
        store.expenses(forFriend: friend)
    }

    var body: some View {
        VStack(spacing: AppMetrics.FriendDetail.contentSpacing) {
            if directExpenses.isEmpty {
                EmptyStateView("No Direct Expenses", systemImage: "creditcard", description: "Add an expense to get started")
            } else {
                VStack(spacing: AppMetrics.FriendDetail.expenseCardSpacing) {
                    ForEach(directExpenses) { expense in
                        DirectExpenseCard(expense: expense, friend: friend, onTap: onExpenseTap)
                    }
                }
            }
        }
        .padding(.horizontal, AppMetrics.FriendDetail.contentHorizontalPadding)
        .padding(.top, AppMetrics.FriendDetail.contentTopPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
    }


}

// MARK: - Group Expenses View

struct GroupExpensesView: View {
    @EnvironmentObject var store: AppStore
    let friend: GroupMember
    let onExpenseTap: ((Expense) -> Void)?

    init(friend: GroupMember, onExpenseTap: ((Expense) -> Void)? = nil) {
        self.friend = friend
        self.onExpenseTap = onExpenseTap
    }

    private var groupExpenses: [SpendingGroup: [Expense]] {
        var result: [SpendingGroup: [Expense]] = [:]

        for group in store.groups {
            // Skip direct groups - those are handled separately
            guard !(group.isDirect ?? false) else {
                continue
            }

            // A converted group can still contain older direct expenses.
            let expenses = store.expenses(in: group.id)
                .filter { expense in
                    store.isGroupExpense(expense) &&
                        FriendExpenseIdentity(store: store, expense: expense, friend: friend).involvesFriend
                }

            if !expenses.isEmpty {
                result[group] = expenses
            }
        }

        return result
    }

    var body: some View {
        VStack(spacing: AppMetrics.FriendDetail.contentSpacing) {
            if groupExpenses.isEmpty {
                EmptyStateView("No Group Expenses", systemImage: "person.3", description: "No shared expenses in groups yet")
            } else {
                VStack(spacing: AppMetrics.FriendDetail.groupSectionSpacing) {
                    ForEach(groupExpenses.keys.sorted(by: { $0.name < $1.name }), id: \.id) { group in
                        GroupExpensesSection(
                            group: group,
                            expenses: groupExpenses[group] ?? [],
                            friend: friend,
                            onExpenseTap: onExpenseTap
                        )
                    }
                }
            }
        }
        .padding(.horizontal, AppMetrics.FriendDetail.contentHorizontalPadding)
        .padding(.top, AppMetrics.FriendDetail.contentTopPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Supporting Views

/// Every financial row is interpreted in the scope supplied by its expense owner.
/// The same projection drives list inclusion, payer direction and both card summaries.
@MainActor
struct FriendExpenseIdentity {
    let store: AppStore
    let expense: Expense
    let friend: GroupMember

    func isMe(_ memberId: UUID) -> Bool {
        store.isMe(memberId, in: expense)
    }

    func isFriend(_ memberId: UUID) -> Bool {
        store.isFriendMember(memberId, friendId: friend.id,
                             accountFriendMemberId: friend.accountFriendMemberId, in: expense)
    }

    var involvesFriend: Bool {
        store.expenseInvolves(friend: friend, in: expense)
    }

    var payerName: String {
        if isFriend(expense.paidByMemberId) { return friend.name }
        return store.participantDisplayName(memberId: expense.paidByMemberId, in: expense)
    }

    var friendSplitSummary: IdentitySplitSummary {
        SettlementAmountLogic.identitySummary(for: expense, matchesIdentity: isFriend)
    }

    var mySplitSummary: IdentitySplitSummary {
        SettlementAmountLogic.identitySummary(for: expense, matchesIdentity: isMe)
    }

    var relevantSplitSummary: IdentitySplitSummary {
        isMe(expense.paidByMemberId) ? friendSplitSummary : mySplitSummary
    }
}

struct DirectExpenseCard: View {
    @EnvironmentObject var store: AppStore
    let expense: Expense
    let friend: GroupMember
    let onTap: ((Expense) -> Void)?

    private var identity: FriendExpenseIdentity {
        FriendExpenseIdentity(store: store, expense: expense, friend: friend)
    }

    private func isMe(_ memberId: UUID) -> Bool { identity.isMe(memberId) }

    private func isFriend(_ memberId: UUID) -> Bool { identity.isFriend(memberId) }

    private var friendSplitSummary: IdentitySplitSummary {
        identity.friendSplitSummary
    }

    private var mySplitSummary: IdentitySplitSummary {
        identity.mySplitSummary
    }

    private var relevantSplitSummary: IdentitySplitSummary {
        identity.relevantSplitSummary
    }

    private var isRelevantSplitSettled: Bool {
        relevantSplitSummary.isFullySettled
    }

    private var primaryAmount: Double {
        relevantSplitSummary.relationshipAmount
    }

    private var relationshipText: String {
        if isMe(expense.paidByMemberId) {
            return isRelevantSplitSettled ? "\(friend.name) paid \(currency(primaryAmount))" : "\(friend.name) owes me \(currency(primaryAmount))"
        }
        return isRelevantSplitSettled ? "You paid \(currencyPositive(primaryAmount))" : "You owe \(identity.payerName) \(currencyPositive(primaryAmount))"
    }

    private var groupedIndividualContextText: String? {
        guard store.resolvedContextKind(for: expense) == .groupedIndividual else { return nil }

        let otherNames = expense.involvedMemberIds.compactMap { memberId -> String? in
            guard !isMe(memberId), !isFriend(memberId) else { return nil }
            let name = store.participantDisplayName(memberId: memberId, in: expense)
            return name == "Participant" ? nil : name
        }

        guard let firstName = otherNames.first else { return nil }
        if otherNames.count == 1 {
            return "with \(firstName)"
        }
        return "with \(firstName) and \(otherNames.count - 1) other"
    }

    var body: some View {
        let content = VStack(spacing: AppMetrics.FriendDetail.expenseCardInternalSpacing) {
            HStack {
                GroupIcon(name: expense.description)
                    .frame(width: AppMetrics.FriendDetail.expenseIconSize, height: AppMetrics.FriendDetail.expenseIconSize)
                    .opacity(isRelevantSplitSettled ? 0.6 : 1.0)

                VStack(alignment: .leading, spacing: AppMetrics.FriendDetail.expenseTextSpacing) {
                    Text(expense.description)
                        .font(.system(.body, design: .rounded, weight: .medium))
                        .foregroundStyle(isRelevantSplitSettled ? .secondary : .primary)
                        .strikethrough(isRelevantSplitSettled)

                    Text(expense.date, style: .date)
                        .font(.system(.caption, design: .rounded))
                        .foregroundStyle(.secondary)
                }

                Spacer()

                VStack(alignment: .trailing, spacing: AppMetrics.FriendDetail.expenseAmountSpacing) {
                    Text(ExpenseMoneyText.format(primaryAmount, currencyCode: expense.currencyCode))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .font(.system(.body, design: .rounded, weight: .semibold))
                        .foregroundStyle(isRelevantSplitSettled ? .secondary : .primary)

                    Text(relationshipText)
                        .font(.system(.caption, design: .rounded, weight: .medium))
                        .foregroundStyle(isMe(expense.paidByMemberId) ? .green : .red)

                    if let groupedIndividualContextText {
                        Text(groupedIndividualContextText)
                            .font(.system(.caption2, design: .rounded, weight: .medium))
                            .foregroundStyle(.secondary)
                    } else if isRelevantSplitSettled {
                        HStack(spacing: 4) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(.green)
                            Text("Settled")
                                .font(.system(.caption2, design: .rounded, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .padding(AppMetrics.FriendDetail.expenseCardPadding)
        .background(AppTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: AppMetrics.FriendDetail.expenseCardCornerRadius))
        .overlay(
            RoundedRectangle(cornerRadius: AppMetrics.FriendDetail.expenseCardCornerRadius)
                .strokeBorder(AppTheme.brand.opacity(0.1), lineWidth: 2.5)
        )
        .contentShape(RoundedRectangle(cornerRadius: AppMetrics.FriendDetail.expenseCardCornerRadius))

        if let onTap {
            Button(action: { onTap(expense) }) {
                content
            }
            .buttonStyle(.plain)
        } else {
            NavigationLink(destination: ExpenseDetailView(expense: expense)) {
                content
            }
            .buttonStyle(.plain)
        }
    }

    private func currency(_ amount: Double) -> String {
        ExpenseMoneyText.format(amount, currencyCode: expense.currencyCode)
    }

    private func currencyPositive(_ amount: Double) -> String {
        ExpenseMoneyText.format(abs(amount), currencyCode: expense.currencyCode)
    }

    private func memberName(for id: UUID) -> String {
        if isMe(id) { return "You" }
        return store.participantDisplayName(memberId: id, in: expense)
    }
}

struct GroupExpensesSection: View {
    @EnvironmentObject var store: AppStore
    let group: SpendingGroup
    let expenses: [Expense]
    let friend: GroupMember
    let onExpenseTap: ((Expense) -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: AppMetrics.FriendDetail.groupSectionInternalSpacing) {
            HStack {
                Text(store.groupDisplayName(group))
                    .font(.system(.headline, design: .rounded, weight: .semibold))
                    .foregroundStyle(AppTheme.brand)

                Spacer()

                Text("\(expenses.count) expense\(expenses.count == 1 ? "" : "s")")
                    .font(.system(.caption, design: .rounded))
                    .foregroundStyle(.secondary)
            }

            LazyVStack(spacing: AppMetrics.FriendDetail.groupExpenseSpacing) {
                ForEach(expenses) { expense in
                    if let onExpenseTap {
                        Button(action: { onExpenseTap(expense) }) {
                            GroupExpenseRow(expense: expense, friend: friend)
                        }
                        .buttonStyle(.plain)
                    } else {
                        NavigationLink(destination: ExpenseDetailView(expense: expense)) {
                            GroupExpenseRow(expense: expense, friend: friend)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(AppMetrics.FriendDetail.groupSectionPadding)
        .background(AppTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: AppMetrics.FriendDetail.groupSectionCornerRadius))
        .overlay(
            RoundedRectangle(cornerRadius: AppMetrics.FriendDetail.groupSectionCornerRadius)
                .strokeBorder(AppTheme.brand.opacity(0.1), lineWidth: 2.5)
        )
    }
}

struct GroupExpenseRow: View {
    @EnvironmentObject var store: AppStore
    let expense: Expense
    let friend: GroupMember

    private var identity: FriendExpenseIdentity {
        FriendExpenseIdentity(store: store, expense: expense, friend: friend)
    }

    private func isMe(_ memberId: UUID) -> Bool { identity.isMe(memberId) }

    private func isFriend(_ memberId: UUID) -> Bool { identity.isFriend(memberId) }

    private var friendSplitSummary: IdentitySplitSummary {
        identity.friendSplitSummary
    }

    private var mySplitSummary: IdentitySplitSummary {
        identity.mySplitSummary
    }

    private var relevantSplitSummary: IdentitySplitSummary {
        identity.relevantSplitSummary
    }

    private var isRelevantSplitSettled: Bool {
        relevantSplitSummary.isFullySettled
    }

    var body: some View {
        HStack(spacing: AppMetrics.FriendDetail.groupExpenseRowSpacing) {
            GroupIcon(name: expense.description)
                .frame(width: AppMetrics.FriendDetail.groupExpenseIconSize, height: AppMetrics.FriendDetail.groupExpenseIconSize)
                .opacity(isRelevantSplitSettled ? 0.6 : 1.0)

            VStack(alignment: .leading, spacing: AppMetrics.FriendDetail.groupExpenseTextSpacing) {
                Text(expense.description)
                    .font(.system(.body, design: .rounded, weight: .medium))
                    .foregroundStyle(isRelevantSplitSettled ? .secondary : .primary)
                    .strikethrough(isRelevantSplitSettled)

                Text(expense.date, style: .date)
                    .font(.system(.caption, design: .rounded))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            VStack(alignment: .trailing, spacing: AppMetrics.FriendDetail.groupExpenseAmountSpacing) {
                Text(ExpenseMoneyText.format(expense.totalAmount, currencyCode: expense.currencyCode))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .font(.system(.body, design: .rounded, weight: .semibold))
                    .foregroundStyle(isRelevantSplitSettled ? .secondary : .primary)

                // Show the relationship between current user and friend
                if isMe(expense.paidByMemberId) {
                    if friendSplitSummary.hasMatchingSplits {
                        if friendSplitSummary.isFullySettled {
                            HStack(spacing: 4) {
                                Text("\(friend.name) paid \(currency(friendSplitSummary.relationshipAmount))")
                                    .font(.system(.caption, design: .rounded, weight: .medium))
                                    .foregroundStyle(.secondary)
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.green)
                            }
                        } else {
                            Text("\(friend.name) owes \(currency(friendSplitSummary.relationshipAmount))")
                                .font(.system(.caption, design: .rounded, weight: .medium))
                                .foregroundStyle(.green)
                        }
                    }
                } else if isFriend(expense.paidByMemberId) {
                    if mySplitSummary.hasMatchingSplits {
                        if mySplitSummary.isFullySettled {
                            HStack(spacing: 4) {
                                Text("You paid \(currencyPositive(mySplitSummary.relationshipAmount))")
                                    .font(.system(.caption, design: .rounded, weight: .medium))
                                    .foregroundStyle(.secondary)
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.green)
                            }
                        } else {
                            Text("You owe \(currencyPositive(mySplitSummary.relationshipAmount))")
                                .font(.system(.caption, design: .rounded, weight: .medium))
                                .foregroundStyle(.red)
                        }
                    }
                }
            }
        }
        .padding(.vertical, AppMetrics.FriendDetail.groupExpenseRowPadding)
    }

    private func currency(_ amount: Double) -> String {
        ExpenseMoneyText.format(amount, currencyCode: expense.currencyCode)
    }

    private func currencyPositive(_ amount: Double) -> String {
        ExpenseMoneyText.format(abs(amount), currencyCode: expense.currencyCode)
    }

    private func memberName(for id: UUID) -> String {
        store.participantDisplayName(memberId: id, in: expense)
    }
}

// MARK: - Share Sheet

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {
        // No update needed
    }
}
