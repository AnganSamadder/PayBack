import SwiftUI
import UIKit

struct RootTabLayout: Equatable {
    static let addDiameter: CGFloat = 64
    let hasSideControls: Bool

    init(insets: EdgeInsets = EdgeInsets()) {
        // In portrait a side rail occupies the leading or trailing safe area.
        hasSideControls = insets.leading > 0 || insets.trailing > 0
    }

    var tabs: [RootTab] { RootTab.allCases.filter { !hasSideControls || $0 != .fabSpacer } }
    var addBottomPadding: CGFloat { hasSideControls ? 8 : 50 }
    var contentBottomPadding: CGFloat { hasSideControls ? Self.addDiameter + 2 * addBottomPadding : 0 }
    var raisedButtonClearance: CGFloat { hasSideControls ? 0 : 44 }
}

extension EnvironmentValues {
    @Entry var rootTabLayout = RootTabLayout()
}

struct RootView: View {
    @EnvironmentObject var store: AppStore
    @Binding var pendingInviteToken: UUID?

    @State private var tabNavigationState = TabNavigationState()
    @State private var tabLayout = RootTabLayout()
    @State private var showAddOverlay: Bool = false
    @State private var showReceipt = false
    @State private var showPurchases = false
    @State private var selectedGroupForNewExpense: SpendingGroup?
    @State private var backgroundSnapshot: UIImage?
    @State private var showPickerUI: Bool = false
    @State private var circleSize = RootTabLayout.addDiameter
    @State private var showExpandingCircle: Bool = false
    @State private var showInviteClaim: Bool = false
    @State private var inviteTokenToShow: UUID?

