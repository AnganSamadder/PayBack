import SwiftUI

extension View {
    /// Focus may arrive before the keyboard and the review bar finish resizing the scroll view.
    func keepSplitFieldVisible(_ focus: PurchaseFocus?, in proxy: ScrollViewProxy) -> some View {
        scrollDismissesKeyboard(.interactively)
            .onChange(of: focus) { _, field in
                if let field { proxy.scrollTo(field, anchor: .center) }
            }
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                geometry.containerSize.height - geometry.contentInsets.top - geometry.contentInsets.bottom
            } action: { oldHeight, newHeight in
                if let focus, newHeight < oldHeight { proxy.scrollTo(focus, anchor: .center) }
            }
    }
}

struct PurchasePeople: View {
    @EnvironmentObject private var store: AppStore
    var filter = ""
    let select: (SpendingGroup) -> Void

    private func matches(_ name: String) -> Bool {
        filter.isEmpty || name.localizedCaseInsensitiveContains(filter)
    }

    var body: some View {
        let groups = store.groups.filter {
            $0.isDirect != true && $0.members.contains(where: { store.isMe($0.id) }) && matches($0.name)
        }
        let friends = store.confirmedFriends.filter { matches($0.name) }
        LazyVStack(alignment: .leading, spacing: 12) {
            if groups.isEmpty && friends.isEmpty {
                if filter.isEmpty {
                    ContentUnavailableView("No one to split with yet", systemImage: "person.2",
                        description: Text("Add a friend or create a group before starting a receipt."))
                } else {
                    Text("No matching friends or groups.").foregroundStyle(.secondary)
                }
            }
            if !groups.isEmpty {
                Text("Groups").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                ForEach(groups) { group in
                    let people = ExpenseAuthoringGroupProjection.draft(from: group).members
                    Button { select(group) } label: {
                        HStack(spacing: 12) {
                            PurchaseSymbol(name: "person.3.fill")
                            VStack(alignment: .leading, spacing: 4) {
                                Text(group.name).font(.headline)
                                Text(people.map { store.isMe($0.id) ? "You" : $0.name }.joined(separator: ", "))
                                    .font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.secondary)
                        }.purchaseCard()
                    }
                }
            }
            if !friends.isEmpty {
                Text("Friends").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                ForEach(friends) { person in
                    Button { select(store.directExpenseTarget(for: person)) } label: {
                        HStack(spacing: 12) {
                            AvatarView(name: person.name, size: 36, colorHex: person.profileColorHex)
                            Text(person.name).font(.headline)
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.secondary)
                        }.purchaseCard()
                    }
                }
            }
        }.buttonStyle(.plain)
    }
}

