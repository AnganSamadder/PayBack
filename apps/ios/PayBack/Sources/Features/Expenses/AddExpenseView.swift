import SwiftUI

enum SplitMode: String, CaseIterable, Identifiable {
    case equal = "Equal"
    case percent = "Percent"
    case shares = "Shares"
    case itemized = "Receipt"
    case manual = "Manual"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .equal: return "equal"
        case .percent: return "percent"
        case .shares: return "chart.pie.fill"
        case .itemized: return "receipt"
        case .manual: return "pencil"
        }
    }

    var shortLabel: String {
        switch self {
        case .equal: return "="
        case .percent: return "%"
        case .shares: return "÷"
        case .itemized: return "📃"
        case .manual: return "✎"
        }
    }
}

private enum AddExpenseAlert: Identifiable {
    case duplicateExpense
    case cannotSave(message: String)

    var id: String {
        switch self {
        case .duplicateExpense:
            return "duplicateExpense"
        case .cannotSave(let message):
            return "cannotSave-\(message)"
        }
    }

    var title: String {
        switch self {
        case .duplicateExpense: return "Duplicate Expense?"
        case .cannotSave: return "Can't Save Yet"
        }
    }

    var message: String {
        switch self {
        case .duplicateExpense:
            return "This looks like a duplicate of an existing expense in this group. Are you sure you want to save it?"
        case .cannotSave(let message):
            return message
        }
    }
}

/// A retry must use the same expense and split IDs, including a synthesized zero-share payer.
struct ExpenseSaveIdentity {
    let id = UUID()
    private let splitIDs: [UUID: UUID]

    init(members: [GroupMember]) {
        splitIDs = Dictionary(members.map { ($0.id, UUID()) }, uniquingKeysWith: { first, _ in first })
    }

    func rows(for selection: [ExpenseSplit], payerID: UUID) -> [ExpenseSplit]? {
        guard selection.contains(where: { $0.memberId == payerID }) else { return nil }
        var rows: [ExpenseSplit] = []
        for split in selection {
            guard let id = splitIDs[split.memberId] else { return nil }
            // Settlement acts on debtors only. The payer has already paid their own share.
            rows.append(ExpenseSplit(id: id, memberId: split.memberId, amount: split.amount,
                                     isSettled: split.memberId == payerID || split.isSettled))
        }
        return rows
    }
}