    var body: some View {
        let isAddingExpense = showAddOverlay || selectedGroupForNewExpense != nil
        ZStack {
            VStack(spacing: 0) {
                TabView(selection: selectedTabBinding) {
                    FriendsTabView(
                        path: $tabNavigationState.friendsPath,
                        selectedRootTab: selectedTabBinding,
                        rootResetToken: tabNavigationState.friendsRootResetToken
                    )
                        .environmentObject(store)
                        .tabItem {
                            Image(systemName: "person.2")
                            Text("Friends")
                        }
                        .tag(RootTab.friends.rawValue)

                    GroupsTabView(
                        path: $tabNavigationState.groupsPath,
                        selectedRootTab: selectedTabBinding,
                        rootResetToken: tabNavigationState.groupsRootResetToken
                    )
                        .environmentObject(store)
                        .tabItem {
                            Image(systemName: "person.3")
                            Text("Groups")
                        }
                        .tag(RootTab.groups.rawValue)

                    // Only the bottom tab bar needs a gap for the Add button.
                    if !tabLayout.hasSideControls {
                        Color.clear
                            .tabItem { Text("") }
                            .tag(RootTab.fabSpacer.rawValue)
                    }

                    ActivityView(
                        path: $tabNavigationState.activityPath,
                        selectedSegment: $tabNavigationState.activitySegment,
                        rootResetToken: tabNavigationState.activityRootResetToken
                    )
                        .environmentObject(store)
                        .tabItem {
                            Image(systemName: "clock.arrow.circlepath")
                            Text("Activity")
                        }
                        .tag(RootTab.activity.rawValue)

                    ProfileView(
                        path: $tabNavigationState.profilePath,
                        rootResetToken: tabNavigationState.profileRootResetToken
                    )
                        .environmentObject(store)
                        .tabItem {
                            Image(systemName: "person.circle")
                            Text("Profile")
                        }
                        .tag(RootTab.profile.rawValue)
                }
                .environment(\.rootTabLayout, tabLayout)
                .background(
                    TabBarReselectObserver(onTabTap: handleTabTap)
                        .frame(width: 0, height: 0)
                )
            }
            .padding(.bottom, tabLayout.contentBottomPadding)
            .allowsHitTesting(!isAddingExpense)
            .accessibilityHidden(isAddingExpense)

            // Keep the expansion origin, but remove the button behind the picker and keyboard.
            VStack {
                Spacer()
                Color.clear
                    .frame(width: RootTabLayout.addDiameter, height: RootTabLayout.addDiameter)
                    .anchorPreference(key: FABBoundsKey.self, value: .bounds) { $0 }
                    .overlay {
                        if !isAddingExpense { AddFAB(action: openAdd) }
                    }
            }
            .allowsHitTesting(!isAddingExpense)
            .padding(.bottom, tabLayout.addBottomPadding)

            // Teal background + picker are attached via overlay on the ZStack below

            // Keep the snapshot out of layout when the keyboard reduces the available height.
            if selectedGroupForNewExpense != nil, let snapshot = backgroundSnapshot {
                Color.clear
                    .overlay { Image(uiImage: snapshot).resizable().scaledToFill() }
                    .clipped()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .ignoresSafeArea()
                    .zIndex(1)
            }

            // AddExpenseView on top
            if let group = selectedGroupForNewExpense {
                AddExpenseView(group: group, onClose: {
                    withAnimation(AppAnimation.fade) {
                        selectedGroupForNewExpense = nil
                        backgroundSnapshot = nil
                    }
                })
                    .environmentObject(store)
                    // Mark the entire panel as modal so its toolbar and scroller are peers.
                    .accessibilityElement(children: .contain)
                    .accessibilityAddTraits(.isModal)
                    .transition(.opacity.animation(.easeInOut(duration: 0.2)))
                    .zIndex(3)
            }
        }
        .overlayPreferenceValue(FABBoundsKey.self) { anchor in
            GeometryReader { proxy in
                // Resolve FAB center in this proxy's coordinate space
                let center: CGPoint = {
                    if let anchor {
                        let rect: CGRect = proxy[anchor]
                        return CGPoint(x: rect.midX, y: rect.midY)
                    } else {
                        return CGPoint(x: proxy.size.width / 2, y: proxy.size.height / 2)
                    }
                }()
                ZStack {
                    // Full screen background to fill safe areas - during TargetPicker and transition to AddExpenseView
                    if showAddOverlay && (showPickerUI || selectedGroupForNewExpense != nil) {
                        AppTheme.chooseTargetBackground
                            .ignoresSafeArea()
                            .zIndex(-1)
                    }
                    if showAddOverlay && selectedGroupForNewExpense == nil && showExpandingCircle {
                        // Expanding circle from FAB center - show immediately when overlay appears
                        ZStack {
                            // Outer turquoise circle
                            Circle()
                                .fill(AppTheme.brand)
                                .frame(width: circleSize, height: circleSize)
                                .opacity(showExpandingCircle ? 1 : 0)
                                .animation(.easeOut(duration: 0.2), value: showExpandingCircle)

                            // Inner circle (smaller) - black in dark mode, white in light mode
                            Circle()
                                .fill(AppTheme.expandingCircleInnerColor)
                                .frame(width: circleSize * 0.85, height: circleSize * 0.85)
                                .opacity(showExpandingCircle ? 1 : 0)
                                .animation(.easeOut(duration: 0.3).delay(0.1), value: showExpandingCircle)
                        }
                        .position(x: center.x, y: center.y)
                        .ignoresSafeArea()
                        .onAppear {
                            let diagonal = sqrt(proxy.size.width * proxy.size.width + proxy.size.height * proxy.size.height)
                            let diameter = diagonal * 2.2
                            withAnimation(.spring(response: 0.8, dampingFraction: 0.8)) { circleSize = diameter }

                            // Hide circle after animation completes, with extra time for fade-out
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                                showExpandingCircle = false
                            }
                        }
                    }

                    if showAddOverlay && showPickerUI {
                        TargetPicker(
                            onClose: closeAdd,
                            onReceipt: {
                                closeAdd()
                                backgroundSnapshot = nil
                                showReceipt = true
                            },
                            onPurchases: {
                                closeAdd()
                                backgroundSnapshot = nil
                                showPurchases = true
                            },
                            onSelectGroup: { group in
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    showPickerUI = false
                                    showAddOverlay = false
                                    selectedGroupForNewExpense = group
                                }
                            },
                            onSelectFriend: { friend in
                                let g = store.directExpenseTarget(for: friend)
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    showPickerUI = false
                                    showAddOverlay = false
                                    selectedGroupForNewExpense = g
                                }
                            },
                            onSelectFriends: { friends in
                                let group = store.groupedIndividualDraftGroup(with: friends)
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    showPickerUI = false
                                    showAddOverlay = false
                                    selectedGroupForNewExpense = group
                                }
                            }
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .accessibilityElement(children: .contain)
                        .accessibilityAddTraits(.isModal)
                        .transition(.opacity.animation(.easeInOut(duration: 0.2)))
                    }
                }
            }
        }
        .statusBarHidden(true)
        .ignoresSafeArea(.container, edges: showAddOverlay || tabLayout.hasSideControls ? [] : .bottom)
        .onGeometryChange(for: RootTabLayout.self) { proxy in
            RootTabLayout(insets: proxy.safeAreaInsets)
        } action: { tabLayout = $0 }
        // keep preference available; circle rendered inside ZStack above
        .sheet(isPresented: $showReceipt) { ReceiptIntakeView() }
        .sheet(isPresented: $showPurchases) { PurchaseInboxView() }
        .sheet(isPresented: $showInviteClaim) {
            if let tokenId = inviteTokenToShow {
                InviteLinkClaimView(tokenId: tokenId)
                    .environmentObject(store)
            }
        }
        .onChange(of: pendingInviteToken) { oldValue, newValue in
            if let tokenId = newValue {
                #if DEBUG
                print("[RootView] Handling pending invite token: \(tokenId)")
                #endif

                // Set the token to show and present the sheet
                inviteTokenToShow = tokenId
                showInviteClaim = true

                // Clear the pending token
                pendingInviteToken = nil
            }
        }
        .onChange(of: store.session?.account.id) { _, _ in
            resetAccountScopedPresentation()
        }
        .onChange(of: store.dataEpoch) { _, _ in
            resetAccountScopedPresentation()
        }
        .onAppear {
            // Handle any pending token when view appears
            if let tokenId = pendingInviteToken {
                #if DEBUG
                print("[RootView] Handling pending invite token on appear: \(tokenId)")
                #endif

                inviteTokenToShow = tokenId
                showInviteClaim = true
                pendingInviteToken = nil
            }
        }
    }

    private func openAdd() {
        backgroundSnapshot = captureWindowSnapshot()
        showPickerUI = false
        circleSize = RootTabLayout.addDiameter
        showExpandingCircle = true
        withAnimation(.spring(response: 0.5, dampingFraction: 0.9)) { showAddOverlay = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            withAnimation(AppAnimation.fade) { showPickerUI = true }
        }
    }

    private func closeAdd() {
        withAnimation(AppAnimation.quick) {
            showPickerUI = false
            showAddOverlay = false
            showExpandingCircle = false
        }
        circleSize = RootTabLayout.addDiameter
    }

    private func resetAccountScopedPresentation() {
        tabNavigationState.resetAllToRoot()
        showReceipt = false
        showPurchases = false
        showAddOverlay = false
        showPickerUI = false
        showExpandingCircle = false
        selectedGroupForNewExpense = nil
        backgroundSnapshot = nil
        showInviteClaim = false
        inviteTokenToShow = nil
        circleSize = RootTabLayout.addDiameter
    }

    private func captureWindowSnapshot() -> UIImage? {
        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
              let window = scene.windows.first(where: { $0.isKeyWindow }) else { return nil }
        let renderer = UIGraphicsImageRenderer(bounds: window.bounds)
        return renderer.image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: false)
        }
    }

    private var selectedTabBinding: Binding<Int> {
        Binding(
            get: { tabNavigationState.selectedTab.rawValue },
            set: { newValue in
                guard let newTab = RootTab(rawValue: newValue), newTab != .fabSpacer else {
                    return
                }
                tabNavigationState.selectedTab = newTab
            }
        )
    }

    private func handleTabTap(index: Int, isReselect: Bool) {
        let tabs = tabLayout.tabs
        guard tabs.indices.contains(index) else { return }
        let tappedTab = tabs[index]

        if isReselect {
            switch tappedTab {
            case .friends:
                tabNavigationState.resetFriendsToRoot()
            case .groups:
                tabNavigationState.resetGroupsToRoot()
            case .activity:
                tabNavigationState.resetActivityToRoot()
            case .profile:
                tabNavigationState.resetProfileToRoot()
            case .fabSpacer:
                break
            }
        }
    }
}