struct PurchaseLineEditor: View {
    let bill: PurchaseBill
    let people: [PurchaseSplitRequest.Person]
    @Binding var choices: [String: Set<UUID>]
    @Environment(\.dynamicTypeSize) private var size

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 14) {
            Text(bill.isCombined ? "Who shares each purchase?" : "Who had each item?").font(.headline)
            ForEach(bill.items) { item in
                VStack(alignment: .leading, spacing: 12) {
                    PurchaseAmountRow(title: item.name, cents: item.amountMinor).font(.headline)
                    let selection = choices[item.id, default: []]
                    if size.isAccessibilitySize || people.count > 4 {
                        Menu {
                            Button("Everyone") { choices[item.id] = Set(people.map(\.id)) }
                            ForEach(people, id: \.id) { person in
                                Toggle(person.name, isOn: binding(item, person))
                            }
                        } label: {
                            let names = people.filter { selection.contains($0.id) }.map(\.name)
                            Label(names.isEmpty ? "Choose people" : names.joined(separator: ", "), systemImage: "person.2")
                                .multilineTextAlignment(.leading).frame(minHeight: 44)
                        }.menuActionDismissBehavior(.disabled)
                    } else {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 8) { chips(item) }.fixedSize(horizontal: true, vertical: false)
                            VStack(alignment: .leading, spacing: 6) { chips(item) }
                        }
                    }
                }.purchaseCard()
            }
            if bill.tax + bill.tip + bill.discount > 0 {
                Text("Tax, tip and discounts follow each person’s item subtotal. Shared items split evenly.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func binding(_ item: ReceiptPurchaseItem, _ person: PurchaseSplitRequest.Person) -> Binding<Bool> {
        Binding(get: { choices[item.id, default: []].contains(person.id) }, set: { included in
            if included { choices[item.id, default: []].insert(person.id) }
            else { choices[item.id, default: []].remove(person.id) }
        })
    }

    private func chips(_ item: ReceiptPurchaseItem) -> some View {
        ForEach(people, id: \.id) { person in
            let included = binding(item, person)
            Button { included.wrappedValue.toggle() } label: {
                HStack(spacing: 5) {
                    Image(systemName: included.wrappedValue ? "checkmark.circle.fill" : "plus.circle")
                    Text(person.name).fontWeight(.medium)
                }
                .font(.subheadline)
                .padding(.horizontal, 11)
                .frame(minHeight: 44)
                .foregroundStyle(included.wrappedValue ? PurchaseStyle.ink : .primary)
                .background(included.wrappedValue ? AppTheme.brand.opacity(0.18) : PurchaseStyle.background, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(item.name), \(person.name)")
            .accessibilityAddTraits(included.wrappedValue ? .isSelected : [])
        }
    }
}

struct SplitInstructionField: View {
    @Environment(\.dynamicTypeSize) private var textSize
    let placeholder: String
    let isCorrection: Bool
    @Binding var instruction: String
    var focus: FocusState<PurchaseFocus?>.Binding

    var body: some View {
        HStack(alignment: .top, spacing: 4) {
            TextField(placeholder, text: $instruction,
                      prompt: Text(placeholder).foregroundStyle(Color.primary.opacity(0.65)), axis: .vertical)
                .lineLimit(3...(textSize.isAccessibilitySize ? 4 : 8))
                .focused(focus, equals: .instruction)
                .accessibilityIdentifier("purchase.instruction")
                .accessibilityLabel(!isCorrection ? "Describe the split" : "Describe a correction")
                .accessibilityHint(placeholder)
            if !instruction.isEmpty {
                Button {
                    instruction = ""
                    focus.wrappedValue = .instruction
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear instructions")
            }
        }
        .id(PurchaseFocus.instruction)
        Divider()
        Label(DeviceSplitAssistant.isAvailable ? "On-device AI helps with complex splits" : "Simple instructions work offline", systemImage: "lock")
            .font(.footnote).foregroundStyle(.secondary)
    }
}

struct PurchaseAmountEditor: View {
    @Environment(\.dynamicTypeSize) private var textSize
    let people: [PurchaseSplitRequest.Person]
    @Binding var values: [UUID: String]
    @Binding var shareRemaining: Bool
    var focus: FocusState<PurchaseFocus?>.Binding
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Exact amounts").font(.headline)
            ForEach(people, id: \.id) { person in
                textSize.purchaseRow {
                    Text(person.name)
                    if !textSize.isAccessibilitySize { Spacer() }
                    HStack {
                        if !values[person.id, default: ""].isEmpty || focus.wrappedValue == .amount(person.id) {
                            Text("$").foregroundStyle(.secondary).accessibilityHidden(true)
                        }
                        let prompt = shareRemaining ? "Split rest" : "Excluded"
                        TextField(prompt, text: Binding(get: { values[person.id] ?? "" }, set: { values[person.id] = $0 }),
                                  prompt: Text(prompt).foregroundStyle(Color.primary.opacity(0.65)))
                            .frame(maxWidth: textSize.isAccessibilitySize ? .infinity : 126).textFieldStyle(.roundedBorder)
                            .monospacedDigit().keyboardType(.decimalPad)
                            .focused(focus, equals: .amount(person.id))
                            .multilineTextAlignment(.trailing)
                            .accessibilityLabel("\(person.name)’s share in dollars")
                            .accessibilityHint(shareRemaining ? "Leave blank to share the rest, or enter zero to exclude." :
                                "Leave blank to exclude.")
                    }
                }
                .id(PurchaseFocus.amount(person.id))
            }
            Divider()
            Toggle(isOn: $shareRemaining) {
                Text("Split the rest evenly")
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture { shareRemaining.toggle() }
            }
            .accessibilityLabel("Split the rest evenly")
            Text(shareRemaining ? "Blank shares split the rest. Enter 0 to leave someone out." :
                "Leave a share blank to exclude that person.")
            .font(.footnote).foregroundStyle(.secondary)
        }.purchaseCard()
    }
}

struct PurchaseLines: View {
    let bill: PurchaseBill
    var body: some View {
        VStack(spacing: 12) {
            ForEach(bill.items) { item in
                PurchaseAmountRow(title: item.name, cents: item.amountMinor)
            }
            if bill.tax > 0 { PurchaseAmountRow(title: "Tax", cents: bill.tax) }
            if bill.tip > 0 { PurchaseAmountRow(title: "Tip", cents: bill.tip) }
            if bill.discount > 0 { PurchaseAmountRow(title: "Discount", cents: -bill.discount) }
            if let text = bill.sources.first?.receipt_text, !bill.isCombined, !text.isEmpty {
                DisclosureGroup("Original receipt text") { Text(text).font(.caption).textSelection(.enabled) }
            }
        }.font(.subheadline)
    }
}