struct AddExpenseView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) var dismiss
    @AppStorage("confirmPromptOnSwipeUpAddExpense") private var confirmPromptOnSwipeUpAddExpense: Bool = true

    let group: SpendingGroup
    let onClose: (() -> Void)?
    let onSaved: ((UUID) -> Void)?
    let purchaseDraft: PurchaseExpenseDraft?
    let onRefine: ((PurchaseEntryMode?, String) -> Void)?
    @State private var descriptionText: String = ""
    @State private var amountText: String = ""
    @State private var currency: String = "USD"
    @State private var date: Date = Date()
    @State private var payerId: UUID?
    @State private var involvedIds: Set<UUID>
    @State private var mode: SplitMode = .equal
    @State private var percents: [UUID: Double] = [:]
    @State private var manualAmounts: [UUID: Double] = [:]

    // Advanced split mode state
    @State private var shares: [UUID: Int] = [:]
    @State private var adjustments: [UUID: Double] = [:]
    @State private var itemizedAmounts: [UUID: Double] = [:]
    @State private var itemizedSubtotal: Double = 0
    @State private var itemizedTax: Double = 0
    @State private var itemizedTip: Double = 0
    @State private var autoDistributeTaxTip: Bool = true

    // Subexpenses state
    @State private var subexpenses: [Subexpense] = []
    @State private var showSubexpenses: Bool = false

    @State private var showNotesSheet: Bool = false
    @State private var notesText: String = ""
    @State private var activeAlert: AddExpenseAlert?
    @State private var showSwipeSaveConfirmOverlay: Bool = false
    @State private var isSaving: Bool = false
    @State private var assistant: ExpenseSplitContext?
    @State private var assistedSplit: ExpenseSplitReview?
    @State private var amountFocused = false
    @State private var needsScrolling = false
    @State private var initialKind: ExpenseContextKind?

    @State private var dragOffset: CGFloat = 0
    @State private var maxUpwardTravelDuringSwipe: CGFloat = 0
    @State private var hasResolvedInitialPayer = false

    init(group: SpendingGroup, purchaseDraft: PurchaseExpenseDraft? = nil, saveIdentity: ExpenseSaveIdentity? = nil,
         onRefine: ((PurchaseEntryMode?, String) -> Void)? = nil, onClose: (() -> Void)? = nil, onSaved: ((UUID) -> Void)? = nil) {
        let authoringGroup = ExpenseAuthoringGroupProjection.draft(from: group)
        self.group = authoringGroup
        _saveIdentity = State(initialValue: saveIdentity ?? ExpenseSaveIdentity(members: authoringGroup.members))
        self.onClose = onClose
        self.onSaved = onSaved
        self.purchaseDraft = purchaseDraft
        self.onRefine = onRefine
        _descriptionText = State(initialValue: purchaseDraft?.description ?? "")
        _amountText = State(initialValue: purchaseDraft.map { String(format: "%.2f", $0.amount) } ?? "")
        _date = State(initialValue: purchaseDraft?.date ?? Date())
        _payerId = State(initialValue: purchaseDraft?.payerID)
        _involvedIds = State(initialValue: purchaseDraft.map { Set($0.amounts.keys) } ?? Set(authoringGroup.members.map(\.id)))
        _manualAmounts = State(initialValue: purchaseDraft?.amounts ?? [:])
        _mode = State(initialValue: purchaseDraft == nil ? .equal : .manual)
        _hasResolvedInitialPayer = State(initialValue: purchaseDraft != nil)
    }

    var totalAmount: Double { Double(amountText) ?? 0 }

    var body: some View {
        Group {
            if let draft = purchaseDraft {
                PurchaseConfirmationView(draft: draft, group: group, title: $descriptionText, saving: isSaving,
                    validation: saveValidationMessage, onRefine: { mode in
                        onRefine?(mode, descriptionText)
                        close()
                    }, onSave: saveTapped)
            } else {
                manualExpensePanel
                    .disabled(isSaving)
                    .overlay {
                        if isSaving {
                            ProgressView("Saving…").padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                        }
                    }
            }
        }
        .interactiveDismissDisabled(isSaving)
        .alert(
            activeAlert?.title ?? "",
            isPresented: Binding(
                get: { activeAlert != nil },
                set: { if !$0 { activeAlert = nil } }
            )
        ) {
            switch activeAlert {
            case .duplicateExpense:
                Button("Cancel", role: .cancel) { }
                Button("Save Anyway") {
                    skipDupeCheck = true
                    saveTapped()
                }
            case .cannotSave:
                Button("OK") { }
            case nil:
                EmptyView()
            }
        } message: {
            Text(activeAlert?.message ?? "")
        }
    }

    private var manualExpensePanel: some View {
        VStack(spacing: 0) {
            topBar
            GeometryReader { space in
                ScrollView {
                    mainExpenseContent.frame(minHeight: space.size.height)
                }
                .scrollBounceBehavior(.basedOnSize)
                .scrollDismissesKeyboard(.interactively)
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    geometry.contentSize.height > geometry.containerSize.height + 1
                } action: { _, overflows in
                    needsScrolling = overflows
                }
            }
        }
        // The same panel opens from the tab bar or inside a sheet. Only its
        // background extends behind the status bar and the keyboard.
        .background { AppTheme.addExpenseBackground.ignoresSafeArea() }
        .overlay(alignment: .bottom) {
            if showSwipeSaveConfirmOverlay {
                swipeSaveConfirmOverlay
                    .transition(.opacity.combined(with: .scale(scale: 0.98)))
                    .zIndex(20)
            }
        }
        // A scroll to a field must never count as a swipe to save.
        .simultaneousGesture(dragGesture, including: isSaving || needsScrolling || showSubexpenses ? .none : .gesture)
        .offset(y: dragOffset)
        .compositingGroup()
        .onAppear {
            if initialKind == nil { initialKind = expenseContextKind }
            resolveInitialPayerIfNeeded()
        }
        .sheet(item: $assistant) { context in
            ExpenseSplitSheet(context: context, members: group.members, title: descriptionText,
                              review: assistedSplit) { split in
                guard assistant?.id == context.id, audienceIsCurrent, context.payerID == payerId,
                      context.people == split.context.people,
                      split.context.totalMinor == ExpenseMoneyLogic.cents(totalAmount) else {
                    activeAlert = .cannotSave(message: "The expense changed. Check the people and total again.")
                    return
                }
                payerId = split.context.payerID
                mode = .manual
                adjustments = [:]
                manualAmounts = split.amounts
                involvedIds = Set(split.amounts.keys)
                assistedSplit = split
            }
        }
        .onChange(of: keepsReviewedShares) { _, matches in
            if !matches { assistedSplit = nil }
        }
        .onChange(of: store.session?.account.id) { _, _ in assistant = nil; close() }
        .onChange(of: store.dataEpoch) { _, _ in assistant = nil; close() }
    }

    private var keepsReviewedShares: Bool {
        guard let assistedSplit else { return false }
        return mode == .manual && manualAmounts == assistedSplit.amounts
            && involvedIds == Set(assistedSplit.amounts.keys) && adjustments.values.allSatisfy { $0 == 0 }
    }

    private var audienceIsCurrent: Bool {
        !store.isClearingAllData && store.purchaseAudienceIsCurrent(group, individuallySelected: initialKind == .groupedIndividual)
    }

    private var splitWarning: String? {
        guard let assistedSplit else { return nil }
        guard audienceIsCurrent else { return "The people changed. Close this expense and choose them again." }
        return assistedSplit.validation(total: totalAmount, payerID: payerId)
    }

    private func openAssistant() {
        guard !isSaving else { return }
        if totalAmount == 0 && !showSubexpenses {
            amountFocused = true
            return
        }
        amountFocused = false
        guard audienceIsCurrent else {
            activeAlert = .cannotSave(message: "Check that everyone is still in this group or in your friends list.")
            return
        }
        // Keep the original selection for corrections, even when someone owed zero.
        let people = assistedSplit?.context.people ?? participants.map { member in
            let me = member.id == resolvedCurrentUserMemberId
            return PurchaseSplitRequest.Person(id: member.id, name: me ? "You" : member.name, isMe: me)
        }
        do {
            assistant = try ExpenseSplitContext(total: totalAmount, payerID: payerId, people: people,
                                                kind: expenseContextKind)
        } catch { activeAlert = .cannotSave(message: PurchaseFlowError.message(for: error)) }
    }

    private var participants: [GroupMember] {
        group.members.filter { involvedIds.contains($0.id) }
    }

    private var expenseContextKind: ExpenseContextKind {
        if let initialKind { return initialKind }
        if store.group(by: group.id) == nil, group.isDirect != true {
            return .groupedIndividual
        }
        if group.isDirect == true {
            return .direct
        }
        return .group
    }

    private var bottomMetaTitle: String {
        guard expenseContextKind == .groupedIndividual else { return group.name }

        let names = participants
            .filter { !store.isMe($0.id) }
            .map(\.name)

        switch names.count {
        case 0:
            return group.name
        case 1...3:
            return names.joined(separator: ", ")
        default:
            return "\(names.prefix(2).joined(separator: ", ")) + \(names.count - 2) more"
        }
    }

    private var resolvedCurrentUserMemberId: UUID? {
        AddExpensePayerLogic.currentUserMemberId(
            in: group.members, preferredMemberId: store.currentUser.id,
            matchesCurrentUser: store.isMe
        )
    }

    private func resolveInitialPayerIfNeeded() {
        guard !hasResolvedInitialPayer else { return }
        hasResolvedInitialPayer = true

        payerId = AddExpensePayerLogic.defaultPayerId(
            for: group.members, currentUserMemberId: resolvedCurrentUserMemberId
        )
    }

    private var splitAllocation: Result<[UUID: Double], Error> {
        // Already validated in integer cents. Never rescale exact reviewed shares as weights.
        if let purchaseDraft { return .success(purchaseDraft.amounts) }
        if let assistedSplit, keepsReviewedShares {
            if let splitWarning { return .failure(PurchaseFlowError.actionable(splitWarning)) }
            return .success(assistedSplit.amounts)
        }
        return Result {
            guard Set(participants.map(\.id)).count == participants.count else { throw ExpenseMoneyLogic.AllocationError.invalidWeights }
            let weights = Dictionary(uniqueKeysWithValues: participants.map { member in
                let value: Double
                switch mode {
                case .equal: value = 1
                case .percent: value = percents[member.id] ?? 0
                case .shares: value = Double(shares[member.id] ?? 1)
                case .manual: value = manualAmounts[member.id] ?? 0
                case .itemized: value = itemizedAmounts[member.id] ?? 0
                }
                return (member.id, value)
            })
            return try ExpenseMoneyLogic.allocate(
                total: totalAmount, weights: weights,
                adjustments: mode == .itemized ? [:] : adjustments.filter { weights[$0.key] != nil }
            )
        }
    }

    private func computedSplits() -> [ExpenseSplit] {
        guard case .success(let amounts) = splitAllocation else { return [] }
        return participants.map { ExpenseSplit(memberId: $0.id, amount: amounts[$0.id, default: 0]) }
    }

    @State private var saveIdentity: ExpenseSaveIdentity
    @State private var skipDupeCheck: Bool = false

    private var canSaveExpense: Bool {
        saveValidationMessage == nil && AddExpenseFlowLogic.canSaveExpense(
            description: descriptionText,
            totalAmount: totalAmount,
            participantCount: participants.count,
            splitCount: computedSplits().count
        )
    }

    private var saveValidationMessage: String? {
        guard let payerId else { return "Choose who paid for this expense." }
        if let purchaseDraft {
            guard store.purchaseAudienceIsCurrent(group) else { return "The people changed. Go back and choose them again." }
            guard !store.isClearingAllData else { return "Wait for your account to finish updating." }
            guard totalAmount == purchaseDraft.amount else { return "Check the original total again." }
            guard payerId == purchaseDraft.payerID else { return "Review who paid again." }
        }
        let splits = computedSplits()
        guard AddExpenseFlowLogic.saveSelection(
            group: group, participants: participants, splits: splits, payerId: payerId
        ) != nil else { return "Include the person who paid in the split." }
        if case .failure(let error) = splitAllocation { return error.localizedDescription }
        if subexpenses.contains(where: { !$0.amount.isFinite || $0.amount < 0 || ExpenseMoneyLogic.cents($0.amount) == nil }) {
            return "Subexpenses must use finite, nonnegative USD amounts in whole cents."
        }
        return AddExpenseFlowLogic.saveValidationMessage(
            description: descriptionText,
            totalAmount: totalAmount,
            participantCount: participants.count,
            splitCount: splits.count
        )
    }

    private func saveTapped() {
        guard !isSaving, assistant == nil else { return }
        isSaving = true
        Task { @MainActor in
            defer { isSaving = false }
            await save()
        }
    }

    @MainActor
    private func save() async {
        guard saveValidationMessage == nil else {
            if let saveValidationMessage {
                activeAlert = .cannotSave(message: saveValidationMessage)
            }
            return
        }
        // DEDUPLICATION: Check for exact/similar duplicates unless skipped
        if !skipDupeCheck {
            let existing = store.expenses.first { e in
                e.id != saveIdentity.id && e.groupId == group.id &&
                e.currencyCode == "USD" &&
                e.description.localizedCaseInsensitiveCompare(descriptionText) == .orderedSame &&
                abs(e.totalAmount - totalAmount) < 0.01 &&
                abs(e.date.timeIntervalSince(date)) < 3600 // within 1 hour
            }

            if existing != nil {
                activeAlert = .duplicateExpense
                return
            }
        }

        guard let payerId, let selection = AddExpenseFlowLogic.saveSelection(
            group: group, participants: participants, splits: computedSplits(), payerId: payerId
        ) else { return }
        guard let rows = saveIdentity.rows(for: selection.splits, payerID: payerId) else {
            activeAlert = .cannotSave(message: "The people changed. Close the expense and choose them again.")
            return
        }
        let expense = Expense(
            id: saveIdentity.id,
            groupId: group.id,
            description: descriptionText,
            date: date,
            totalAmount: Double(ExpenseMoneyLogic.cents(totalAmount) ?? 0) / 100,
            paidByMemberId: payerId,
            involvedMemberIds: selection.members.map(\.id),
            splits: rows,
            contextKind: expenseContextKind,
            participantNames: Dictionary(uniqueKeysWithValues: selection.members.map { ($0.id, $0.name) }),
            // Filter out zero-amount subexpenses; a single item is semantically a plain expense
            subexpenses: { let f = subexpenses.filter { $0.amount > 0.001 }; return f.count >= 2 ? f : nil }(),
            notes: notesText,
            currencyCode: "USD"
        )

        let savingAccountID = store.session?.account.id
        let savingEpoch = store.dataEpoch
        do {
            try await store.addExpenseAndSync(
                expense,
                directExpenseLedger: expenseContextKind == .direct ? group : nil,
                purchaseSources: purchaseDraft?.sources ?? []
            )
            guard store.session?.account.id == savingAccountID, store.dataEpoch == savingEpoch,
                  !Task.isCancelled else { return }
            Haptics.notify(.success)
            onSaved?(expense.id)
            close()
        } catch {
            guard store.session?.account.id == savingAccountID, store.dataEpoch == savingEpoch,
                  !Task.isCancelled, !(error is CancellationError) else { return }
            Haptics.notify(.error)
            activeAlert = .cannotSave(message: AddExpenseFlowLogic.saveFailureMessage(for: error))
        }
    }

    private func close() {
        if let onClose { onClose() } else { dismiss() }
    }

    // MARK: - View Components

    private var topBar: some View {
        HStack {
            Button(action: { close() }) {
                Image(systemName: "xmark")
                    .font(.system(size: AppMetrics.AddExpense.topBarIconSize, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 36, height: 36)
                    .background(.ultraThinMaterial, in: Circle())
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Cancel")
            Spacer()
            Text("Add Expense")
                .font(.title2.bold())
                .lineLimit(1).minimumScaleFactor(0.65)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            Button(action: { saveTapped() }) {
                Image(systemName: "checkmark")
                    .font(.system(size: AppMetrics.AddExpense.topBarIconSize, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 36, height: 36)
                    .background(.ultraThinMaterial, in: Circle())
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("Save")
            .disabled(isSaving)
            .opacity(isSaving ? 0.6 : 1)
            .buttonStyle(.plain)
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
    }

    private var mainExpenseContent: some View {
        VStack(spacing: AppMetrics.AddExpense.verticalStackSpacing) {
            Spacer()

            CenterEntryBubble(
                descriptionText: $descriptionText,
                amountText: $amountText,
                currency: $currency,
                subexpenses: $subexpenses,
                showSubexpenses: $showSubexpenses,
                amountFocused: $amountFocused
            )
            .frame(maxWidth: AppMetrics.AddExpense.contentMaxWidth)

            PaidSplitBubble(
                group: group,
                payerId: $payerId,
                currentUserMemberId: resolvedCurrentUserMemberId,
                involvedIds: $involvedIds,
                mode: $mode,
                percents: $percents,
                manualAmounts: $manualAmounts,
                shares: $shares,
                adjustments: $adjustments,
                itemizedAmounts: $itemizedAmounts,
                itemizedSubtotal: $itemizedSubtotal,
                itemizedTax: $itemizedTax,
                itemizedTip: $itemizedTip,
                autoDistributeTaxTip: $autoDistributeTaxTip,
                totalAmount: totalAmount,
                review: assistedSplit,
                warning: splitWarning,
                onAssist: openAssistant
            )
            .frame(maxWidth: AppMetrics.AddExpense.contentMaxWidth)

            Spacer()

            BottomMetaBubble(
                title: bottomMetaTitle,
                group: group,
                date: $date,
                showNotes: $showNotesSheet,
                notes: $notesText
            )
                .frame(maxWidth: AppMetrics.AddExpense.contentMaxWidth)
                .padding(.bottom, AppMetrics.AddExpense.bottomInnerPadding)
                .padding(.bottom, 20)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal)
    }

    // MARK: - Gesture Handling

    private var swipeSaveThreshold: CGFloat { 28 }

    private func triggerSwipeSaveAction() {
        guard !isSaving, assistant == nil else { return }
        let behavior = AddExpenseFlowLogic.swipeUpBehavior(
            canSave: canSaveExpense,
            confirmPromptEnabled: confirmPromptOnSwipeUpAddExpense
        )

        switch behavior {
        case .showConfirm:
            if showSwipeSaveConfirmOverlay {
                withAnimation(.spring(response: 0.25, dampingFraction: 0.9)) {
                    showSwipeSaveConfirmOverlay = false
                }
                saveTapped()
                return
            }
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                withAnimation(.spring(response: 0.25, dampingFraction: 0.9)) {
                    showSwipeSaveConfirmOverlay = true
                }
            }
        case .saveDirectly:
            withAnimation(.spring(response: 0.25, dampingFraction: 0.9)) {
                showSwipeSaveConfirmOverlay = false
            }
            saveTapped()
        case .showValidationError:
            if let saveValidationMessage {
                withAnimation(.spring(response: 0.25, dampingFraction: 0.9)) {
                    showSwipeSaveConfirmOverlay = false
                }
                activeAlert = .cannotSave(message: saveValidationMessage)
            }
        }
    }

    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 10)
            .onChanged { value in
                let dy = value.translation.height
                withAnimation(.interactiveSpring(response: 0.2, dampingFraction: 0.85)) {
                    dragOffset = min(0, dy)
                }
                maxUpwardTravelDuringSwipe = max(maxUpwardTravelDuringSwipe, -dragOffset)
            }
            .onEnded { value in
                let visibleTravel = maxUpwardTravelDuringSwipe
                let actualTravel = -value.translation.height
                let predictedTravel = -value.predictedEndTranslation.height
                let strongestUpwardTravel = max(visibleTravel, actualTravel, predictedTravel)
                let crossedThreshold = strongestUpwardTravel > swipeSaveThreshold

                defer {
                    maxUpwardTravelDuringSwipe = 0
                    withAnimation(AppAnimation.springy) { dragOffset = 0 }
                }

                if showSwipeSaveConfirmOverlay {
                    guard crossedThreshold else { return }
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.9)) {
                        showSwipeSaveConfirmOverlay = false
                    }
                    saveTapped()
                    return
                }

                guard !isSaving else {
                    return
                }

                guard crossedThreshold else { return }

                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    triggerSwipeSaveAction()
                }
            }
    }

    private var swipeSaveConfirmOverlay: some View {
        ZStack {
            Color.black.opacity(0.22)
                .ignoresSafeArea()
                .onTapGesture {
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.9)) {
                        showSwipeSaveConfirmOverlay = false
                    }
                }

            VStack(spacing: 12) {
                Text("Save expense?")
                    .font(.system(size: 30, weight: .bold, design: .rounded))
                    .foregroundStyle(.primary)
                Text("Swipe again to save, or tap Save.")
                    .font(.system(.subheadline, design: .rounded))
                    .foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    Button {
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.9)) {
                            showSwipeSaveConfirmOverlay = false
                        }
                    } label: {
                        Text("Cancel")
                            .font(.system(size: 22, weight: .semibold, design: .rounded))
                            .foregroundStyle(AppTheme.brand)
                            .frame(maxWidth: .infinity, minHeight: 50)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(AppTheme.brand.opacity(0.18))
                            )
                    }
                    .buttonStyle(.plain)

                    Button {
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.9)) {
                            showSwipeSaveConfirmOverlay = false
                        }
                        saveTapped()
                    } label: {
                        Text("Save")
                            .font(.system(size: 22, weight: .semibold, design: .rounded))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity, minHeight: 50)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(AppTheme.brand)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(16)
            .frame(maxWidth: 320)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(AppTheme.brand.opacity(0.35), lineWidth: 2)
            )
            .shadow(color: .black.opacity(0.2), radius: 16, y: 8)
        }
    }
}

