import SwiftUI
import UIKit

enum SettlementErrorPresentation {
    static let fallbackMessage = "We couldn't update this settlement. Please try again."

    static func message(for error: Error?) -> String {
        error?.userFacingMessage(fallback: fallbackMessage) ?? fallbackMessage
    }
}

struct ExpenseDetailView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.rootTabLayout) private var tabLayout
    @EnvironmentObject var store: AppStore
    let expense: Expense

    @State private var showSettleSheet = false
    @State private var settleMode: SettleMode = .settle
    @State private var settlementError: PayBackError?
    @State private var showSettlementError = false

    // True when the current user paid for this expense
    private var iAmPayer: Bool { store.isMe(expense.paidByMemberId, in: expense) }

    // Non-payer splits only (these are the people who owe)
    private var debtSplits: [ExpenseSplit] {
        expense.splits.filter { !store.areSamePerson($0.memberId, expense.paidByMemberId, in: expense) }
    }

    private var payerShare: IdentitySplitSummary {
        SettlementAmountLogic.identitySummary(for: expense) { id in
            store.areSamePerson(id, expense.paidByMemberId, in: expense)
        }
    }

    private var isDirect: Bool {
        store.resolvedContextKind(for: expense) == .direct
    }

    private var isSettlementPending: Bool {
        store.isSettlementPending(for: expense.id)
    }

    // At least one debtor has settled — show unsettle option
    private var anyDebtorSettled: Bool {
        store.hasSettledDebtor(in: expense)
    }

    // Non-payer: the current user's own split (nil if user is payer)
    private var myDebtSummary: IdentitySplitSummary {
        SettlementAmountLogic.identitySummary(for: expense, matchesIdentity: { store.isMe($0, in: expense) })
    }

    var body: some View {
        ZStack {
            ScrollView(showsIndicators: false) {
                VStack(spacing: 24) {
                    headerCard
                    if let notes = expense.notes, !notes.isEmpty {
                        notesSection(notes)
                    }
                    paymentDetailsSection

                    if expense.hasSubexpenses, let subexpenses = expense.subexpenses {
                        costBreakdownSection(subexpenses)
                    }

                    actionButtonsSection
                }
                .padding(.vertical, 16)
                .background(Color.clear)
            }
            .padding(.bottom, tabLayout.raisedButtonClearance)
        }
        .navigationTitle("Expense Details")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if store.canDeleteExpense(expense) {
                    Menu {
                        if iAmPayer && !isSettlementPending {
                            if !store.isSettledForDisplay(expense) {
                                Button {
                                    settleMode = .settle
                                    showSettleSheet = true
                                } label: {
                                    Label("Settle Expense", systemImage: "checkmark.circle")
                                }
                            }
                            if anyDebtorSettled {
                                Button {
                                    settleMode = .unsettle
                                    showSettleSheet = true
                                } label: {
                                    Label("Unsettle Expense", systemImage: "arrow.uturn.backward.circle")
                                }
                            }
                            Divider()
                        }
                        Button(role: .destructive) {
                            settleMode = .delete
                            showSettleSheet = true
                        } label: {
                            Label("Delete Expense", systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
        }
        .sheet(isPresented: $showSettleSheet) {
            // selfOnly = true for non-payers unsettling their own share only
            SettleExpenseSheet(expense: expense, mode: settleMode, selfOnly: !iAmPayer)
        }
        .alert("Unable to Update Settlement", isPresented: $showSettlementError) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(SettlementErrorPresentation.message(for: settlementError))
        }
    }

    // MARK: - Header Card

    private func notesSection(_ notes: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Notes", systemImage: "note.text")
                .font(.system(.headline, design: .rounded, weight: .semibold))
            Text(notes)
                .font(.body)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(20)
        .background(AppTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    private var headerCard: some View {
        VStack(spacing: 10) {
            GroupIcon(name: expense.description)
                .frame(width: 44, height: 44)

            VStack(spacing: 4) {
                Text(expense.description)
                    .font(.system(.title2, design: .rounded, weight: .bold))
                if store.isGroupExpense(expense), let group = store.group(by: expense.groupId), group.isDirect != true {
                    Label(group.name, systemImage: "person.2")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .multilineTextAlignment(.center)

            Text(ExpenseMoneyText.format(expense.totalAmount, currencyCode: expense.currencyCode))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .font(.system(.title, design: .rounded, weight: .bold))
                .foregroundStyle(AppTheme.brandInk)

            Text(expense.date, style: .date)
                .font(.system(.body, design: .rounded))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
        .background(AppTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 20))
        .overlay(
            RoundedRectangle(cornerRadius: 20)
                .stroke(
                    LinearGradient(
                        colors: [
                            AppTheme.brand.opacity(0.2),
                            AppTheme.brand.opacity(0.1),
                            AppTheme.brand.opacity(0.05)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 2
                )
        )
        .shadow(color: AppTheme.brand.opacity(0.1), radius: 12, x: 0, y: 6)
        .padding(.horizontal, 16)
    }

    // MARK: - Payment Details

    private var paymentDetailsSection: some View {
        VStack(spacing: 16) {
            HStack {
                Text("Payment Details")
                    .font(.system(.headline, design: .rounded, weight: .semibold))
                Spacer()
            }
            .padding(.horizontal, 20)

            VStack(spacing: 12) {
                PaymentDetailRow(
                    title: "Paid by",
                    value: memberName(for: expense.paidByMemberId),
                    isHighlighted: iAmPayer
                )

                // A share of the original total, never a debt to settle.
                let payer = payerShare
                if payer.hasMatchingSplits {
                    PaymentDetailRow(
                        title: iAmPayer ? "Your share" : "\(memberName(for: expense.paidByMemberId))’s share",
                        value: currency(payer.totalAmount),
                        isHighlighted: false
                    )
                }

                ForEach(debtSplits) { split in
                    let isMe = store.isMe(split.memberId, in: expense)
                    let name = isMe ? "You" : memberName(for: split.memberId)
                    let verb = split.isSettled ? "repaid" : (isMe ? "owe" : "owes")
                    HStack {
                        PaymentDetailRow(
                            title: "\(name) \(verb)",
                            value: currency(split.amount),
                            isHighlighted: isMe
                        )
                        if split.isSettled {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                                .font(.system(size: 16, weight: .semibold))
                        } else {
                            Image(systemName: "clock.circle.fill")
                                .foregroundStyle(AppTheme.settlementOrange)
                                .font(.system(size: 16, weight: .semibold))
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
        }
    }

    // MARK: - Cost Breakdown

    private func costBreakdownSection(_ subexpenses: [Subexpense]) -> some View {
        VStack(spacing: 16) {
            HStack {
                Text("Cost Breakdown")
                    .font(.system(.headline, design: .rounded, weight: .semibold))
                Spacer()
                Text("\(subexpenses.count) items")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 20)

            VStack(spacing: 8) {
                ForEach(subexpenses) { sub in
                    HStack {
                        Text("Entry")
                            .font(.system(.body, design: .rounded))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(ExpenseMoneyText.format(sub.amount, currencyCode: expense.currencyCode))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .font(.system(.body, design: .rounded, weight: .medium))
                    }
                    .padding(.horizontal, 16)
                }
            }
        }
    }

    // MARK: - Action Buttons

    @ViewBuilder
    private var actionButtonsSection: some View {
        if isSettlementPending {
            HStack(spacing: 10) {
                ProgressView()
                Text("Updating settlement…")
                    .font(.system(.subheadline, design: .rounded, weight: .medium))
            }
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
            .background(AppTheme.card)
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .padding(.horizontal, 16)
        } else if iAmPayer {
            payerActionButtons
        } else {
            nonPayerActionButtons
        }
    }

    // Payer: direct expenses are always immediate; group expenses open the multi-select sheet
    private var payerActionButtons: some View {
        VStack(spacing: 10) {
            if !store.isSettledForDisplay(expense) {
                Button(action: {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    if isDirect {
                        runSettlementAction {
                            try await store.settleExpenseForMembers(
                                expense,
                                memberIds: Set(debtSplits.map(\.memberId))
                            )
                        }
                    } else {
                        settleMode = .settle
                        showSettleSheet = true
                    }
                }) {
                    HStack {
                        Image(systemName: "checkmark.circle.fill")
                        Text("Settle Expense")
                    }
                    .font(.system(.headline, design: .rounded, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
                    .background(AppTheme.brand)
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                }
            } else {
                HStack {
                    Image(systemName: "checkmark.circle.fill")
                    Text("Expense Settled")
                }
                .font(.system(.headline, design: .rounded, weight: .semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
                .background(.green)
                .clipShape(RoundedRectangle(cornerRadius: 16))
            }

            // Unsettle — only visible if at least one debtor has settled
            if anyDebtorSettled {
                Button(action: {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    if isDirect {
                        runSettlementAction {
                            try await store.unsettleExpenseForMembers(
                                expense,
                                memberIds: Set(debtSplits.filter(\.isSettled).map(\.memberId))
                            )
                        }
                    } else {
                        settleMode = .unsettle
                        showSettleSheet = true
                    }
                }) {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.uturn.backward.circle")
                            .font(.system(size: 15, weight: .medium))
                        Text("Unsettle")
                            .font(.system(.subheadline, design: .rounded, weight: .medium))
                    }
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(AppTheme.card)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                }
            }
        }
        .padding(.horizontal, 16)
    }

    // Non-payer: one-tap settle, or settled badge + unsettle option
    @ViewBuilder
    private var nonPayerActionButtons: some View {
        if !iAmPayer && myDebtSummary.hasMatchingSplits {
            VStack(spacing: 10) {
                if myDebtSummary.isFullySettled {
                    // Settled badge
                    HStack {
                        Image(systemName: "checkmark.circle.fill")
                        Text("Expense Settled")
                    }
                    .font(.system(.headline, design: .rounded, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
                    .background(.green)
                    .clipShape(RoundedRectangle(cornerRadius: 16))

                    // Unsettle my share — immediate, no sheet
                    Button(action: {
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        runSettlementAction {
                            try await store.unsettleExpenseForCurrentUser(expense)
                        }
                    }) {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.uturn.backward.circle")
                                .font(.system(size: 15, weight: .medium))
                            Text("Unsettle")
                                .font(.system(.subheadline, design: .rounded, weight: .medium))
                        }
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(AppTheme.card)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                    }
                } else {
                    Button(action: {
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        runSettlementAction {
                            try await store.settleExpenseForCurrentUser(expense)
                        }
                    }) {
                        HStack {
                            Image(systemName: "checkmark.circle.fill")
                            Text("Settle Expense")
                        }
                        .font(.system(.headline, design: .rounded, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                        .background(AppTheme.brand)
                        .clipShape(RoundedRectangle(cornerRadius: 16))
                    }
                    if debtSplits.contains(where: { store.isMe($0.memberId, in: expense) && $0.isSettled }) {
                        Button("Mark my paid shares unpaid") {
                            runSettlementAction {
                                try await store.unsettleExpenseForCurrentUser(expense)
                            }
                        }
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 8)
                    }
                }
            }
            .padding(.horizontal, 16)
        }
    }

    // MARK: - Helpers

    private func memberName(for id: UUID) -> String {
        store.participantDisplayName(memberId: id, in: expense)
    }

    private func currency(_ amount: Double) -> String {
        ExpenseMoneyText.format(amount, currencyCode: expense.currencyCode)
    }

    private func runSettlementAction(_ action: @escaping () async throws -> Void) {
        Task {
            do {
                try await action()
            } catch let error as PayBackError {
                settlementError = error
                showSettlementError = true
            } catch {
                settlementError = .underlying(message: error.localizedDescription)
                showSettlementError = true
            }
        }
    }
}

// MARK: - Supporting Views

struct PaymentDetailRow: View {
    @Environment(\.dynamicTypeSize) private var textSize
    let title: String
    let value: String
    let isHighlighted: Bool

    var body: some View {
        textSize.purchaseRow(spacing: 4) {
            Text(title)
                .font(.system(.body, design: .rounded))
                .foregroundStyle(isHighlighted ? .primary : .secondary)

            if !textSize.isAccessibilitySize { Spacer() }

            Text(value)
                .font(.system(.body, design: .rounded, weight: isHighlighted ? .semibold : .regular))
                .foregroundStyle(isHighlighted ? AppTheme.brandInk : .primary)
                .monospacedDigit().layoutPriority(1)
        }
        .accessibilityElement(children: .combine)
        .padding(.vertical, 8)
        .padding(.horizontal, 16)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(isHighlighted ? AppTheme.brand.opacity(0.1) : Color.clear)
        )
    }
}

// MARK: - Settlement Mode

enum SettleMode {
    case settle
    case unsettle
    case delete
}

// MARK: - Settlement Sheet (Payer multi-select)

struct SettleExpenseSheet: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss
    let expense: Expense
    let mode: SettleMode
    /// When true, only shows the current user's own split (non-payer unsettling their own share).
    var selfOnly: Bool = false

    @State private var selectedRowIds: Set<UUID> = []
    @State private var showDeleteConfirm = false
    @State private var settlementError: PayBackError?
    @State private var showSettlementError = false

    // Summary rows are for selection only. Persisted splits keep their IDs,
    // individual amounts and settlement flags.
    private var debtSplits: [ExpenseSettlementSelection.Row] {
        let raw = expense.splits.filter {
            !store.areSamePerson($0.memberId, expense.paidByMemberId, in: expense) && (!selfOnly || store.isMe($0.memberId, in: expense))
        }
        return ExpenseSettlementSelection.summaries(
            rows: raw, selectingSettled: mode == .unsettle,
            equivalent: { store.areSamePerson($0, $1, in: expense) }
        )
    }

    private func isSelectable(_ split: ExpenseSettlementSelection.Row) -> Bool {
        mode != .delete && split.isSelectable
    }

    private var selectableSplits: [ExpenseSettlementSelection.Row] { debtSplits.filter { isSelectable($0) } }

    private var selectedSplitIds: Set<UUID> {
        Set(selectableSplits.filter { selectedRowIds.contains($0.id) }.flatMap(\.splitIds))
    }

    private var allSelected: Bool {
        !selectableSplits.isEmpty && selectableSplits.allSatisfy { selectedRowIds.contains($0.id) }
    }

    private var isConfirmEnabled: Bool {
        !selectedSplitIds.isEmpty && !store.isSettlementPending(for: expense.id)
    }

    private var accentColor: Color {
        switch mode {
        case .settle:   return .green
        case .unsettle: return .orange
        case .delete:   return .red
        }
    }

    private var navigationTitle: String {
        switch mode {
        case .settle:   return "Settle Expense"
        case .unsettle: return "Unsettle Expense"
        case .delete:   return "Delete Expense"
        }
    }

    private var icon: String {
        switch mode {
        case .settle:   return "checkmark.circle.fill"
        case .unsettle: return "arrow.uturn.backward.circle.fill"
        case .delete:   return "trash.fill"
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                sheetHeader

                if mode == .delete {
                    deleteBody
                } else {
                    selectionBody
                }
            }
            .background(AppTheme.background)
            .navigationTitle(navigationTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .onAppear { seedSelection() }
            .confirmationDialog(
                "Delete Expense",
                isPresented: $showDeleteConfirm,
                titleVisibility: .visible
            ) {
                Button("Delete for Everyone", role: .destructive) {
                    store.deleteExpense(expense)
                    dismiss()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This will permanently remove \"\(expense.description)\" for all participants.")
            }
            .alert("Unable to Update Settlement", isPresented: $showSettlementError) {
                Button("OK", role: .cancel) { }
            } message: {
                Text(SettlementErrorPresentation.message(for: settlementError))
            }
        }
    }

    // MARK: - Sheet Header

    private var sheetHeader: some View {
        VStack(spacing: 8) {
            ZStack {
                Circle()
                    .fill(accentColor.opacity(0.12))
                    .frame(width: 64, height: 64)
                Image(systemName: icon)
                    .font(.system(size: 28, weight: .semibold))
                    .foregroundStyle(accentColor)
            }
            .padding(.top, 24)

            Text(navigationTitle)
                .font(.system(.title2, design: .rounded, weight: .bold))

            Text(expense.description)
                .font(.system(.subheadline, design: .rounded))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
        }
        .padding(.bottom, 20)
    }

    // MARK: - Selection Body

    private var selectionBody: some View {
        VStack(spacing: 0) {
            // Select All / Deselect All pill — hidden for single-person self unsettle
            if !selfOnly && !selectableSplits.isEmpty {
                Button(action: toggleSelectAll) {
                    HStack(spacing: 6) {
                        Image(systemName: allSelected ? "checkmark.circle.fill" : "circle.dotted")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(allSelected ? accentColor : .secondary)
                        Text(allSelected ? "Deselect All" : "Select All")
                            .font(.system(.subheadline, design: .rounded, weight: .medium))
                            .foregroundStyle(allSelected ? accentColor : .secondary)
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                    .background(
                        Capsule()
                            .fill(allSelected ? accentColor.opacity(0.1) : Color.secondary.opacity(0.08))
                    )
                }
                .animation(.spring(response: 0.3, dampingFraction: 0.7), value: allSelected)
                .padding(.bottom, 14)
            }

            // Rows for all debtors
            ScrollView(showsIndicators: false) {
                VStack(spacing: 10) {
                    ForEach(Array(debtSplits.enumerated()), id: \.element.id) { index, split in
                        let selectable = isSelectable(split)
                        SplitSelectionRow(
                            name: memberName(for: split.memberId),
                            amount: split.amount,
                            currencyCode: expense.currencyCode,
                            isSelected: selectedRowIds.contains(split.id),
                            isDisabled: !selectable,
                            accentColor: accentColor,
                            revealDelay: Double(index) * 0.045
                        ) {
                            guard selectable else { return }
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.72)) {
                                if selectedRowIds.contains(split.id) {
                                    selectedRowIds.remove(split.id)
                                } else {
                                    selectedRowIds.insert(split.id)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            }

            Spacer(minLength: 0)

            // Bottom buttons
            VStack(spacing: 10) {
                Button(action: confirmAction) {
                    HStack(spacing: 8) {
                        Image(systemName: icon)
                        Text(confirmLabel)
                    }
                    .font(.system(.headline, design: .rounded, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
                    .background(
                        RoundedRectangle(cornerRadius: 16)
                            .fill(isConfirmEnabled ? accentColor : Color.secondary.opacity(0.25))
                    )
                }
                .disabled(!isConfirmEnabled)
                .animation(.easeInOut(duration: 0.18), value: isConfirmEnabled)

                if !selfOnly && store.canDeleteExpense(expense) {
                    Button(action: { showDeleteConfirm = true }) {
                        HStack(spacing: 6) {
                            Image(systemName: "trash")
                                .font(.system(size: 13, weight: .medium))
                            Text("Delete Expense")
                                .font(.system(.subheadline, design: .rounded, weight: .medium))
                        }
                        .foregroundStyle(.red.opacity(0.75))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 20)
        }
    }

    // MARK: - Delete Body

    private var deleteBody: some View {
        VStack(spacing: 20) {
            Text("This will permanently remove this expense for all participants.")
                .font(.system(.body, design: .rounded))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)

            Spacer()

            Button(action: { showDeleteConfirm = true }) {
                Text("Delete Expense")
                    .font(.system(.headline, design: .rounded, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
                    .background(.red)
                    .clipShape(RoundedRectangle(cornerRadius: 16))
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 20)
        }
    }

    // MARK: - Helpers

    private var confirmLabel: String {
        let n = selectedRowIds.count
        guard n > 0 else {
            return mode == .unsettle ? "Unsettle" : "Mark as Paid"
        }
        let suffix = n == 1 ? "1 Person" : "\(n) People"
        return mode == .unsettle ? "Unsettle \(suffix)" : "Mark \(suffix) as Paid"
    }

    private func seedSelection() {
        selectedRowIds = Set(selectableSplits.map(\.id))
    }

    private func toggleSelectAll() {
        withAnimation(.spring(response: 0.3, dampingFraction: 0.75)) {
            if allSelected {
                selectedRowIds.removeAll()
            } else {
                selectedRowIds = Set(selectableSplits.map(\.id))
            }
        }
    }

    private func confirmAction() {
        guard isConfirmEnabled else { return }
        switch mode {
        case .settle:
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            runSettlementAction {
                try await store.settleExpenseForSplits(expense, splitIds: selectedSplitIds)
            }
        case .unsettle:
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            runSettlementAction {
                try await store.unsettleExpenseForSplits(expense, splitIds: selectedSplitIds)
            }
        case .delete:
            showDeleteConfirm = true
        }
    }

    private func memberName(for id: UUID) -> String {
        store.participantDisplayName(memberId: id, in: expense)
    }

    private func runSettlementAction(_ action: @escaping () async throws -> Void) {
        Task {
            do {
                try await action()
                dismiss()
            } catch let error as PayBackError {
                settlementError = error
                showSettlementError = true
            } catch {
                settlementError = .underlying(message: error.localizedDescription)
                showSettlementError = true
            }
        }
    }
}

// MARK: - Split Selection Row

struct SplitSelectionRow: View {
    let name: String
    let amount: Double
    var currencyCode: String? = nil
    let isSelected: Bool
    let isDisabled: Bool
    let accentColor: Color
    let revealDelay: Double
    let onTap: () -> Void

    @State private var appeared = false

    private var currencyString: String {
        ExpenseMoneyText.format(amount, currencyCode: currencyCode)
    }

    // Disabled rows show a muted, locked appearance
    private var rowBackground: Color {
        if isDisabled { return Color.secondary.opacity(0.04) }
        return isSelected ? accentColor.opacity(0.07) : AppTheme.card
    }

    private var rowBorder: Color {
        if isDisabled { return Color.clear }
        return isSelected ? accentColor.opacity(0.35) : Color.clear
    }

    private var avatarFill: Color {
        if isDisabled { return Color.secondary.opacity(0.07) }
        return isSelected ? accentColor.opacity(0.15) : Color.secondary.opacity(0.1)
    }

    private var avatarForeground: Color {
        if isDisabled { return .secondary.opacity(0.4) }
        return isSelected ? accentColor : .secondary
    }

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 0) {
                // Avatar
                ZStack {
                    Circle()
                        .fill(avatarFill)
                        .frame(width: 42, height: 42)
                    Text(name.prefix(1).uppercased())
                        .font(.system(.body, design: .rounded, weight: .semibold))
                        .foregroundStyle(avatarForeground)
                }
                .animation(.spring(response: 0.28, dampingFraction: 0.7), value: isSelected)

                // Name + amount
                VStack(alignment: .leading, spacing: 2) {
                    Text(name)
                        .font(.system(.body, design: .rounded, weight: .medium))
                        .foregroundStyle(isDisabled ? Color.secondary.opacity(0.5) : Color.primary)
                    Text(currencyString)
                        .font(.system(.caption, design: .rounded))
                        .foregroundStyle(.secondary.opacity(isDisabled ? 0.4 : 1))
                }
                .padding(.leading, 12)
                .offset(x: appeared ? 0 : 12)
                .opacity(appeared ? 1 : 0)

                Spacer()

                // Selection bubble or lock icon
                ZStack {
                    if isDisabled {
                        // Grayed lock indicator
                        Image(systemName: "minus.circle")
                            .font(.system(size: 18, weight: .light))
                            .foregroundStyle(Color.secondary.opacity(0.3))
                    } else {
                        Circle()
                            .strokeBorder(
                                isSelected ? accentColor : Color.secondary.opacity(0.3),
                                lineWidth: 2
                            )
                            .frame(width: 26, height: 26)
                            .background(Circle().fill(isSelected ? accentColor : Color.clear))
                        if isSelected {
                            Image(systemName: "checkmark")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(.white)
                        }
                    }
                }
                .frame(width: 28, height: 28)
                .scaleEffect(appeared ? 1 : 0.35)
                .offset(x: appeared ? 0 : 14)
                .opacity(appeared ? 1 : 0)
                .animation(.spring(response: 0.28, dampingFraction: 0.7), value: isSelected)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .background(
                RoundedRectangle(cornerRadius: 14)
                    .fill(rowBackground)
                    .overlay(
                        RoundedRectangle(cornerRadius: 14)
                            .strokeBorder(rowBorder, lineWidth: 1.5)
                    )
            )
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .onAppear {
            withAnimation(
                .spring(response: 0.44, dampingFraction: 0.78)
                .delay(revealDelay + 0.06)
            ) {
                appeared = true
            }
        }
    }
}
