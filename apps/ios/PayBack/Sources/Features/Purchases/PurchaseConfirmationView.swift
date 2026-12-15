import SwiftUI

/// Uses AddExpenseView's existing save, duplicate alert and rollback behavior.
struct PurchaseConfirmationView: View {
    @Environment(\.dynamicTypeSize) private var textSize
    @EnvironmentObject private var store: AppStore
    let draft: PurchaseExpenseDraft
    let group: SpendingGroup
    @Binding var title: String
    let saving: Bool
    let validation: String?
    let onRefine: (PurchaseEntryMode?) -> Void
    let onSave: () -> Void
    @FocusState private var editingTitle: Bool

    private var bill: PurchaseBill { draft.bill }
    private var participants: [GroupMember] { group.members.filter { draft.amounts[$0.id] != nil } }
    private var remainder: Int64 {
        bill.totalMinor - draft.amounts.values.compactMap { ExpenseMoneyLogic.cents($0) }.reduce(0, +)
    }
    private func name(_ member: GroupMember) -> String { store.isMe(member.id) ? "You" : member.name }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    VStack(spacing: 6) {
                        Text(PurchaseStyle.money(bill.totalMinor))
                            .font(.system(.largeTitle, design: .rounded, weight: .bold))
                            .monospacedDigit().minimumScaleFactor(0.65).lineLimit(1)
                        let payer = group.members.first { $0.id == draft.payerID }.map(name) ?? "Unknown"
                        Text(group.isDirect == true ? "\(payer) paid" : "\(payer) paid · \(group.name)").font(.subheadline.weight(.medium))
                            .multilineTextAlignment(.center)
                        textSize.purchaseRow(spacing: 7, alignment: .center) {
                            Text(bill.date, format: .dateTime.month(.abbreviated).day().year())
                                .foregroundStyle(.secondary)
                            if !textSize.isAccessibilitySize { Text("·").foregroundStyle(.secondary) }
                            Label(draft.method.rawValue, systemImage: draft.method.symbol)
                                .foregroundStyle(PurchaseStyle.ink)
                        }.font(.footnote.weight(.medium))
                    }
                    .padding(.vertical, 4)

                    HStack {
                        Image(systemName: "pencil").foregroundStyle(PurchaseStyle.ink)
                        TextField("Expense title", text: $title, axis: .vertical)
                            .accessibilityLabel("Shared expense title")
                            .focused($editingTitle).lineLimit(1...3)
                            .font(.headline)
                    }.purchaseCard()

                    SplitReviewCard(members: participants, myID: participants.first { store.isMe($0.id) }?.id, amounts: draft.amounts,
                                    subtotals: draft.itemSubtotals, remainder: remainder) {
                        onRefine(.amounts)
                    }

                    if !bill.items.isEmpty { breakdown }

                    Label(bill.isImported
                        ? "Only the title, date, total and split are shared. The original purchase stays in your private inbox."
                        : "Only the title, date, total and split are shared. PayBack won’t save the receipt or item breakdown.",
                        systemImage: "lock")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                .padding(18)
                .disabled(saving)
            }
            .background(PurchaseStyle.background)
            .purchaseTitle("Review expense")
            .scrollDismissesKeyboard(.interactively)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Back", systemImage: "chevron.left") { onRefine(nil) }.disabled(saving)
                }
                if editingTitle {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { editingTitle = false }
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 6) {
                    if !editingTitle && !saving {
                        Button("Change with words", systemImage: "text.bubble") { onRefine(.describe) }
                            .font(.subheadline.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 36)
                    }
                    if let validation { Text(validation).font(.footnote).multilineTextAlignment(.center) }
                    PurchaseAction(title: saving ? "Saving…" : "Save expense", icon: "checkmark",
                                   busy: saving, action: onSave)
                        .disabled(saving || validation != nil || remainder != 0)
                        .accessibilityIdentifier("purchase.confirm")
                }
                .purchaseFooter()
            }
        }
        .tint(PurchaseStyle.ink)
        .interactiveDismissDisabled(saving)
    }

    private var breakdown: some View {
        VStack(alignment: .leading, spacing: 14) {
            textSize.purchaseRow {
                Text(bill.isCombined ? "Purchases" : "Receipt").font(.headline)
                if !textSize.isAccessibilitySize { Spacer() }
                Button("Assign items") { onRefine(.items) }.font(.subheadline.weight(.medium))
            }
            ForEach(bill.items) { item in
                VStack(alignment: .leading, spacing: 3) {
                    PurchaseAmountRow(title: item.name, cents: item.amountMinor)
                    if case .items(let choices) = draft.interpretation {
                        let people = participants.filter { choices[item.id]?.contains($0.id) == true }
                        Text(people.map(name).joined(separator: ", "))
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            if bill.tax + bill.tip + bill.discount > 0 {
                Divider()
                if bill.tax != 0 { PurchaseAmountRow(title: "Tax", cents: bill.tax) }
                if bill.tip != 0 { PurchaseAmountRow(title: "Tip", cents: bill.tip) }
                if bill.discount != 0 { PurchaseAmountRow(title: "Discount", cents: -bill.discount) }
                Text(draft.itemSubtotals == nil ?
                     "The split uses the final total, including adjustments." :
                     "Tax, tip and discounts follow each person’s item subtotal. PayBack distributes leftover cents so every share adds up.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }.purchaseCard()
    }
}

extension PurchaseDraftMethod {
    var symbol: String {
        switch self {
        case .device: return "sparkles"
        case .typed: return "text.bubble"
        case .equal: return "equal.circle"
        case .items: return "list.bullet"
        case .manual: return "dollarsign.circle"
        }
    }
}

struct SplitReviewCard: View {
    @Environment(\.dynamicTypeSize) private var textSize
    let members: [GroupMember]
    let myID: UUID?
    let amounts: [UUID: Double]
    var subtotals: [UUID: Int64]?
    let remainder: Int64
    let onEdit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            textSize.purchaseRow {
                Text("Each person’s share").font(.headline)
                if !textSize.isAccessibilitySize { Spacer() }
                Button("Edit", action: onEdit)
                    .font(.subheadline.weight(.medium)).accessibilityLabel("Edit amounts")
                    .frame(minHeight: 44)
            }
            ForEach(members) { person in
                let name = person.id == myID ? "You" : person.name
                let amount = ExpenseMoneyLogic.cents(amounts[person.id] ?? 0) ?? 0
                textSize.purchaseRow(spacing: textSize.isAccessibilitySize ? 3 : 10) {
                    if !textSize.isAccessibilitySize {
                        AvatarView(name: name, size: 36, colorHex: person.profileColorHex)
                            .accessibilityHidden(true)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(name).font(.body.weight(.medium))
                        if let base = subtotals?[person.id], base != amount {
                            let delta = amount - base
                            Text("\(PurchaseStyle.money(base)) \(delta < 0 ? "−" : "+") \(PurchaseStyle.money(abs(delta))) adjustments")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if !textSize.isAccessibilitySize { Spacer(minLength: 4) }
                    Text(PurchaseStyle.money(amount)).monospacedDigit().font(.headline).layoutPriority(1)
                }.accessibilityElement(children: .combine)
            }
            Divider()
            LabeledContent("Remaining", value: PurchaseStyle.money(remainder))
                .font(.subheadline.weight(.medium)).monospacedDigit()
        }.purchaseCard()
    }
}