private struct AmountField: View {
    @Binding var text: String
    @State private var displayText: String = "0.00"

    var body: some View {
        VStack(spacing: AppMetrics.AddExpense.paidSplitRowSpacing) {
            Text("Amount")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            TextField("0.00", text: $displayText)
                .multilineTextAlignment(.center)
                .font(.system(size: AppMetrics.AddExpense.amountFontSize, weight: .bold, design: .rounded))
                .keyboardType(.numberPad)
                .onChange(of: displayText) { oldValue, newValue in
                    updateAmount(newValue)
                }
                .onAppear {
                    // Initialize display from existing text
                    if let value = Double(text), value > 0 {
                        let cents = Int(value * 100)
                        displayText = formatCents(cents)
                    } else {
                        displayText = "0.00"
                    }
                }
        }
    }

    private func updateAmount(_ newValue: String) {
        // Extract only digits
        let digits = newValue.filter { $0.isNumber }

        // Convert to integer (cents)
        guard let cents = Int(digits) else {
            displayText = "0.00"
            text = "0"
            return
        }

        // Format and update
        displayText = formatCents(cents)
        text = String(format: "%.2f", Double(cents) / 100.0)
    }

    private func formatCents(_ cents: Int) -> String {
        let dollars = cents / 100
        let remainingCents = cents % 100
        return String(format: "%d.%02d", dollars, remainingCents)
    }
}

// MARK: - Center Entry Bubble
private struct CenterEntryBubble: View {
    @Binding var descriptionText: String
    @Binding var amountText: String
    @Binding var currency: String
    @Binding var subexpenses: [Subexpense]
    @Binding var showSubexpenses: Bool
    @Binding var amountFocused: Bool

    @State private var focusedSubexpenseId: UUID?
    @FocusState private var isDescriptionFocused: Bool

    var body: some View {
        // Metrics
        let descriptionRowHeight: CGFloat = AppMetrics.AddExpense.descriptionRowHeight
        let amountRowHeight: CGFloat = AppMetrics.AddExpense.amountRowHeight
        let leftColumnWidth: CGFloat = AppMetrics.AddExpense.leftColumnWidth

        return VStack(spacing: AppMetrics.AddExpense.centerRowSpacing) {
            // Description row
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: AppMetrics.AddExpense.iconCornerRadius, style: .continuous)
                    .fill(AppTheme.brand)
                    .overlay(
                        SmartIconView(text: descriptionText, size: descriptionRowHeight - (AppMetrics.AddExpense.iconCornerRadius * 1.5), showBackground: false, foreground: .white)
                    )
                    .frame(width: leftColumnWidth, height: leftColumnWidth)

                // Description field - Single line, return goes to amount
                TextField("Description", text: $descriptionText)
                    .multilineTextAlignment(.center)
                    .font(.system(size: AppMetrics.AddExpense.amountFontSize, weight: .bold, design: .rounded))
                    .minimumScaleFactor(0.55)
                    .accessibilityLabel("Expense description")
                    .textInputAutocapitalization(.words)
                    .submitLabel(.next)
                    .focused($isDescriptionFocused)
                    .onSubmit {
                        isDescriptionFocused = false
                        if !showSubexpenses { amountFocused = true }
                    }
                    .frame(maxWidth: .infinity)
            }

