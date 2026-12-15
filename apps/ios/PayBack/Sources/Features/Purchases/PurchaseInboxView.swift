import SwiftUI

struct PurchaseInboxView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State private var intake = false
    @State private var accounts = false
    @State private var imported: ImportedPurchase?
    @State private var bill: PurchaseBill?
    @State private var combining = false
    @State private var selected: Set<String> = []
    @State private var showingSaved = false
    @State private var message: String?
    @State private var hidingID: String?

    private var inbox: PurchaseInboxSnapshot { store.purchaseInbox }
    private var visible: [ImportedPurchase] {
        inbox.purchases.filter { !$0.removed && $0.review_status != "dismissed" }
    }
    private func active(_ purchase: ImportedPurchase) -> Bool {
        purchase.source_kind == "receipt" ||
            inbox.connections.contains { $0.id == purchase.connection_id && $0.status == "active" }
    }
    private var ready: [ImportedPurchase] { visible.filter { $0.canDraft && active($0) } }
    private var chosen: [ImportedPurchase] { ready.filter { selected.contains($0.id) } }
    private var saved: [ImportedPurchase] { visible.filter { $0.review_status == "converted" } }
    private var waiting: [ImportedPurchase] {
        visible.filter { $0.review_status == "new" && (!$0.canDraft || !active($0)) }
    }

    var body: some View {
        NavigationStack {
            List {
                if !combining { shortcuts }
                if let warning = message ?? store.purchaseInboxError {
                    Section {
                        PurchaseNotice(message: warning)
                        if message == nil && inbox.requiresBankSignIn {
                            Button("Open bank accounts", systemImage: "building.columns") { accounts = true }
                        } else {
                            Button("Try again", systemImage: "arrow.clockwise") {
                                message = nil
                                Task { await store.loadPurchaseInbox(refresh: true) }
                            }.disabled(store.isLoadingPurchases)
                        }
                    }
                }
                if store.isLoadingPurchases && visible.isEmpty {
                    ProgressView("Loading purchases…").frame(maxWidth: .infinity).listRowBackground(Color.clear)
                } else {
                    readySection
                    if !combining && !waiting.isEmpty {
                        Section("Unavailable") {
                            ForEach(waiting) { purchase in
                                purchaseRow(purchase, reason: purchase.unavailableReason ?? inbox.inactiveBankReason(for: purchase.connection_id))
                                    .swipeActions(allowsFullSwipe: false) { dismissButton(purchase) }
                            }
                        }
                    }
                }
                if inbox.has_more {
                    Button("Show older purchases", systemImage: "arrow.down.circle") {
                        Task { await store.loadMorePurchaseInbox() }
                    }.disabled(store.isLoadingPurchases)
                }
            }
            .listSectionSpacing(18)
            .purchaseTitle(combining ? "Combine purchases" : "Purchases")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(combining ? "Cancel" : "Done") {
                        if combining { endSelection() } else { dismiss() }
                    }
                }
                if !combining {
                    ToolbarItem(placement: .primaryAction) {
                        if store.isLoadingPurchases { ProgressView().accessibilityLabel("Refreshing purchases") }
                        else {
                            Button("Refresh purchases", systemImage: "arrow.clockwise") {
                                Task { await store.loadPurchaseInbox(refresh: true) }
                            }
                        }
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if combining {
                    let amount = chosen.reduce(0) { $0 + Int64($1.amount_minor) }
                    PurchaseAction(title: "Split \(chosen.count) • \(PurchaseStyle.money(amount))",
                                   icon: "arrow.right") { start(chosen) }
                        .disabled(chosen.count < 2 || selected.count != chosen.count)
                        .purchaseFooter()
                }
            }
            .navigationDestination(for: UUID.self) { id in
                if let expense = store.navigationExpense(id: id) {
                    ExpenseDetailView(expense: expense)
                } else {
                    ContentUnavailableView("Expense unavailable", systemImage: "doc",
                        description: Text("It may have been deleted or may still be syncing."))
                }
            }
            .refreshable { await store.loadPurchaseInbox(refresh: true) }
        }
        .disabled(store.isClearingAllData)
        .tint(PurchaseStyle.ink)
        .task(id: store.dataEpoch) { await store.loadPurchaseInbox() }
        .sheet(isPresented: $accounts) { PurchaseAccountsView() }
        .sheet(isPresented: $intake, onDismiss: {
            if let receipt = imported {
                imported = nil
                showingSaved = false
                start([receipt])
            }
        }) { ReceiptIntakeView { imported = $0 } }
        .sheet(item: $bill, onDismiss: {
            Task { await store.loadPurchaseInbox() }
        }) { selectedBill in
            PurchaseSplitComposer(bill: selectedBill)
        }
        .onChange(of: inbox.purchases) { _, _ in
            if combining {
                let current = selected.intersection(ready.map(\.id))
                if current != selected { message = "A purchase changed. Check your selection before continuing." }
                selected = current
                if ready.count < 2 { endSelection() }
            }
        }
        .onChange(of: store.purchaseDataGeneration) { _, _ in reset() }
        .onChange(of: store.dataEpoch) { _, _ in reset(); dismiss() }
        .onChange(of: store.session?.account.id) { _, _ in reset(); dismiss() }
    }

    private var shortcuts: some View {
        Section {
            Button { intake = true } label: {
                shortcut("Add receipt", detail: "Photo, text or manual entry", icon: "doc.text.viewfinder")
            }
            .accessibilityIdentifier("purchases.addReceipt")
            Button { accounts = true } label: {
                shortcut(inbox.connections.isEmpty && inbox.canLinkBank ? "Connect an account" : "Bank accounts",
                         detail: inbox.bankAccountsSubtitle, icon: "building.columns")
            }
            .accessibilityIdentifier("purchases.bankAccounts")
        } footer: {
            Label("Private until you save an expense", systemImage: "lock.fill").font(.footnote)
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets(top: 11, leading: 15, bottom: 11, trailing: 16))
    }

    private func shortcut(_ title: String, detail: String, icon: String) -> some View {
        HStack(spacing: 12) {
            PurchaseSymbol(name: icon)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                Text(detail).font(.footnote).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.tertiary)
        }.contentShape(Rectangle())
    }

    @ViewBuilder private var readySection: some View {
        if combining {
            Text("Pick 2–8 purchases for one expense. You can assign each charge to different people.")
                .font(.subheadline).foregroundStyle(.secondary).listRowBackground(Color.clear)
        }
        if ready.isEmpty && !waiting.isEmpty {
            if !inbox.requiresBankSignIn {
                empty("No purchases ready to split", "Check the unavailable purchases below or add a receipt.", "tray")
            }
        } else if ready.isEmpty {
            empty("Nothing to split yet", "Add a receipt above or refresh after a card charge posts.", "tray")
        } else {
            Section {
                ForEach(ready) { purchase in
                    Button {
                        if combining {
                            if !selected.insert(purchase.id).inserted { selected.remove(purchase.id) }
                        } else { start([purchase]) }
                    } label: {
                        purchaseRow(purchase)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected.contains(purchase.id) ? .isSelected : [])
                    .disabled(hidingID == purchase.id ||
                                (combining && selected.count >= PurchaseBill.limit && !selected.contains(purchase.id)))
                    .swipeActions(allowsFullSwipe: false) { if !combining { dismissButton(purchase) } }
                }
            } header: {
                HStack {
                    Text(combining ? "\(selected.count) selected" : "Ready to split").font(.headline).foregroundStyle(.primary)
                    Spacer()
                    if !combining && ready.count > 1 {
                        Button("Combine") { combining = true; message = nil }
                            .font(.subheadline.weight(.semibold)).frame(minHeight: 38)
                    }
                }.textCase(nil)
            }
        }
        if !combining && !saved.isEmpty {
            Section {
                Button {
                    withAnimation { showingSaved.toggle() }
                } label: {
                    HStack {
                        Text("Saved purchases (\(saved.count))")
                        Spacer()
                        Image(systemName: showingSaved ? "chevron.up" : "chevron.down")
                            .font(.subheadline.weight(.semibold)).accessibilityHidden(true)
                    }.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(showingSaved ? "Expanded" : "Collapsed")
                if showingSaved {
                    ForEach(saved) { savedRow($0) }
                }
            }
        }
    }

    private func purchaseRow(_ purchase: ImportedPurchase, reason: String? = nil) -> some View {
        let account = inbox.connections.first { $0.id == purchase.connection_id }?.institution_name
        let origin = purchase.source_kind == "receipt" ? "Receipt" : account ?? "Bank"
        return HStack(spacing: 12) {
            if combining {
                Image(systemName: selected.contains(purchase.id) ? "checkmark.circle.fill" : "circle")
                    .font(.title2).foregroundStyle(selected.contains(purchase.id) ? PurchaseStyle.ink : .secondary)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 5) {
                LabeledContent {
                    Group {
                        if let reported = purchase.unrounded_amount {
                            Text(verbatim: "\(purchase.currency_code) \(reported)")
                        } else {
                            Text(purchase.amount_minor / 100, format: .currency(code: purchase.currency_code))
                        }
                    }
                    .font(.body.weight(.semibold)).monospacedDigit().foregroundStyle(.primary)
                } label: {
                    Text(purchase.title).font(.body.weight(.medium))
                }
                HStack(spacing: 5) {
                    let date = purchase.purchaseDate
                    if Calendar.current.isDate(date, equalTo: Date(), toGranularity: .year) {
                        Text(date, format: .dateTime.month(.abbreviated).day())
                    } else {
                        Text(date, format: .dateTime.month(.abbreviated).day().year())
                    }
                    Text("·").accessibilityHidden(true)
                    Text(origin)
                }.font(.footnote).foregroundStyle(.secondary)
                if let reason {
                    Text(reason).font(.footnote).foregroundStyle(.secondary)
                }
            }
            if !combining && reason == nil && purchase.review_status == "new" {
                Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.tertiary)
            }
        }.padding(.vertical, 5).contentShape(Rectangle())
    }

    @ViewBuilder private func savedRow(_ purchase: ImportedPurchase) -> some View {
        if let value = purchase.expense_id, let id = UUID(uuidString: value) {
            NavigationLink(value: id) { purchaseRow(purchase) }
        } else {
            purchaseRow(purchase, reason: "Previously used • Expense unavailable")
        }
    }

    private func empty(_ title: String, _ subtitle: String, _ icon: String) -> some View {
        ContentUnavailableView(title, systemImage: icon, description: Text(subtitle))
            .listRowBackground(Color.clear)
    }

    private func dismissButton(_ purchase: ImportedPurchase) -> some View {
        Button("Dismiss", role: .destructive) {
            let account = store.session?.account.id
            let epoch = store.dataEpoch
            hidingID = purchase.id
            Task {
                do { try await store.dismissPurchase(purchase.id) }
                catch {
                    guard store.session?.account.id == account, store.dataEpoch == epoch,
                          !(error is CancellationError) else { return }
                    message = PurchaseFlowError.message(for: error)
                }
                if hidingID == purchase.id { hidingID = nil }
            }
        }
    }

    private func start(_ sources: [ImportedPurchase]) {
        do {
            bill = try PurchaseBill(sources)
            endSelection()
            message = nil
        } catch { message = PurchaseFlowError.message(for: error) }
    }

    private func endSelection() { combining = false; selected.removeAll() }
    private func reset() {
        endSelection()
        bill = nil
        intake = false
        imported = nil
        hidingID = nil
        message = nil
        showingSaved = false
    }
}