// PreferenceKey to pass the FAB's bounds anchor to the overlay
private struct FABBoundsKey: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = value ?? nextValue()
    }
}

private struct AddFAB: View {
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(AppTheme.brand)
                    .frame(width: RootTabLayout.addDiameter, height: RootTabLayout.addDiameter)
                    .shadow(color: AppTheme.brand.opacity(0.35), radius: 8, y: 4)
                Image(systemName: "plus")
                    .font(.system(size: 28, weight: .bold))
                    .foregroundStyle(AppTheme.plusIconColor)
            }
        }
        .accessibilityLabel("Add")
    }
}


private struct TargetPicker: View {
    @EnvironmentObject var store: AppStore
    let onClose: () -> Void
    let onReceipt: () -> Void
    let onPurchases: () -> Void
    let onSelectGroup: (SpendingGroup) -> Void
    let onSelectFriend: (GroupMember) -> Void
    let onSelectFriends: ([GroupMember]) -> Void
    @State private var isSelectingPeople = false
    @State private var selectedFriendIds: Set<UUID> = []

    @Environment(\.dynamicTypeSize) private var textSize

    private var groups: [SpendingGroup] { store.groups.filter { $0.isDirect != true } }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(isSelectingPeople ? "Select people" : "Add expense")
                    .font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Spacer()
                if isSelectingPeople {
                    Button("Cancel") {
                        isSelectingPeople = false
                        selectedFriendIds.removeAll()
                    }.frame(minHeight: 44)
                } else {
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.body.bold())
                            .padding(8)
                            .background(.primary.opacity(0.1), in: Circle())
                            .frame(minWidth: 44, minHeight: 44)
                    }.accessibilityLabel("Close")
                }
            }
            .padding(.horizontal).padding(.top, 14)

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if isSelectingPeople {
                        Text("Choose at least two friends. You’re included.")
                            .font(.subheadline)
                    } else if directExpenseTargets.isEmpty && groups.isEmpty {
                        Text("Add a friend or join a group to split an expense.")
                    } else {
                        Label(DeviceSplitAssistant.isAvailable
                            ? "Choose who’s sharing, then enter a total and split with AI or by hand."
                            : "Choose who’s sharing, then enter a total and describe the split or enter amounts.",
                              systemImage: "sparkles")
                            .font(.subheadline.weight(.medium))
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.bottom, 4)
                    }
                    // Friends section (cards on white background)
                    if !directExpenseTargets.isEmpty {
                        if !isSelectingPeople {
                            textSize.purchaseRow(spacing: 4) {
                                SectionHeader(text: "Friends")
                                if AppConfig.groupedIndividualCreationEnabled && directExpenseTargets.count > 1 {
                                    if !textSize.isAccessibilitySize { Spacer() }
                                    Button { isSelectingPeople = true } label: {
                                        Label("Select People", systemImage: "person.2.badge.plus")
                                            .font(.subheadline.weight(.semibold))
                                            .padding(.horizontal, 12).padding(.vertical, 7)
                                            .background(.primary.opacity(0.1), in: Capsule())
                                            .frame(minHeight: 44)
                                    }
                                }
                            }
                        }
                        VStack(spacing: 12) {
                            ForEach(directExpenseTargets) { m in
                                Button {
                                    if isSelectingPeople {
                                        if selectedFriendIds.contains(m.id) {
                                            selectedFriendIds.remove(m.id)
                                        } else {
                                            selectedFriendIds.insert(m.id)
                                        }
                                    } else {
                                        onSelectFriend(m)
                                    }
                                } label: {
                                    HStack(spacing: 12) {
                                        AvatarView(name: m.name)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(m.name)
                                                .font(.headline)
                                                .foregroundStyle(.primary)
                                            if isSelectingPeople {
                                                Text(selectedFriendIds.contains(m.id) ? "Selected" : "Tap to add")
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                        Spacer()
                                        if isSelectingPeople {
                                            Image(systemName: selectedFriendIds.contains(m.id) ? "checkmark.circle.fill" : "circle")
                                                .font(.system(size: 20, weight: .semibold))
                                                .foregroundStyle(
                                                    selectedFriendIds.contains(m.id)
                                                        ? PurchaseStyle.ink
                                                        : Color.secondary
                                                )
                                        }
                                    }
                                    .padding(.horizontal)
                                    .padding(.vertical, 11)
                                    .background(AppTheme.card)
                                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                                }
                            }
                        }
                    }

                    // Groups section (cards on white background)
                    if !isSelectingPeople && !groups.isEmpty {
                        SectionHeader(text: "Groups").padding(.top, 8)
                        VStack(spacing: 12) {
                            ForEach(groups) { g in
                                Button { onSelectGroup(g) } label: {
                                    HStack(spacing: 12) {
                                        GroupIcon(name: g.name)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(g.name).font(.headline).foregroundStyle(.primary)
                                            Text("\(g.members.count) members").font(.caption).foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                    }
                                    .padding(.horizontal)
                                    .padding(.vertical, 11)
                                    .background(AppTheme.card)
                                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                                }
                            }
                        }
                    }
                }
                .padding(.vertical, 10)
                .padding(.horizontal)
            }

            if isSelectingPeople {
                Button(action: confirmSelectedFriends) {
                    Text("Continue").font(.headline).frame(maxWidth: .infinity, minHeight: 52)
                        .background(AppTheme.card, in: RoundedRectangle(cornerRadius: 16))
                }
                .disabled(selectedFriendIds.count < 2)
                .opacity(selectedFriendIds.count < 2 ? 0.55 : 1)
                .padding()
            } else {
                Button(action: onReceipt) {
                    HStack(spacing: 14) {
                        if !textSize.isAccessibilitySize { PurchaseSymbol(name: "receipt") }
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Split a receipt").font(.headline)
                            Text("Choose a photo, paste an order or enter items.")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.secondary)
                    }
                    .multilineTextAlignment(.leading)
                    .purchaseCard()
                }
                .accessibilityIdentifier("add.receipt")
                .padding(.horizontal)
                Button(action: onPurchases) {
                    Label("Bank purchases", systemImage: "creditcard")
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityIdentifier("add.purchases")
                .padding(.horizontal).padding(.vertical, 12)
            }
        }
        .foregroundStyle(.primary)
        .buttonStyle(.plain)
    }

    private var directExpenseTargets: [GroupMember] {
        store.confirmedFriends
    }

    private func confirmSelectedFriends() {
        let selectedFriends = directExpenseTargets.filter { selectedFriendIds.contains($0.id) }
        guard selectedFriends.count >= 2 else { return }
        onSelectFriends(selectedFriends)
    }
}

private struct SectionHeader: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.headline)
            .accessibilityAddTraits(.isHeader)
            .padding(.horizontal, 4)
    }
}