            // Amount row with plus button for subexpenses
            HStack(spacing: 8) {
                Group {
                    RoundedRectangle(cornerRadius: AppMetrics.AddExpense.iconCornerRadius, style: .continuous)
                        .fill(AppTheme.brand)
                        .overlay(
                            Text("USD").font(.caption.bold()).foregroundStyle(.white)
                        )
                        .frame(width: leftColumnWidth, height: leftColumnWidth)
                }

                if showSubexpenses {
                    // Show total when in subexpenses mode
                    VStack(spacing: 4) {
                        Text("Total")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(totalFromSubexpenses, format: .currency(code: currency))
                            .font(.system(size: AppMetrics.AddExpense.amountFontSize, weight: .bold, design: .rounded))
                    }
                    .frame(height: amountRowHeight)
                    .frame(maxWidth: .infinity)
                } else {
                    // Smart Currency Input - fixed height, no expanding spacer
                    SmartCurrencyField(
                        amount: Binding(
                            get: { Double(amountText) ?? 0 },
                            set: { amountText = String($0) }
                        ),
                        currency: currency,
                        alignment: .center,
                        externalFocus: $amountFocused
                    )
                    .frame(height: amountRowHeight)
                    .frame(maxWidth: .infinity)
                }

                // Plus button to toggle subexpenses mode
                Button {
                    if !showSubexpenses {
                        // Convert current amount to first subexpense
                        let currentAmount = Double(amountText) ?? 0
                        let firstSub = Subexpense(amount: currentAmount)
                        let secondSub = Subexpense(amount: 0) // Empty slot for next entry
                        subexpenses = [firstSub, secondSub]

                        withAnimation(AppAnimation.springy) {
                            showSubexpenses = true
                        }
                        // Focus the second (empty) subexpense for entry
                        focusedSubexpenseId = secondSub.id
                    } else {
                        // Collapse back - total becomes the amount
                        amountText = String(format: "%.2f", totalFromSubexpenses)
                        focusedSubexpenseId = nil
                        withAnimation(AppAnimation.springy) {
                            subexpenses = []
                            showSubexpenses = false
                        }
                    }
                    Haptics.impact(.light)
                } label: {
                    Image(systemName: showSubexpenses ? "minus.circle.fill" : "plus.circle.fill")
                        .font(.title2)
                        .foregroundStyle(PurchaseStyle.ink)
                }
                .accessibilityLabel(showSubexpenses ? "Use just the total" : "Add separate amounts")
            }

            // Subexpenses list (when expanded)
            if showSubexpenses {
                SubexpensesEditor(
                    subexpenses: $subexpenses,
                    amountText: $amountText,
                    currency: currency,
                    focusedId: $focusedSubexpenseId
                )
                .padding(.top, 12) // Added subtle gap here
            }
        }
        .padding(AppMetrics.AddExpense.centerInnerPadding)
        .background(AppTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: AppMetrics.AddExpense.centerCornerRadius, style: .continuous))
        .shadow(color: AppTheme.brand.opacity(0.15), radius: AppMetrics.AddExpense.centerShadowRadius, y: 4)
        .padding(AppMetrics.AddExpense.centerOuterPadding)
        .onChange(of: subexpenses) { _, _ in
            // Keep amountText in sync with subexpenses total
            if showSubexpenses {
                amountText = String(format: "%.2f", totalFromSubexpenses)
            }
        }
    }

    private var totalFromSubexpenses: Double {
        subexpenses.reduce(0) { $0 + $1.amount }
    }


}

// MARK: - Subexpenses Editor
private struct SubexpensesEditor: View {
    @Binding var subexpenses: [Subexpense]
    @Binding var amountText: String
    let currency: String
    @Binding var focusedId: UUID?

    var body: some View {
        VStack(spacing: 8) {
            // Flexible container that grows
            ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                    VStack(spacing: 8) {
                        ForEach($subexpenses) { $sub in
                            SubexpenseRow(
                                subexpense: $sub,
                                currency: currency,
                                focusedId: $focusedId,
                                onDelete: {
                                    withAnimation(AppAnimation.springy) {
                                        subexpenses.removeAll { $0.id == sub.id }
                                    }
                                },
                                onNext: {
                                    // Only allow Next if current box has a value
                                    guard sub.amount > 0 else { return }

                                    // Find current index
                                    if let index = subexpenses.firstIndex(where: { $0.id == sub.id }) {
                                        if index < subexpenses.count - 1 {
                                            // Move to next existing subexpense
                                            let nextId = subexpenses[index + 1].id
                                            focusedId = nextId
                                            withAnimation {
                                                proxy.scrollTo(nextId, anchor: .bottom)
                                            }
                                        } else {
                                            // At the end - create new and focus it
                                            addNewSubexpense(scrollProxy: proxy)
                                        }
                                    }
                                },
                                onFocusLost: {
                                    // When focus is lost, ensure we have an empty slot at the end
                                    ensureEmptySlotAtEnd(scrollProxy: proxy)
                                }
                            )
                            .id(sub.id) // For ScrollViewReader
                        }
                    }
                    .padding(.vertical, 4)
                }
                .frame(maxHeight: CGFloat(min(subexpenses.count * 60, 240))) // Dynamic height up to max
            }
        }
        .padding(.top, 8)
        .onAppear {
            ensureEmptySlotAtEnd(scrollProxy: nil)
        }
        .onChange(of: subexpenses) { _, _ in
           // ensureEmptySlotAtEnd() - triggering this on every change causes loops/UX issues while typing
           // Instead we rely on specific triggers like onSubmit and Focus loss
        }
    }

    private func addNewSubexpense(scrollProxy: ScrollViewProxy?, shouldFocus: Bool = true) {
        let newSub = Subexpense(amount: 0)
        withAnimation(AppAnimation.springy) {
            subexpenses.append(newSub)
        }

        if shouldFocus {
            // Set focus immediately
            focusedId = newSub.id
        }

        // Scroll to new item after a brief delay to let view update
        if let proxy = scrollProxy {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                withAnimation {
                    proxy.scrollTo(newSub.id, anchor: .bottom)
                }
            }
        }
    }

    private func ensureEmptySlotAtEnd(scrollProxy: ScrollViewProxy?) {
        if let last = subexpenses.last, last.amount > 0 {
            // Don't focus when adding slot on focus lost - just create the slot
            addNewSubexpense(scrollProxy: scrollProxy, shouldFocus: false)
        } else if subexpenses.isEmpty {
            addNewSubexpense(scrollProxy: scrollProxy, shouldFocus: false)
        }
    }
}

// MARK: - Subexpense Row
private struct SubexpenseRow: View {
    @Binding var subexpense: Subexpense
    let currency: String
    @Binding var focusedId: UUID?
    let onDelete: () -> Void
    let onNext: () -> Void
    let onFocusLost: () -> Void

    private var isAmountFocused: Bool {
        focusedId == subexpense.id
    }

    var body: some View {
        HStack(spacing: 12) {
            // Amount field - Sleek full width look
            HStack {
                Text(CurrencySymbol.symbol(for: currency))
                    .font(.system(.body, design: .rounded))
                    .foregroundStyle(.secondary)

                // Smart Currency Input for Subexpense - using UUID-based focus
                SmartCurrencyField(
                    amount: $subexpense.amount,
                    currency: currency,
                    font: .system(size: 18, weight: .medium, design: .rounded),
                    onNext: onNext,
                    externalFocus: Binding(
                        get: { focusedId == subexpense.id },
                        set: { isFocused in
                            if isFocused {
                                focusedId = subexpense.id
                            } else if focusedId == subexpense.id {
                                focusedId = nil
                            }
                        }
                    )
                )

                Spacer()

                // Delete button - sleek and themed
                if isAmountFocused || subexpense.amount > 0 {
                    Button(action: onDelete) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.title3)
                            .foregroundStyle(AppTheme.brand)
                            .symbolRenderingMode(.hierarchical)
                    }
                    .transition(.opacity.combined(with: .scale))
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(uiColor: .secondarySystemBackground))
            )
        }
        .onChange(of: focusedId) { oldValue, newValue in
            if oldValue == subexpense.id, newValue != subexpense.id {
                onFocusLost()
            }
        }
    }
}
// Helper for currency symbol
private struct CurrencySymbol {
    static func symbol(for code: String) -> String {
        let locale = Locale.availableIdentifiers.map(Locale.init).first { $0.currency?.identifier == code }
        return locale?.currencySymbol ?? code
    }
}

