import SwiftUI

enum PurchaseFocus: Hashable {
    case search, instruction, amount(UUID)
}

struct PurchaseSplitComposer: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var textSize
    let bill: PurchaseBill
    var onFinished: (() -> Void)? = nil
    @State private var selectedPayer: UUID?
    @State private var saveIdentity: ExpenseSaveIdentity?
    @State private var group: SpendingGroup?
    @State private var search = ""
    @State private var mode = PurchaseEntryMode.describe
    @State private var instruction = ""
    @FocusState private var focus: PurchaseFocus?
    @State private var message: String?
    @State private var assignments: [String: Set<UUID>] = [:]
    @State private var exact: [UUID: String] = [:]
    @State private var shareRemaining = false
    @State private var prior: PurchaseExpenseDraft?
    @State private var sharedTitle: String?
    @State private var review: PurchaseExpenseDraft?
    @State private var savedExpenseID: UUID?
    @State private var busy = false
    @State private var operation: Task<Void, Never>?
    @State private var generation = UUID()
    @State private var checking = true
    @State private var checkFailed = false
    @State private var duplicate: Match?
    @State private var confirmDismiss = false
    @State private var dismissOther = false

    private struct Match {
        let source: ImportedPurchase
        let candidate: PurchaseDuplicateCandidate
    }

    private var people: [PurchaseSplitRequest.Person] {
        group?.members.map { member in
            let me = store.isMe(member.id)
            return .init(id: member.id, name: me ? "You" : member.name, isMe: me)
        } ?? []
    }
    private var payerID: UUID? { selectedPayer ?? people.first(where: \.isMe)?.id }
    private var ready: Bool { !checking && !checkFailed && duplicate == nil && !store.isClearingAllData }
    private var hasInstruction: Bool { !instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var allAssigned: Bool { bill.items.allSatisfy { assignments[$0.id]?.isEmpty == false } }

    private func methodName(_ option: PurchaseEntryMode) -> String {
        option == .items && bill.isCombined ? "Charges" : option.rawValue
    }


    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                contents.keepSplitFieldVisible(focus, in: proxy)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if ready, group != nil, savedExpenseID == nil { footer }
            }
            .background(PurchaseStyle.background)
            .purchaseTitle(savedExpenseID == nil ? (bill.isImported ? "Split purchase" : "Split receipt") : "Expense saved")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(savedExpenseID == nil ? "Back" : "Done") {
                        if savedExpenseID != nil, let onFinished { onFinished() } else { close() }
                    }
                }
                if focus != nil {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Done") { focus = nil }.accessibilityLabel("Hide keyboard")
                    }
                }
            }
            .navigationDestination(for: UUID.self) { id in
                if let expense = store.navigationExpense(id: id) {
                    ExpenseDetailView(expense: expense)
                } else {
                    ContentUnavailableView("Expense unavailable", systemImage: "doc",
                        description: Text("Return to Activity to find your saved expense."))
                }
            }
        }
        .tint(PurchaseStyle.ink)
        .interactiveDismissDisabled(savedExpenseID != nil)
        .task { await check() }
        .fullScreenCover(item: $review) { draft in
            if let group {
                AddExpenseView(group: group, purchaseDraft: draft, saveIdentity: saveIdentity, onRefine: { destination, title in
                    if let destination { refine(draft, in: destination, title: title) }
                    else { sharedTitle = title }
                }, onClose: { review = nil }, onSaved: { id in
                    savedExpenseID = id
                    if bill.isImported { Task { await store.loadPurchaseInbox() } }
                })
            }
        }
        .confirmationDialog(dismissOther ? "Keep your selection?" : "Dismiss your selection?",
                            isPresented: $confirmDismiss, titleVisibility: .visible) {
            Button(dismissOther ? "Dismiss matching copy" : "Dismiss selected copy", role: .destructive) {
                resolve(dismissOther ? .keepSelected : .duplicate)
            }
        } message: {
            Text(dismissOther ? "Only the matching copy will leave your inbox." :
                "The matching purchase and any saved expense will stay unchanged.")
        }
        .onChange(of: mode) { _, _ in focus = nil; message = nil }
        .onChange(of: instruction) { _, _ in message = nil }
        .onChange(of: assignments) { _, _ in message = nil }
        .onChange(of: exact) { _, _ in message = nil }
        .onChange(of: shareRemaining) { _, _ in message = nil }
        .onChange(of: store.purchaseDataGeneration) { _, _ in if bill.isImported { close() } }
        .onChange(of: store.dataEpoch) { _, _ in close() }
        .onChange(of: store.session?.account.id) { _, _ in close() }
        .onDisappear { if review == nil { operation?.cancel() } }
    }

    private var contents: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if let id = savedExpenseID {
                    saved(id)
                } else {
                    PurchaseHero(bill: bill)
                    if checking {
                        ProgressView("Checking purchases…").frame(maxWidth: .infinity)
                    } else if let duplicate {
                        duplicateCard(duplicate)
                    } else if checkFailed {
                        PurchaseNotice(message: message ?? "Couldn’t check for matching purchases.")
                        Button("Check again") { operation = Task { await check() } }
                    } else if let group {
                        editor(group)
                    } else {
                        if !bill.items.isEmpty { lineDetails }
                        Text("Who’s splitting this?").font(.title2.bold())
                        if store.groups.count + store.confirmedFriends.count > 6 {
                            TextField("Find a group or friend", text: $search)
                                .textFieldStyle(.roundedBorder)
                                .focused($focus, equals: .search)
                                .id(PurchaseFocus.search)
                        }
                        PurchasePeople(filter: search, select: choose)
                    }
                }
            }
            .padding(18)
            .disabled(busy)
        }
    }

    private var lineDetails: some View {
        DisclosureGroup(bill.isCombined ? "Included purchases" : "Receipt • \(bill.items.count) items") {
            PurchaseLines(bill: bill).padding(.top, 12)
        }.font(.subheadline.weight(.medium)).purchaseCard()
    }

    @ViewBuilder private func editor(_ group: SpendingGroup) -> some View {
        let largeText = textSize.isAccessibilitySize
        if !bill.isImported, let payerID {
            SplitPayerMenu(people: people, payerID: payerID) { id in
                guard payerID != id else { return }
                selectedPayer = id
                message = nil
            }
            .frame(maxWidth: .infinity)
        }
        Button {
            focus = nil
            self.group = nil
            search = ""
        } label: {
            textSize.purchaseRow(spacing: 12) {
                if !largeText { PurchaseSymbol(name: group.isDirect == true ? "person.fill" : "person.3.fill") }
                VStack(alignment: .leading, spacing: 4) {
                    Text(group.name).font(.headline)
                    Text(people.map(\.name).joined(separator: ", ")).font(.footnote).foregroundStyle(.secondary)
                }
                if !largeText { Spacer() }
                Text(largeText ? "Change people" : "Change")
                    .font(.subheadline.weight(.medium)).foregroundStyle(PurchaseStyle.ink)
            }.multilineTextAlignment(.leading).purchaseCard()
        }.buttonStyle(.plain)
        if largeText {
            Menu {
                methodPicker
            } label: {
                HStack {
                    Text(methodName(mode)).font(.body.weight(.medium))
                    Spacer()
                    Image(systemName: "chevron.up.chevron.down")
                }.purchaseCard()
            }
            .accessibilityLabel("Split method")
            .accessibilityValue(methodName(mode))
        } else {
            methodPicker.pickerStyle(.segmented)
        }
        switch mode {
        case .describe:
            describe
        case .items:
            PurchaseLineEditor(bill: bill, people: people, choices: $assignments)
        case .amounts:
            PurchaseAmountEditor(people: people, values: $exact, shareRemaining: $shareRemaining, focus: $focus)
        }
    }

    private var methodPicker: some View {
        Picker("Split method", selection: $mode) {
            ForEach(PurchaseEntryMode.allCases.filter { $0 != .items || !bill.items.isEmpty }) { option in
                Text(methodName(option)).tag(option)
            }
        }
    }

    private var describe: some View {
        VStack(alignment: .leading, spacing: 13) {
            textSize.purchaseRow {
                Label(prior == nil ? "Who got what?" : "What changed?", systemImage: "sparkles")
                    .font(.headline).foregroundStyle(PurchaseStyle.ink)
                if !textSize.isAccessibilitySize { Spacer() }
                if prior != nil { Button("Start over") { resetDraft() }.font(.subheadline) }
            }
            if let prior {
                ForEach(people, id: \.id) { person in
                    if let amount = prior.amounts[person.id] {
                        PurchaseAmountRow(title: person.name, cents: ExpenseMoneyLogic.cents(amount) ?? 0)
                            .font(.subheadline)
                    }
                }
            }
            if !bill.items.isEmpty {
                DisclosureGroup {
                    PurchaseLines(bill: bill).padding(.top, 10)
                } label: {
                    Text(bill.items.map(\.name).joined(separator: " · "))
                        .font(.subheadline).foregroundStyle(Color(uiColor: .secondaryLabel))
                        .lineLimit(2).multilineTextAlignment(.leading)
                }
                Divider()
            }
            SplitInstructionField(placeholder: placeholder, isCorrection: prior != nil,
                                  instruction: $instruction, focus: $focus)
        }.purchaseCard()
    }

    private var placeholder: String {
        let name = people.first { !$0.isMe }?.name ?? "Alex"
        if prior != nil { return "Tell PayBack what to change" }
        if let first = bill.items.first, bill.items.count > 1 {
            return "\(name) had \(first.name), I had the rest"
        }
        let sample = min(1800, max(1, bill.totalMinor / 3))
        return "\(name) owes \(PurchaseStyle.money(sample)), I’ll cover the rest"
    }

    private var reviewTitle: String {
        if busy { return "Preparing split…" }
        if mode == .describe && !hasInstruction {
            return prior == nil ? "Review equal split" : "Review current split"
        }
        return "Review split"
    }

    private var footer: some View {
        VStack(spacing: 8) {
            if let guidance = message ?? guidance, focus == nil || !textSize.isAccessibilitySize {
                Text(guidance).font(.footnote).multilineTextAlignment(.center)
            }
            if mode == .describe && (busy || (message != nil && focus == nil)) {
                Button(bill.items.isEmpty ? "Enter amounts instead" :
                       bill.isCombined ? "Assign charges instead" : "Assign items instead") {
                    generation = UUID()
                    operation?.cancel()
                    busy = false
                    mode = bill.items.isEmpty ? .amounts : .items
                }
                .font(.subheadline.weight(.semibold)).frame(minHeight: 36)
            }
            PurchaseAction(title: reviewTitle, icon: "arrow.right", busy: busy) {
                focus = nil
                switch mode {
                case .describe:
                    if hasInstruction { interpret() }
                    else if let prior { propose(prior.interpretation, method: prior.method) }
                    else { propose(.amounts(fixed: [:], remainder: Set(people.map(\.id))), method: .equal) }
                case .items: propose(.items(assignments), method: .items)
                case .amounts: do { propose(try manualPlan(), method: .manual) }
                    catch { message = PurchaseFlowError.message(for: error) }
                }
            }
            .disabled(busy || guidance != nil)
            .accessibilityIdentifier("purchase.review")
        }.purchaseFooter()
    }

    private var guidance: String? {
        switch mode {
        case .describe:
            if instruction.utf16.count > 1_000 { return "Use up to 1,000 characters." }
        case .items:
            if !allAssigned { return "Choose at least one person for each line." }
        case .amounts:
            do {
                guard let group, let payerID else { return "Choose people." }
                _ = try bill.draft(manualPlan(), group: group, payerID: payerID)
            } catch { return PurchaseFlowError.message(for: error) }
        }
        return nil
    }

    private func manualPlan() throws -> PurchaseInterpretation {
        try .manual(people: people, values: exact, shareRemaining: shareRemaining)
    }

    private func choose(_ selection: SpendingGroup) {
        focus = nil
        let projected = ExpenseAuthoringGroupProjection.draft(from: selection)
        saveIdentity = ExpenseSaveIdentity(members: projected.members)
        group = projected
        selectedPayer = nil
        resetDraft()
    }

    private func resetDraft() {
        mode = .describe
        sharedTitle = nil
        prior = nil
        instruction = ""
        message = nil
        assignments = [:]
        exact = [:]
        shareRemaining = false
        generation = UUID()
    }

    private func refine(_ draft: PurchaseExpenseDraft, in destination: PurchaseEntryMode, title: String) {
        resetDraft()
        mode = destination
        sharedTitle = title
        prior = draft
        if case .items(let choices) = draft.interpretation { assignments = choices }
        exact = draft.amounts.mapValues { ReceiptMoney.formatMinor(ExpenseMoneyLogic.cents($0) ?? 0) }
    }

    private func propose(_ plan: PurchaseInterpretation, method: PurchaseDraftMethod) {
        guard ready, let group, let payerID, store.purchaseAudienceIsCurrent(group) else {
            message = "The people changed. Choose the group or friend again."
            return
        }
        do {
            let draft = try bill.draft(plan, group: group, payerID: payerID, roundingIDs: prior?.roundingIDs ?? store.purchaseRoundingIDs(for: group))
            present(draft, method: method)
        }
        catch { message = PurchaseFlowError.message(for: error) }
    }

    private func present(_ value: PurchaseExpenseDraft, method: PurchaseDraftMethod) {
        var draft = value
        draft.method = method
        if let sharedTitle { draft.description = sharedTitle }
        message = nil
        review = draft
    }

    private func interpret() {
        guard ready, !busy, let group, let payerID, store.purchaseAudienceIsCurrent(group) else {
            message = "Check your group or friend and try again."
            return
        }
        let request = PurchaseSplitRequest(instruction: instruction, totalMinor: bill.totalMinor, people: people,
                                           items: bill.items, previous: prior?.interpretation, expensePayerID: bill.isImported ? nil : payerID)
        let token = generation
        let epoch = store.dataEpoch
        let account = store.session?.account.id
        busy = true
        message = nil
        operation = Task { @MainActor in
            defer { if token == generation { busy = false } }
            @MainActor func current() -> Bool {
                !Task.isCancelled && token == generation && epoch == store.dataEpoch && account == store.session?.account.id
                    && !store.isClearingAllData
            }
            do {
                let (plan, method) = try await PurchaseAssistant.interpret(request)
                guard current() else { return }
                propose(plan, method: method)
            } catch {
                guard current(), !(error is CancellationError) else { return }
                message = PurchaseFlowError.message(for: error)
            }
        }
    }

    private func close() {
        generation = UUID()
        operation?.cancel()
        review = nil
        dismiss()
    }

    private func saved(_ id: UUID) -> some View {
        VStack(spacing: 18) {
            Image(systemName: "checkmark.circle.fill").font(.system(size: 58))
                .foregroundStyle(PurchaseStyle.ink).accessibilityHidden(true)
            Text(store.navigationExpense(id: id)?.description ?? bill.title)
                .font(.title2.bold()).multilineTextAlignment(.center)
            Text(PurchaseStyle.money(bill.totalMinor)).font(.title.bold()).monospacedDigit()
            Text(bill.isImported ? "Saved to Activity. You can find the original in Saved purchases."
                                 : "Activity shows the shares you saved. The receipt and item breakdown weren’t saved.")
                .font(.subheadline).multilineTextAlignment(.center).foregroundStyle(.secondary)
            NavigationLink(value: id) { Label("View expense", systemImage: "arrow.right.circle.fill").font(.headline) }
                .frame(minHeight: 44)
        }.padding(.vertical, 44).purchaseCard()
    }

    private func duplicateCard(_ match: Match) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Possible duplicate", systemImage: "doc.on.doc").font(.headline)
            PurchaseAmountRow(title: match.source.title, cents: Int64(match.source.amount_minor))
                .font(.headline)
            Text(match.source.purchaseDate, format: .dateTime.month(.abbreviated).day().year())
                .font(.subheadline).foregroundStyle(.secondary)
            let other = match.candidate
            let converted = other.review_status == "converted"
            let inactive = other.source == "inactive_bank"
            Divider()
            Text("\(other.sourceName) • \(other.merchant)")
                .font(.subheadline.weight(.medium))
            Text(converted ? "This matching purchase was already used in an expense." :
                other.same_transaction == true ? "The bank identifies these as the same transaction." :
                "The date, merchant and total match. Are these two separate purchases?")
                .font(.subheadline).foregroundStyle(.secondary)
            if !converted, other.source != nil {
                Button("Keep my selection, dismiss the match") {
                    dismissOther = true
                    confirmDismiss = true
                }
            }
            if other.same_transaction != true {
                Button("These are separate purchases") { resolve(.distinct) }
            }
            if !inactive || converted {
                Button("Dismiss my selection", role: .destructive) {
                    dismissOther = false
                    confirmDismiss = true
                }
            }
            if let message { PurchaseNotice(message: message) }
        }.purchaseCard()
    }

    private func check() async {
        let token = generation
        checking = true
        checkFailed = false
        message = nil
        duplicate = nil
        defer { if token == generation { checking = false } }
        do {
            for source in bill.sources {
                let matches = try await store.purchaseDuplicateCandidates(for: source)
                guard token == generation, !Task.isCancelled else { return }
                if let match = matches.candidates.first {
                    duplicate = Match(source: source, candidate: match)
                    return
                }
                if matches.has_more { throw PurchaseFlowError.actionable("There are too many possible duplicates. Check your purchases before splitting.") }
            }
        } catch {
            guard token == generation, !(error is CancellationError), !Task.isCancelled else { return }
            checkFailed = true
            message = PurchaseFlowError.message(for: error)
        }
    }

    private func resolve(_ decision: PurchaseDuplicateResolution) {
        guard !busy, let duplicate else { return }
        let token = generation
        busy = true
        operation = Task { @MainActor in
            defer { if generation == token { busy = false } }
            do {
                _ = try await store.resolvePurchaseDuplicate(duplicate.source, candidate: duplicate.candidate, resolution: decision)
                guard token == generation, !Task.isCancelled else { return }
                if decision == .duplicate ||
                    (decision == .keepSelected && bill.sources.contains(where: { $0.id == duplicate.candidate.id })) {
                    dismiss()
                } else {
                    await check()
                }
            } catch {
                guard token == generation, !Task.isCancelled, !(error is CancellationError) else { return }
                message = PurchaseFlowError.message(for: error)
            }
        }
    }
}
