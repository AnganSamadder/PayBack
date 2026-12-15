import SwiftUI

extension ExpenseSplitReview {
    var balanceDescription: String? {
        guard let me = context.people.first(where: \.isMe),
              let share = amounts[me.id].flatMap(ExpenseMoneyLogic.cents) else { return nil }
        if me.id == context.payerID {
            guard context.totalMinor > share else { return nil }
            return "You get back \(PurchaseStyle.money(context.totalMinor - share))"
        }
        guard share > 0, let payer = context.people.first(where: { $0.id == context.payerID }) else { return nil }
        return "You owe \(payer.name) \(PurchaseStyle.money(share))"
    }
}

/// Edits a private proposal. Only "Use split" changes the expense underneath.
struct ExpenseSplitSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var context: ExpenseSplitContext
    let members: [GroupMember]
    let title: String
    let apply: (ExpenseSplitReview) -> Void

    @State private var review: ExpenseSplitReview?
    @State private var previous: ExpenseSplitReview?
    @State private var instruction = ""
    @State private var enteringAmounts = false
    @State private var exact: [UUID: String] = [:]
    @State private var shareRemaining = false
    @State private var message: String?
    @State private var requestID: UUID?
    @State private var needsCorrection = false
    @FocusState private var focus: PurchaseFocus?

    init(context: ExpenseSplitContext, members: [GroupMember], title: String,
         review: ExpenseSplitReview?, apply: @escaping (ExpenseSplitReview) -> Void) {
        _context = State(initialValue: context)
        self.members = members
        self.title = title
        self.apply = apply
        // Recalculate only the explicitly assigned remainder. If old exact amounts
        // no longer balance, leave them editable and require another review.
        if let review {
            do {
                _review = State(initialValue: try context.review(review.interpretation, method: review.method))
            } catch {
                _enteringAmounts = State(initialValue: true)
                _exact = State(initialValue: Self.editableAmounts(review))
                _message = State(initialValue: PurchaseFlowError.message(for: error))
            }
        }
    }

    private var busy: Bool { requestID != nil }
    private var myID: UUID? { context.people.first(where: \.isMe)?.id }
    private var trimmed: String { instruction.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var placeholder: String {
        if previous != nil { return "Tell PayBack what to change" }
        guard let other = context.people.first(where: { $0.id != context.payerID }) else { return "Example: Split equally" }
        let amount = PurchaseStyle.money(min(1800, max(1, context.totalMinor / 3)))
        let share = other.isMe ? "My share is \(amount)" : "\(other.name) owes \(amount)"
        return context.people.count == 2 ? "Example: \(share)" : "Example: \(share), split the rest equally"
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 16) {
                        header
                        if let review { shares(review) }
                        else { editor.disabled(busy) }
                    }.padding(18)
                }
                .keepSplitFieldVisible(focus, in: proxy)
                // A clarification can ask the user to check the payer or total.
                // Bring those controls back into view once the keyboard closes.
                .onChange(of: review != nil || message != nil) { _, _ in
                    if focus == nil { proxy.scrollTo("total", anchor: .top) }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { footer }
            .background(PurchaseStyle.background)
            .purchaseTitle(review == nil ? "Split expense" : "Review split")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { requestID = nil; dismiss() }
                }
                if focus != nil {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { focus = nil }.accessibilityLabel("Hide keyboard")
                    }
                }
            }
        }
        .tint(PurchaseStyle.ink)
        .onChange(of: message) { _, value in if value == nil { needsCorrection = false } }
        .onChange(of: instruction) { _, _ in message = nil }
        .onChange(of: exact) { _, _ in message = nil }
        .onChange(of: shareRemaining) { _, _ in message = nil }
        .onChange(of: enteringAmounts) { _, _ in focus = nil; message = nil }
        .task(id: requestID) {
            guard let token = requestID else { return }
            let request = context.request(instruction, previous: previous?.interpretation)
            defer { if requestID == token { requestID = nil } }
            do {
                let (plan, method) = try await PurchaseAssistant.interpret(request)
                guard !Task.isCancelled, requestID == token else { return }
                if case .clarification(let reason) = plan {
                    needsCorrection = true
                    message = reason
                    return
                }
                review = try context.review(plan, method: method)
            } catch {
                guard !Task.isCancelled, requestID == token, !(error is CancellationError) else { return }
                message = PurchaseFlowError.message(for: error)
            }
        }
    }

    private var header: some View {
        VStack(spacing: 6) {
            if !title.isEmpty { Text(title).font(.headline).lineLimit(2) }
            Text(PurchaseStyle.money(context.totalMinor))
                .font(.system(.largeTitle, design: .rounded, weight: .bold))
                .monospacedDigit().lineLimit(1).minimumScaleFactor(0.6)
            SplitPayerMenu(people: context.people, payerID: context.payerID, choosePayer: choosePayer)
                .disabled(busy)
            if let review {
                Label(review.method.rawValue, systemImage: review.method.symbol)
                    .font(.footnote.weight(.medium)).foregroundStyle(PurchaseStyle.ink)
            }
        }
        .multilineTextAlignment(.center)
        .id("total")
    }

    private func choosePayer(_ id: UUID) {
        guard !busy, id != context.payerID else { return }
        do {
            let updated = try context.changingPayer(to: id)
            context = updated
            message = nil
            if let review {
                self.review = try updated.review(review.interpretation, method: review.method)
            }
        } catch {
            if let review { refine(review, amounts: true) }
            message = PurchaseFlowError.message(for: error)
        }
    }

    @ViewBuilder private var editor: some View {
        if textSize.isAccessibilitySize {
            methodPicker.pickerStyle(.menu)
        } else {
            methodPicker.pickerStyle(.segmented)
        }
        if enteringAmounts {
            PurchaseAmountEditor(people: context.people, values: $exact, shareRemaining: $shareRemaining, focus: $focus)
        } else {
            VStack(alignment: .leading, spacing: 12) {
                textSize.purchaseRow {
                    Label(previous == nil ? "Who owes what?" : "What changed?", systemImage: "sparkles")
                        .font(.headline).foregroundStyle(PurchaseStyle.ink)
                    if let _ = previous {
                        if !textSize.isAccessibilitySize { Spacer() }
                        Button("Start over") {
                            previous = nil
                            instruction = ""
                            exact = [:]
                            shareRemaining = false
                        }.font(.subheadline)
                    }
                }
                if let previous {
                    ForEach(context.people, id: \.id) { person in
                        if let amount = previous.amounts[person.id], let cents = ExpenseMoneyLogic.cents(amount) {
                            PurchaseAmountRow(title: person.name, cents: cents).font(.subheadline)
                        }
                    }
                } else {
                    Text(context.people.map(\.name).joined(separator: ", "))
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                Divider()
                SplitInstructionField(placeholder: placeholder, isCorrection: previous != nil,
                                      instruction: $instruction, focus: $focus)
            }.purchaseCard()
        }
    }

    private var methodPicker: some View {
        Picker("Split method", selection: $enteringAmounts) {
            Text("Describe").tag(false)
            Text("Amounts").tag(true)
        }
    }

    @ViewBuilder private func shares(_ split: ExpenseSplitReview) -> some View {
        let remaining = context.totalMinor - split.amounts.values.compactMap(ExpenseMoneyLogic.cents).reduce(0, +)
        if let balance = split.balanceDescription {
            Text(balance).font(.headline).foregroundStyle(PurchaseStyle.ink)
        }
        SplitReviewCard(members: members.filter { split.amounts[$0.id] != nil }, myID: myID,
                        amounts: split.amounts, remainder: remaining) { refine(split, amounts: true) }
        let excluded = context.people.filter { split.amounts[$0.id] == nil }.map(\.name)
        if !excluded.isEmpty {
            Text("Left out of this split: \(excluded.joined(separator: ", "))")
                .font(.subheadline).foregroundStyle(.secondary)
        }
    }

    private var footer: some View {
        VStack(spacing: 6) {
            if let review {
                Button("Change with words", systemImage: "text.bubble") { refine(review, amounts: false) }
                    .font(.subheadline.weight(.semibold)).frame(minHeight: 44)
                PurchaseAction(title: "Use split", icon: "checkmark") {
                    apply(review)
                    dismiss()
                }.accessibilityIdentifier("expense.useSplit")
            } else {
                if let issue = message ?? amountIssue, focus == nil || !textSize.isAccessibilitySize {
                    PurchaseNotice(message: issue)
                }
                if busy {
                    Button("Enter amounts instead") {
                        requestID = nil
                        enteringAmounts = true
                    }.font(.subheadline.weight(.semibold)).frame(minHeight: 44)
                } else if message != nil && !enteringAmounts && focus == nil {
                    textSize.purchaseRow(spacing: 12, alignment: .center) {
                        Button("Edit description") { focus = .instruction }
                        Button("Enter amounts") { enteringAmounts = true }
                    }
                    .font(.subheadline.weight(.semibold))
                    .frame(minHeight: 44)
                }
                PurchaseAction(title: busy ? "Preparing split…" : "Review split", icon: "arrow.right",
                               busy: busy, action: propose)
                    .disabled(busy || (enteringAmounts ? amountIssue != nil : trimmed.isEmpty || needsCorrection))
                    .accessibilityIdentifier("expense.reviewSplit")
            }
        }.purchaseFooter()
    }

    private var amountIssue: String? {
        guard enteringAmounts else { return nil }
        do { _ = try manualReview(); return nil }
        catch { return PurchaseFlowError.message(for: error) }
    }

    private func manualReview() throws -> ExpenseSplitReview {
        let plan = try PurchaseInterpretation.manual(people: context.people, values: exact,
                                                     shareRemaining: shareRemaining)
        return try context.review(plan, method: .manual)
    }

    private func propose() {
        focus = nil
        message = nil
        if enteringAmounts {
            do { review = try manualReview() }
            catch { message = PurchaseFlowError.message(for: error) }
        } else {
            requestID = UUID()
        }
    }

    private func refine(_ split: ExpenseSplitReview, amounts: Bool) {
        previous = split
        exact = Self.editableAmounts(split)
        shareRemaining = false
        instruction = ""
        enteringAmounts = amounts
        review = nil
        if !amounts { focus = .instruction }
    }

    private static func editableAmounts(_ split: ExpenseSplitReview) -> [UUID: String] {
        split.amounts.mapValues { ReceiptMoney.formatMinor(ExpenseMoneyLogic.cents($0) ?? 0) }
    }
}

struct SplitPayerMenu: View {
    let people: [PurchaseSplitRequest.Person]
    let payerID: UUID
    let choosePayer: (UUID) -> Void

    var body: some View {
        let payer = people.first { $0.id == payerID }?.name ?? "Choose payer"
        Menu {
            ForEach(people, id: \.id) { person in
                Button { choosePayer(person.id) } label: {
                    if payerID == person.id {
                        Label(person.name, systemImage: "checkmark")
                    } else { Text(person.name) }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Text("\(payer) paid")
                Image(systemName: "chevron.up.chevron.down").font(.caption.weight(.bold))
            }
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 14).padding(.vertical, 7)
            .background(PurchaseStyle.ink.opacity(0.09), in: Capsule())
            .frame(minHeight: 44)
            .accessibilityElement(children: .combine)
        }
        .accessibilityLabel("Paid by")
        .accessibilityValue(payer)
        .accessibilityHint("Change who paid")
    }
}