private struct SmartIconView: View {
    let text: String
    var size: CGFloat = 60        // glyph box size
    var showBackground: Bool = false
    var foreground: Color = .white
    var body: some View {
        let icon = SmartIcon.icon(for: text)
        ZStack {
            if showBackground {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(icon.background)
            }
            Image(systemName: icon.systemName)
                .font(.system(size: size * AppMetrics.AddExpense.smartIconGlyphScale, weight: .bold))
                .foregroundStyle(showBackground ? icon.foreground : foreground)
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

private struct CurrencySymbolIcon: View {
    let code: String
    var size: CGFloat = 32
    var foreground: Color = .white
    var body: some View {
        if let name = sfName(for: code), UIImage(systemName: name) != nil {
            Image(systemName: name)
                .font(.system(size: size, weight: .bold))
                .foregroundStyle(foreground)
        } else {
            Text(code)
                .font(.system(size: max(AppMetrics.AddExpense.currencyTextMinSize, size * AppMetrics.AddExpense.currencyTextScale), weight: .bold))
                .foregroundStyle(foreground)
        }
    }

    private func sfName(for code: String) -> String? {
        switch code.uppercased() {
        case "USD": return "dollarsign"
        case "EUR": return "eurosign"
        case "GBP": return "sterlingsign"
        case "JPY": return "yensign"
        case "INR": return "indianrupeesign"
        case "CAD": return "dollarsign"
        case "AUD": return "dollarsign"
        case "BTC": return "bitcoinsign"
        case "ETH": return nil
        default: return nil
        }
    }
}

// MARK: - Paid / Split Bubble
private struct PaidSplitBubble: View {
    let group: SpendingGroup
    @Binding var payerId: UUID?
    let currentUserMemberId: UUID?
    @Binding var involvedIds: Set<UUID>
    @Binding var mode: SplitMode
    @Binding var percents: [UUID: Double]
    @Binding var manualAmounts: [UUID: Double]
    @Binding var shares: [UUID: Int]
    @Binding var adjustments: [UUID: Double]
    @Binding var itemizedAmounts: [UUID: Double]
    @Binding var itemizedSubtotal: Double
    @Binding var itemizedTax: Double
    @Binding var itemizedTip: Double
    @Binding var autoDistributeTaxTip: Bool
    let totalAmount: Double
    let review: ExpenseSplitReview?
    let warning: String?
    let onAssist: () -> Void

    @State private var showPayerPicker = false
    @State private var showSplitDetail = false

    @Environment(\.dynamicTypeSize) private var textSize

    private func choice(_ label: String, value: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            textSize.purchaseRow(spacing: 6) {
                Text(label).font(.subheadline).foregroundStyle(.secondary)
                if !textSize.isAccessibilitySize { Spacer() }
                HStack(spacing: 6) {
                    Text(value).font(.headline)
                    Image(systemName: "chevron.right").font(.caption.bold())
                        .foregroundStyle(.secondary).accessibilityHidden(true)
                }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label).accessibilityValue(value)
    }

    var body: some View {
        VStack(spacing: 4) {
            choice("Paid by", value: payerLabel) { showPayerPicker = true }
            Divider()
            choice("Split", value: modeTitle) { showSplitDetail = true }

            Button(action: onAssist) {
                HStack(spacing: 10) {
                    Image(systemName: "sparkles").accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(assistantTitle).font(.headline)
                        if let hint {
                            Text(hint).font(.footnote).foregroundStyle(Color.primary.opacity(0.8))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.caption.bold()).accessibilityHidden(true)
                }
                .multilineTextAlignment(.leading)
                .foregroundStyle(PurchaseStyle.ink)
                .padding(.horizontal, 12).frame(maxWidth: .infinity, minHeight: 46)
                .padding(.vertical, 5)
                .background(AppTheme.brand.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("expense.assistant")
        }
        .padding(AppMetrics.AddExpense.paidSplitInnerPadding)
        .background(AppTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: AppMetrics.AddExpense.paidSplitCornerRadius, style: .continuous))
        .sheet(isPresented: $showPayerPicker) {
            NavigationStack {
                List {
                    ForEach(group.members) { m in
                        Button {
                            payerId = m.id
                            showPayerPicker = false
                        } label: {
                            HStack {
                                Text(m.id == currentUserMemberId ? "You" : m.name)
                                    .foregroundStyle(.primary)
                                Spacer()
                                if payerId == m.id {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(AppTheme.brand)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .scrollIndicators(.hidden)
                .purchaseTitle("Who paid?")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close") { showPayerPicker = false }
                    }
                }
                .tint(PurchaseStyle.ink)
            }
            .presentationDetents(group.members.count > 5 || textSize.isAccessibilitySize ? [.large] : [.medium, .large])
        }
        .sheet(isPresented: $showSplitDetail) {
            NavigationStack {
                SplitDetailView(
                    group: group,
                    totalAmount: totalAmount,
                    mode: $mode,
                    involvedIds: $involvedIds,
                    percents: $percents,
                    manualAmounts: $manualAmounts,
                    shares: $shares,
                    adjustments: $adjustments,
                    itemizedAmounts: $itemizedAmounts,
                    itemizedSubtotal: $itemizedSubtotal,
                    itemizedTax: $itemizedTax,
                    itemizedTip: $itemizedTip,
                    autoDistributeTaxTip: $autoDistributeTaxTip
                )
            }
            .interactiveDismissDisabled()
            .presentationDragIndicator(.hidden)
        }
    }

    private var modeTitle: String {
        if review != nil { return "Exact amounts" }
        return AddExpenseFlowLogic.splitModeSummary(
            mode: mode,
            selectedMembers: group.members.filter { involvedIds.contains($0.id) },
            totalMembers: group.members.count,
            currentUserMemberId: currentUserMemberId
        )
    }
    private var assistantTitle: String {
        if warning != nil { return "Review changes" }
        if review != nil { return "Edit split" }
        return DeviceSplitAssistant.isAvailable ? "Split with AI" : "Describe split"
    }

    private var hint: String? {
        if let warning { return warning }
        if let review {
            if review.amounts.count > 3 {
                return review.balanceDescription ?? "Reviewed for \(review.amounts.count) people"
            }
            let amounts = review.context.people.compactMap { person -> String? in
                guard let value = review.amounts[person.id], let cents = ExpenseMoneyLogic.cents(value) else { return nil }
                return "\(person.name) \(PurchaseStyle.money(cents))"
            }
            return amounts.joined(separator: " · ")
        }
        return totalAmount > 0 ? "Say who owes what" : "Enter a total to get started"
    }
    private var payerLabel: String {
        AddExpensePayerLogic.payerLabel(
            for: payerId,
            in: group.members,
            currentUserMemberId: currentUserMemberId
        )
    }
}

enum AddExpensePayerLogic {
    static func currentUserMemberId(
        in members: [GroupMember], preferredMemberId: UUID,
        matchesCurrentUser: (UUID) -> Bool
    ) -> UUID? {
        let matching = members.filter { matchesCurrentUser($0.id) }
        if matching.contains(where: { $0.id == preferredMemberId }) { return preferredMemberId }
        return matching.map(\.id).sorted { $0.uuidString < $1.uuidString }.first
    }

    static func defaultPayerId(for members: [GroupMember], currentUserMemberId: UUID?) -> UUID? {
        guard let currentUserMemberId, members.contains(where: { $0.id == currentUserMemberId }) else { return nil }
        return currentUserMemberId
    }

    static func payerLabel(for payerId: UUID?, in members: [GroupMember], currentUserMemberId: UUID?) -> String {
        guard let payerId else { return "Choose payer" }
        if let currentUserMemberId, payerId == currentUserMemberId { return "Me" }
        return members.first(where: { $0.id == payerId })?.name ?? "Choose payer"
    }
}

enum AddExpenseFlowLogic {
    static func saveSelection(
        group: SpendingGroup, participants: [GroupMember], splits: [ExpenseSplit], payerId: UUID
    ) -> (members: [GroupMember], splits: [ExpenseSplit])? {
        if participants.contains(where: { $0.id == payerId }) {
            // The payer never repays their own share. Only the other person's debt is open.
            var selected = splits
            if group.isDirect == true, let index = selected.firstIndex(where: { $0.memberId == payerId }) {
                selected[index].isSettled = true
            }
            return (participants, selected)
        }
        guard group.isDirect == true, group.members.count == 2, participants.count == 1,
              let payer = group.members.first(where: { $0.id == payerId }),
              group.members.contains(where: { $0.id == participants[0].id }) else { return nil }
        // Direct writes require identical member sets. The payer owes nothing to themselves.
        let paid = ExpenseSplit(memberId: payerId, amount: 0, isSettled: true)
        return (participants + [payer], splits + [paid])
    }

    enum SwipeUpBehavior: Equatable {
        case showConfirm
        case saveDirectly
        case showValidationError
    }

    static func swipeUpBehavior(canSave: Bool, confirmPromptEnabled: Bool) -> SwipeUpBehavior {
        guard canSave else { return .showValidationError }
        return confirmPromptEnabled ? .showConfirm : .saveDirectly
    }

    static func saveValidationMessage(
        description: String,
        totalAmount: Double,
        participantCount: Int,
        splitCount: Int
    ) -> String? {
        var missingItems: [String] = []
        let trimmedDescription = description.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedDescription.isEmpty {
            missingItems.append("Add a description.")
        }
        if !totalAmount.isFinite || totalAmount <= 0 || totalAmount > 1_000_000_000 {
            missingItems.append("Enter an amount greater than 0.")
        }
        if participantCount == 0 {
            missingItems.append("Select at least one participant.")
        }
        if splitCount == 0 {
            missingItems.append("Fix your split values.")
        }

        guard !missingItems.isEmpty else { return nil }
        if missingItems.count == 1 {
            return missingItems[0]
        }
        let details = missingItems.map { "• \($0)" }.joined(separator: "\n")
        return "Please fix the following before saving:\n\(details)"
    }

    static func saveFailureMessage(for error: Error) -> String {
        let normalizedMessage = error.localizedDescription.lowercased()
        if normalizedMessage.contains("review possible duplicates") {
            return "Go back to Purchases and check the matching charge before saving."
        }
        if normalizedMessage.contains("purchase already converted") {
            return "This purchase already has an expense. Open Saved purchases in Purchases to find it."
        }
        if normalizedMessage.contains("reconnect this purchase account") {
            return "Open Bank accounts in Purchases and reconnect before trying again."
        }
        if ["purchase changed", "purchase not found", "purchase was dismissed"].contains(where: normalizedMessage.contains) {
            return "This purchase changed. Return to Purchases, refresh and review the latest amount."
        }
        if normalizedMessage.contains("is not a confirmed friend") {
            return "One or more participants are no longer confirmed friends. Reconnect them and try again."
        }
        if normalizedMessage.contains("identity maintenance required") {
            return "PayBack is updating member links. Please wait a moment and try again."
        }
        let lostGroupAccessMessages = [
            "group not found",
            "forbidden: group access denied",
            "not authorized for direct group",
            "you are not a member of this group",
            "expense group mismatch"
        ]
        if lostGroupAccessMessages.contains(where: normalizedMessage.contains) {
            return "This group is no longer available to you. Go back and refresh your groups."
        }

        return error.userFacingMessage(
            fallback: "We couldn't save this expense. Check your connection and try again."
        )
    }

    static func canSaveExpense(
        description: String,
        totalAmount: Double,
        participantCount: Int,
        splitCount: Int
    ) -> Bool {
        saveValidationMessage(
            description: description,
            totalAmount: totalAmount,
            participantCount: participantCount,
            splitCount: splitCount
        ) == nil
    }

    static func splitModeSummary(
        mode: SplitMode,
        selectedMembers: [GroupMember],
        totalMembers: Int,
        currentUserMemberId: UUID?
    ) -> String {
        guard !selectedMembers.isEmpty else { return "No participants" }

        if selectedMembers.count == 1, let onlyMember = selectedMembers.first {
            if onlyMember.id == currentUserMemberId {
                return "Only me"
            }
            return "Only \(onlyMember.name)"
        }

        let baseLabel: String
        switch mode {
        case .equal:
            baseLabel = "Split equally"
        case .percent:
            baseLabel = "Split by percent"
        case .shares:
            baseLabel = "Split by shares"
        case .itemized:
            baseLabel = "Split by receipt"
        case .manual:
            baseLabel = "Split custom"
        }

        if selectedMembers.count < totalMembers {
            return "\(baseLabel) (\(selectedMembers.count) people)"
        }
        return baseLabel
    }
}

// MARK: - Split Detail Page
private struct SplitDetailView: View {
    @Environment(\.dismiss) private var dismiss
    let group: SpendingGroup
    let totalAmount: Double
    @Binding var mode: SplitMode
    @Binding var involvedIds: Set<UUID>
    @Binding var percents: [UUID: Double]
    @Binding var manualAmounts: [UUID: Double]
    @Binding var shares: [UUID: Int]
    @Binding var adjustments: [UUID: Double]
    @Binding var itemizedAmounts: [UUID: Double]
    @Binding var itemizedSubtotal: Double
    @Binding var itemizedTax: Double
    @Binding var itemizedTip: Double
    @Binding var autoDistributeTaxTip: Bool

    @State private var showAdjustments: Bool = false

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 20) {
                // Participants Section
                VStack(alignment: .leading, spacing: 12) {
                    Text("Participants")
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 20)

                    if group.members.count <= 3 {
                        // List layout for 2-3 people
                        VStack(spacing: 8) {
                            ForEach(group.members) { member in
                                ParticipantRow(
                                    member: member,
                                    isSelected: involvedIds.contains(member.id),
                                    onToggle: { isSelected in
                                        withAnimation(AppAnimation.springy) {
                                            if isSelected {
                                                involvedIds.insert(member.id)
                                            } else {
                                                involvedIds.remove(member.id)
                                            }
                                        }
                                        Haptics.selection()
                                    }
                                )
                            }
                        }
                        .padding(.horizontal, 20)
                    } else {
                        // Grid layout for 4+ people
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 4), spacing: 12) {
                            ForEach(group.members) { member in
                                ParticipantGridItem(
                                    member: member,
                                    isSelected: involvedIds.contains(member.id),
                                    onToggle: { isSelected in
                                        withAnimation(AppAnimation.springy) {
                                            if isSelected {
                                                involvedIds.insert(member.id)
                                            } else {
                                                involvedIds.remove(member.id)
                                            }
                                        }
                                        Haptics.selection()
                                    }
                                )
                            }
                        }
                        .padding(.horizontal, 20)
                    }
                }

                // Split Mode Section
                VStack(alignment: .leading, spacing: 12) {
                    Text("Split Mode")
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 20)

                    VStack(spacing: 12) {
                        // Mode Picker with custom selector
                        SplitModeSelector(selectedMode: $mode)
                            .padding(.horizontal, 20)

                        // Split Details
                        VStack(spacing: 8) {
                            switch mode {
                            case .equal:
                                EqualSplitView(total: totalAmount, participants: participants, adjustments: $adjustments, showAdjustments: $showAdjustments)
                            case .percent:
                                PercentSplitView(total: totalAmount, participants: participants, percents: $percents, adjustments: $adjustments, showAdjustments: $showAdjustments)
                            case .shares:
                                SharesSplitView(total: totalAmount, participants: participants, shares: $shares, adjustments: $adjustments, showAdjustments: $showAdjustments)
                            case .itemized:
                                ItemizedSplitView(
                                    total: totalAmount,
                                    participants: participants,
                                    itemizedAmounts: $itemizedAmounts,
                                    subtotal: $itemizedSubtotal,
                                    tax: $itemizedTax,
                                    tip: $itemizedTip,
                                    autoDistributeTaxTip: $autoDistributeTaxTip
                                )
                            case .manual:
                                ManualSplitView(total: totalAmount, participants: participants, manualAmounts: $manualAmounts, adjustments: $adjustments, showAdjustments: $showAdjustments)
                            }
                        }
                        .padding(.horizontal, 20)
                    }
                }
            }
            .padding(.top, 8)
            .padding(.bottom, 20)
        }
        .background(AppTheme.background)
        .navigationTitle("Split")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "checkmark")
                }
                .accessibilityLabel("Done")
            }
        }
    }

    private var participants: [GroupMember] {
        group.members.filter { involvedIds.contains($0.id) }
    }
}

// MARK: - Participant Row
private struct ParticipantRow: View {
    let member: GroupMember
    let isSelected: Bool
    let onToggle: (Bool) -> Void

    var body: some View {
        Button(action: { onToggle(!isSelected) }) {
            HStack(spacing: 12) {
                // Avatar/Icon
                Circle()
                    .fill(isSelected ? AppTheme.brand : AppTheme.card)
                    .frame(width: 40, height: 40)
                    .overlay(
                        Text(String(member.name.prefix(1)).uppercased())
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(isSelected ? .white : .primary)
                    )

                // Name
                Text(member.name)
                    .font(.body)
                    .foregroundStyle(.primary)

                Spacer()

                // Checkmark
                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title2)
                        .foregroundStyle(AppTheme.brand)
                }
            }
            .padding(16)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(isSelected ? AppTheme.brand.opacity(0.1) : Color.clear)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(isSelected ? AppTheme.brand : AppTheme.card.opacity(0.3), lineWidth: 1)
                    )
            )
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Participant Grid Item
private struct ParticipantGridItem: View {
    let member: GroupMember
    let isSelected: Bool
    let onToggle: (Bool) -> Void

    var body: some View {
        Button(action: { onToggle(!isSelected) }) {
            VStack(spacing: 8) {
                // Avatar/Icon - 1:1 aspect ratio
                Circle()
                    .fill(isSelected ? AppTheme.brand : AppTheme.card)
                    .frame(width: 60, height: 60)
                    .overlay(
                        Text(String(member.name.prefix(1)).uppercased())
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(isSelected ? .white : .primary)
                    )


                // Name
                Text(member.name)
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(8)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(isSelected ? AppTheme.brand.opacity(0.1) : Color.clear)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(isSelected ? AppTheme.brand : AppTheme.card.opacity(0.3), lineWidth: 1)
                    )
            )
        }
        .buttonStyle(.plain)
        .aspectRatio(1, contentMode: .fit)
    }
}

// MARK: - Bottom Meta Bubble
private struct BottomMetaBubble: View {
    let title: String
    let group: SpendingGroup
    @Binding var date: Date
    @Binding var showNotes: Bool
    @Binding var notes: String

    var body: some View {
        HStack(spacing: AppMetrics.AddExpense.bottomRowSpacing) {
            GroupIcon(name: group.name)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.headline)
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(1)
                DatePicker("Date", selection: $date, displayedComponents: .date)
                    .labelsHidden()
                    .tint(AppTheme.brand)
                    .datePickerStyle(.compact)
                    .layoutPriority(0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Spacer()
            Button { showNotes = true } label: {
                Image(systemName: "note.text")
                    .symbolRenderingMode(.monochrome)
                    .font(.title3)
                    .foregroundColor(.primary)
            }
            .tint(.primary)
        }
        .padding(AppMetrics.AddExpense.bottomInnerPadding)
        .background(AppTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: AppMetrics.AddExpense.bottomCornerRadius, style: .continuous))
        .sheet(isPresented: $showNotes) {
            NotesEditor(text: $notes)
        }
    }
}

private struct NotesEditor: View {
    @Environment(\.dismiss) var dismiss
    @Binding var text: String
    @State private var draft: String

    init(text: Binding<String>) {
        _text = text
        _draft = State(initialValue: text.wrappedValue)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // Header with subtle background
                VStack(alignment: .leading, spacing: 8) {
                    Text("Add your notes")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 20)
                        .padding(.vertical, 8)
                }
                .frame(maxWidth: .infinity)
                .background(
                    Rectangle()
                        .fill(AppTheme.card.opacity(0.3))
                        .frame(height: 60)
                )

                // Notes Input
                TextEditor(text: $draft)
                    .frame(maxHeight: .infinity)
                    .padding(20)
                    .background(
                        RoundedRectangle(cornerRadius: 0, style: .continuous)
                            .fill(Color(uiColor: .systemBackground))
                    )
                    .font(.body)
                    .scrollContentBackground(.hidden)
            }
            .background(Color(uiColor: .systemBackground))
            .navigationTitle("Notes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .foregroundStyle(.secondary)
                        .padding(.bottom, 8)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        text = String(
                            draft
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                                .prefix(2000)
                        )
                        dismiss()
                    }
                        .fontWeight(.semibold)
                        .foregroundStyle(AppTheme.brand)
                        .padding(.bottom, 8)
                }
            }
        }
    }
}

// MARK: - Split Mode Selector
private struct SplitModeSelector: View {
    @Binding var selectedMode: SplitMode

    var body: some View {
        HStack(spacing: 8) {
            ForEach(SplitMode.allCases) { mode in
                SplitModeButton(
                    mode: mode,
                    isSelected: selectedMode == mode,
                    action: {
                        withAnimation(AppAnimation.springy) {
                            selectedMode = mode
                        }
                        Haptics.impact(.light)
                    }
                )
            }
        }
    }
}

private struct SplitModeButton: View {
    let mode: SplitMode
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: mode.icon)
                    .font(.system(size: 16, weight: .semibold))
                Text(mode.rawValue)
                    .font(.system(size: 10, weight: .medium))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isSelected ? AppTheme.brand : AppTheme.card)
            )
            .foregroundStyle(isSelected ? .white : .primary)
        }
        .buttonStyle(.plain)
    }
}

private struct ItemizedBillHelper: View {
    @Binding var totalText: String
    let participants: [GroupMember]
    @Binding var manualAmounts: [UUID: Double]

    @State private var subtotalText: String = ""
    @State private var feesText: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Itemized Bill").font(.headline)
            HStack {
                Text("Subtotal")
                Spacer()
                AmountField(text: $subtotalText)
            }
            HStack {
                Text("Fees/Tip")
                Spacer()
                AmountField(text: $feesText)
            }
            if let subtotal = Double(subtotalText), let fees = Double(feesText), subtotal > 0 {
                let feePerDollar = fees / subtotal
                ForEach(participants) { p in
                    let base = manualAmounts[p.id] ?? 0
                    let withFees = base + base * feePerDollar
                    HStack {
                        Text(p.name)
                        Spacer()
                        Text(withFees, format: .currency(code: "USD"))
                    }
                }
                Button("Apply to Manual Split") {
                    apply(subtotal: subtotal, fees: fees)
                }
                .buttonStyle(.borderedProminent)
                .tint(AppTheme.brand)
            }
        }
        .padding(16)
        .background(AppTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func apply(subtotal: Double, fees: Double) {
        let sum = participants.map { manualAmounts[$0.id] ?? 0 }.reduce(0, +)
        guard sum > 0 else { return }
        let feePerDollar = fees / subtotal
        for p in participants {
            let base = manualAmounts[p.id] ?? 0
            manualAmounts[p.id] = base + base * feePerDollar
        }
        totalText = String(format: "%.2f", sum + fees)
    }
}

private struct EqualSplitView: View {
    let total: Double
    let participants: [GroupMember]
    @Binding var adjustments: [UUID: Double]
    @Binding var showAdjustments: Bool

    var body: some View {
        let amounts = try? ExpenseMoneyLogic.allocate(total: total, weights: Dictionary(uniqueKeysWithValues: participants.map { ($0.id, 1.0) }), adjustments: adjustments.filter { id, _ in participants.contains { $0.id == id } })
        VStack(alignment: .leading, spacing: 8) {
            ForEach(participants) { p in
                let adjustment = adjustments[p.id] ?? 0
                let finalAmount = amounts?[p.id] ?? 0
                HStack {
                    Text(p.name)
                    Spacer()
                    if adjustment != 0 {
                        Text(adjustment > 0 ? "+\(adjustment, specifier: "%.2f")" : "\(adjustment, specifier: "%.2f")")
                            .font(.caption)
                            .foregroundStyle(adjustment > 0 ? .green : .red)
                    }
                    Text(finalAmount, format: .currency(code: "USD"))
                        .fontWeight(.medium)
                }
            }

            AdjustmentsSection(
                participants: participants,
                adjustments: $adjustments,
                showAdjustments: $showAdjustments
            )
        }
    }
}

private struct PercentSplitView: View {
    let total: Double
    let participants: [GroupMember]
    @Binding var percents: [UUID: Double]
    @Binding var adjustments: [UUID: Double]
    @Binding var showAdjustments: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(participants) { p in

                let adjustment = adjustments[p.id] ?? 0
                HStack {
                    Text(p.name)
                    Spacer()
                    TextField("0", value: Binding(
                        get: { percents[p.id] ?? 0 },
                        set: { percents[p.id] = $0 }
                    ), format: .number)
                    .keyboardType(.decimalPad)
                    .frame(width: AppMetrics.AddExpense.percentFieldWidth)
                    .multilineTextAlignment(.trailing)
                    Text("%")
                    if adjustment != 0 {
                        Text(adjustment > 0 ? "+\(adjustment, specifier: "%.2f")" : "\(adjustment, specifier: "%.2f")")
                            .font(.caption)
                            .foregroundStyle(adjustment > 0 ? .green : .red)
                    }
                }
            }

            let totalPercent = participants.reduce(0) { $0 + (percents[$1.id] ?? 0) }
            let amounts = try? ExpenseMoneyLogic.allocate(total: total, weights: Dictionary(uniqueKeysWithValues: participants.map { ($0.id, percents[$0.id] ?? 0) }), adjustments: adjustments.filter { id, _ in participants.contains { $0.id == id } })
            let computed = amounts?.values.reduce(0, +) ?? 0

            HStack {
                Text("Total Percent")
                Spacer()
                Text("\(totalPercent, specifier: "%.0f")%")
                    .foregroundStyle(abs(totalPercent - 100) < 0.01 ? .green : .orange)
            }

            HStack {
                Text("Allocated")
                Spacer()
                Text(computed, format: .currency(code: "USD"))
            }

            AdjustmentsSection(
                participants: participants,
                adjustments: $adjustments,
                showAdjustments: $showAdjustments
            )
        }
    }
}

private struct ManualSplitView: View {
    let total: Double
    let participants: [GroupMember]
    @Binding var manualAmounts: [UUID: Double]
    @Binding var adjustments: [UUID: Double]
    @Binding var showAdjustments: Bool

    var body: some View {
        let amounts = try? ExpenseMoneyLogic.allocate(total: total, weights: Dictionary(uniqueKeysWithValues: participants.map { ($0.id, manualAmounts[$0.id] ?? 0) }), adjustments: adjustments.filter { id, _ in participants.contains { $0.id == id } })
        VStack(alignment: .leading, spacing: 8) {
            ForEach(participants) { p in
                let adjustment = adjustments[p.id] ?? 0
                HStack {
                    VStack(alignment: .leading) {
                        Text(p.name)
                        if let amount = amounts?[p.id] {
                            Text("Final share: \(ExpenseMoneyText.format(amount, currencyCode: "USD"))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    SmartCurrencyField(
                        amount: Binding(
                            get: { manualAmounts[p.id] ?? 0 },
                            set: { manualAmounts[p.id] = $0 }
                        ),
                        currency: "USD",
                        font: .system(size: 18, weight: .medium, design: .rounded),
                        alignment: .trailing
                    )
                    .frame(width: 100)
                    if adjustment != 0 {
                        Text(adjustment > 0 ? "+\(adjustment, specifier: "%.2f")" : "\(adjustment, specifier: "%.2f")")
                            .font(.caption)
                            .foregroundStyle(adjustment > 0 ? .green : .red)
                    }
                }
            }
            let sum = amounts?.values.reduce(0, +) ?? 0
            HStack {
                Text("Allocated")
                Spacer()
                Text(sum, format: .currency(code: "USD"))
            }
            HStack {
                Text("Remaining")
                Spacer()
                Text(total - sum, format: .currency(code: "USD"))
                    .foregroundStyle((total - sum).magnitude < AppMetrics.AddExpense.balanceTolerance ? .green : .orange)
            }

            AdjustmentsSection(
                participants: participants,
                adjustments: $adjustments,
                showAdjustments: $showAdjustments
            )
        }
    }
}

// MARK: - Shares Split View
private struct SharesSplitView: View {
    let total: Double
    let participants: [GroupMember]
    @Binding var shares: [UUID: Int]
    @Binding var adjustments: [UUID: Double]
    @Binding var showAdjustments: Bool

    private var totalShares: Int {
        participants.reduce(0) { $0 + (shares[$1.id] ?? 1) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(participants) { p in
                let memberShares = shares[p.id] ?? 1
                let adjustment = adjustments[p.id] ?? 0
                let amounts = try? ExpenseMoneyLogic.allocate(total: total, weights: Dictionary(uniqueKeysWithValues: participants.map { ($0.id, Double(shares[$0.id] ?? 1)) }), adjustments: adjustments.filter { id, _ in participants.contains { $0.id == id } })
                let finalAmount = amounts?[p.id] ?? 0
                let portion = total.isFinite && total > 0 ? finalAmount / total : 0

                VStack(spacing: 6) {
                    HStack {
                        Text(p.name)
                            .fontWeight(.medium)
                        Spacer()

                        // Stepper for shares
                        HStack(spacing: 12) {
                            Button {
                                let current = shares[p.id] ?? 1
                                if current > 0 {
                                    shares[p.id] = current - 1
                                    Haptics.impact(.light)
                                }
                            } label: {
                                Image(systemName: "minus.circle.fill")
                                    .font(.title2)
                                    .foregroundStyle((shares[p.id] ?? 1) > 0 ? AppTheme.brand : .secondary)
                            }
                            .disabled((shares[p.id] ?? 1) <= 0)

                            Text("\(memberShares)")
                                .font(.system(size: 18, weight: .bold, design: .rounded))
                                .frame(minWidth: 30)

                            Button {
                                let current = shares[p.id] ?? 1
                                shares[p.id] = current + 1
                                Haptics.impact(.light)
                            } label: {
                                Image(systemName: "plus.circle.fill")
                                    .font(.title2)
                                    .foregroundStyle(AppTheme.brand)
                            }
                        }
                    }

                    // Portion bar
                    GeometryReader { geometry in
                        ZStack(alignment: .leading) {
                            RoundedRectangle(cornerRadius: 4)
                                .fill(AppTheme.card)
                            RoundedRectangle(cornerRadius: 4)
                                .fill(AppTheme.brand)
                                .frame(width: max(0, geometry.size.width * portion))
                                .animation(AppAnimation.springy, value: portion)
                        }
                    }
                    .frame(height: 8)

                    HStack {
                        Text("\(Int(portion * 100))% of total")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        if adjustment != 0 {
                            Text(adjustment > 0 ? "+\(adjustment, specifier: "%.2f")" : "\(adjustment, specifier: "%.2f")")
                                .font(.caption)
                                .foregroundStyle(adjustment > 0 ? .green : .red)
                        }
                        Text(finalAmount, format: .currency(code: "USD"))
                            .fontWeight(.medium)
                    }
                }
                .padding(.vertical, 4)
            }

            Divider()

            HStack {
                Text("Total Shares")
                Spacer()
                Text("\(totalShares)")
                    .fontWeight(.bold)
            }

            AdjustmentsSection(
                participants: participants,
                adjustments: $adjustments,
                showAdjustments: $showAdjustments
            )
        }
    }
}

// MARK: - Itemized Split View
private struct ItemizedSplitView: View {
    let total: Double
    let participants: [GroupMember]
    @Binding var itemizedAmounts: [UUID: Double]
    @Binding var subtotal: Double
    @Binding var tax: Double
    @Binding var tip: Double
    @Binding var autoDistributeTaxTip: Bool

    /// Computed subtotal from sum of all item inputs
    private var itemsSubtotal: Double {
        participants.reduce(0) { $0 + (itemizedAmounts[$1.id] ?? 0) }
    }

    /// Derived "Tax, Tips, & Fees" = total - itemsSubtotal
    private var taxTipsFees: Double {
        total - itemsSubtotal
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            // Section: Each Person's Items
            Text("Each Person's Items")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)

            ForEach(participants) { p in
                HStack {
                    Text(p.name)
                    Spacer()
                    SmartCurrencyField(
                        amount: Binding(
                            get: { itemizedAmounts[p.id] ?? 0 },
                            set: { itemizedAmounts[p.id] = $0 }
                        ),
                        currency: "USD",
                        font: .system(size: 18, weight: .medium, design: .rounded),
                        alignment: .trailing
                    )
                    .frame(width: 100)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(AppTheme.card)
                    )
                }
            }

            Divider()

            // Section: Subtotal (read-only, derived from items)
            HStack {
                Text("Subtotal")
                    .foregroundStyle(.secondary)
                Spacer()
                Text(itemsSubtotal, format: .currency(code: "USD"))
                    .fontWeight(.medium)
            }

            // Section: Tax, Tips, & Fees (read-only, derived)
            HStack {
                Text("Tax, Tips, & Fees")
                    .foregroundStyle(.secondary)
                Spacer()
                Text(taxTipsFees, format: .currency(code: "USD"))
                    .fontWeight(.medium)
                    .foregroundStyle(taxTipsFees < 0 ? .red : .primary)
            }

            // Warning if items exceed total
            if taxTipsFees < 0 {
                HStack {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text("Items exceed total by ")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    + Text(abs(taxTipsFees), format: .currency(code: "USD"))
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }

            Divider()

            // Section: Preview (Smartly Distributed) - always shown
            Text("Preview (Smartly Distributed)")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)

            ForEach(participants) { p in
                let userItems = itemizedAmounts[p.id] ?? 0
                let amounts = try? ExpenseMoneyLogic.allocate(total: total, weights: Dictionary(uniqueKeysWithValues: participants.map { ($0.id, itemizedAmounts[$0.id] ?? 0) }))
                let finalAmount = amounts?[p.id] ?? 0
                let feesShare = finalAmount - userItems

                ItemizedPreviewRow(
                    name: p.name,
                    userItems: userItems,
                    feesShare: feesShare,
                    finalAmount: finalAmount,
                    showDetails: itemsSubtotal > 0 && taxTipsFees != 0,
                    isNegativeFees: taxTipsFees < 0
                )
            }

            Divider()

            // Grand Total confirmation
            HStack {
                Text("Grand Total")
                    .fontWeight(.semibold)
                Spacer()
                Text(total, format: .currency(code: "USD"))
                    .fontWeight(.semibold)
            }
        }
        .onChange(of: itemsSubtotal) { _, newSubtotal in
            // Keep the subtotal binding in sync (for computedSplits compatibility)
            subtotal = newSubtotal
            // Store derived fees in tax, set tip to 0 (minimal change approach)
            tax = taxTipsFees
            tip = 0
        }
        .onAppear {
            // Ensure always-on smart distribution
            autoDistributeTaxTip = true
        }
    }
}

// MARK: - Itemized Preview Row
private struct ItemizedPreviewRow: View {
    let name: String
    let userItems: Double
    let feesShare: Double
    let finalAmount: Double
    let showDetails: Bool
    let isNegativeFees: Bool

    private var currencyCode: String {
        "USD"
    }

    var body: some View {
        VStack(spacing: 4) {
            HStack {
                Text(name)
                    .fontWeight(.medium)
                Spacer()
                Text(finalAmount, format: .currency(code: currencyCode))
                    .fontWeight(.semibold)
                    .foregroundStyle(AppTheme.brand)
            }

            if showDetails {
                HStack {
                    Text("Items: \(userItems.formatted(.currency(code: currencyCode)))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    let feeLabel = feesShare >= 0 ? "+" : ""
                    Text("\(feeLabel)\(feesShare.formatted(.currency(code: currencyCode))) fees")
                        .font(.caption)
                        .foregroundStyle(isNegativeFees ? .red : .secondary)
                }
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Adjustments Section
private struct AdjustmentsSection: View {
    let participants: [GroupMember]
    @Binding var adjustments: [UUID: Double]
    @Binding var showAdjustments: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
                .padding(.vertical, 4)

            Button {
                withAnimation(AppAnimation.springy) {
                    showAdjustments.toggle()
                }
                Haptics.impact(.light)
            } label: {
                HStack {
                    Image(systemName: showAdjustments ? "chevron.down.circle.fill" : "plus.circle.fill")
                        .foregroundStyle(AppTheme.brand)
                    Text("Adjustments")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    if !adjustments.isEmpty {
                        let totalAdjustments = adjustments.values.reduce(0, +)
                        Text(totalAdjustments > 0 ? "+\(totalAdjustments, specifier: "%.2f")" : "\(totalAdjustments, specifier: "%.2f")")
                            .font(.caption)
                            .foregroundStyle(totalAdjustments > 0 ? .green : totalAdjustments < 0 ? .red : .secondary)
                    }
                }
            }
            .buttonStyle(.plain)

            if showAdjustments {
                VStack(spacing: 8) {
                    Text("Move whole cents between people. Adjustments must total zero.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    ForEach(participants) { p in
                        HStack {
                            Text(p.name)
                                .font(.subheadline)
                            Spacer()

                            HStack(spacing: 8) {
                                Button {
                                    let current = adjustments[p.id] ?? 0
                                    adjustments[p.id] = current - 1
                                    Haptics.impact(.light)
                                } label: {
                                    Image(systemName: "minus.circle")
                                        .foregroundStyle(.red)
                                }

                                TextField("0", value: Binding(
                                    get: { adjustments[p.id] ?? 0 },
                                    set: { adjustments[p.id] = $0 }
                                ), format: .number.precision(.fractionLength(2)))
                                .keyboardType(.decimalPad)
                                .multilineTextAlignment(.center)
                                .frame(width: 70)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(AppTheme.card)
                                )

                                Button {
                                    let current = adjustments[p.id] ?? 0
                                    adjustments[p.id] = current + 1
                                    Haptics.impact(.light)
                                } label: {
                                    Image(systemName: "plus.circle")
                                        .foregroundStyle(.green)
                                }
                            }
                        }
                    }

                    if !adjustments.isEmpty {
                        Button {
                            withAnimation(AppAnimation.springy) {
                                adjustments.removeAll()
                            }
                            Haptics.notify(.warning)
                        } label: {
                            Text("Clear All Adjustments")
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                        .padding(.top, 4)
                    }
                }
                .padding(.leading, 8)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }
}
