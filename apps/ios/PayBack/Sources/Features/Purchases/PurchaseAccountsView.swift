import SwiftUI

struct PurchaseAccountsView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var connectionToRemove: PurchaseConnection?
    @State private var bankLink: PurchaseBankLink?
    @State private var working = false
    @State private var message: String?
    @State private var operation: Task<Void, Never>?

    private var canConnect: Bool { store.purchaseInbox.canLinkBank }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 7) {
                        Label("Find purchases to split", systemImage: "building.columns.fill")
                            .font(.headline)
                        Text("PayBack uses Plaid to import transactions from US checking accounts and credit cards. Plaid may also share contact details, account information and balances.")
                            .font(.subheadline).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    PurchaseNotice(message: "Your inbox is private. Others see an expense only after you review and save it.", icon: "lock.fill")
                    if store.purchaseInbox.isBankSandbox {
                        PurchaseNotice(message: "Plaid Sandbox · Use test accounts only. Never enter real bank details.", icon: "testtube.2")
                    }
                    if let issue = message ?? store.purchaseInboxError {
                        PurchaseNotice(message: issue)
                    } else if let bankLink {
                        PurchaseNotice(message: bankLink.message, icon: noticeIcon(for: bankLink.state))
                    }
                    if canConnect {
                        Button(store.purchaseInbox.isBankSandbox ? "Connect a test bank" : "Connect bank or card",
                               systemImage: "plus.circle.fill") { connect() }
                            .accessibilityIdentifier("purchases.connectBank")
                        Button("Refresh purchases", systemImage: "arrow.clockwise") { refresh() }
                    } else if !store.isLoadingPurchases {
                        PurchaseNotice(message: "Bank linking is unavailable. You can still add a receipt or order from Purchases.", icon: "info.circle")
                    }
                    if working || store.isLoadingPurchases { ProgressView("Checking accounts…") }
                } footer: {
                    if canConnect {
                        Text("Return here after signing in. You can split posted purchases in US dollars and disconnect anytime to stop imports.")
                    }
                }

                ForEach(store.purchaseInbox.connections) { connection in
                    Section {
                        Text(connection.institution_name).font(.headline)
                        if connection.status == "reauth_required" {
                            if canConnect {
                                Button("Reconnect account", systemImage: "arrow.triangle.2.circlepath") {
                                    connect(reconnecting: connection.id)
                                }
                            } else { Text("Needs reconnection").foregroundStyle(.secondary) }
                        } else if connection.revocation_pending == true {
                            if connection.disconnect_reason != nil {
                                Text(connection.disconnectedTitle).foregroundStyle(.secondary)
                            }
                            Text("Imports stopped. PayBack will retry removing access until Plaid confirms.")
                                .font(.subheadline).foregroundStyle(.secondary)
                            Button("Retry removal", systemImage: "arrow.clockwise") {
                                perform { try await store.disconnectPurchaseConnection(connection.id) }
                            }
                        } else if connection.status == "disconnected" {
                            Text(connection.disconnectedTitle).foregroundStyle(.secondary)
                        } else if let last = connection.last_synced_at {
                            LabeledContent("Last checked") {
                                Text(Date(timeIntervalSince1970: last / 1000), style: .relative)
                            }
                        } else {
                            Text("Connected · Waiting for purchases").foregroundStyle(.secondary)
                        }
                        if connection.status != "disconnected" {
                            Button("Disconnect", role: .destructive) { connectionToRemove = connection }
                        }
                    }
                }
            }
            .disabled(working || store.isLoadingPurchases || store.isClearingAllData)
            .purchaseTitle("Bank accounts")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .confirmationDialog("Disconnect this account?", isPresented: Binding(
            get: { connectionToRemove != nil }, set: { if !$0 { connectionToRemove = nil } }
        ), titleVisibility: .visible) {
            if let connection = connectionToRemove {
                Button("Disconnect", role: .destructive) {
                    perform { try await store.disconnectPurchaseConnection(connection.id) }
                }
            }
        } message: {
            Text("Imports will stop. Previously imported purchases stay in your private inbox. Saved expenses stay unchanged.")
        }
        .onDisappear { operation?.cancel() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active && bankLink?.state == .waiting { refresh() }
        }
        .onChange(of: store.purchaseInbox.connections) { _, _ in
            bankLink?.update(from: store.purchaseInbox)
        }
        .onChange(of: store.session?.account.id) { _, _ in operation?.cancel(); dismiss() }
        .onChange(of: store.dataEpoch) { _, _ in operation?.cancel(); dismiss() }
    }

    private func noticeIcon(for state: PurchaseBankLink.State) -> String {
        switch state {
        case .connected: return "checkmark.circle.fill"
        case .waiting: return "safari"
        case .ended, .expired: return "exclamationmark.circle.fill"
        }
    }

    private func connect(reconnecting id: String? = nil) {
        let account = store.session?.account.id
        let epoch = store.dataEpoch
        perform {
            bankLink = nil
            var attempt = PurchaseBankLink(previous: store.purchaseInbox.connections, reconnecting: id)
            let url: URL
            do {
                url = try await store.createPurchaseConnection(reconnecting: id)
            } catch {
                // Plaid can report that access ended while creating a repair link.
                guard id != nil, !Task.isCancelled, !(error is CancellationError),
                      store.session?.account.id == account, store.dataEpoch == epoch else { throw error }
                await store.loadPurchaseInbox()
                guard !Task.isCancelled, store.session?.account.id == account, store.dataEpoch == epoch else { return }
                attempt.update(from: store.purchaseInbox)
                guard attempt.state == .ended || attempt.state == .connected else { throw error }
                bankLink = attempt
                return
            }
            guard !Task.isCancelled, store.session?.account.id == account, store.dataEpoch == epoch else { return }
            bankLink = attempt
            let attemptID = attempt.id
            openURL(url) { accepted in
                guard store.session?.account.id == account, store.dataEpoch == epoch,
                      bankLink?.id == attemptID, bankLink?.state == .waiting else { return }
                if !accepted {
                    bankLink = nil
                    message = "Couldn’t open the bank sign-in. Try again."
                }
            }
        }
    }

    private func refresh() {
        let account = store.session?.account.id
        let epoch = store.dataEpoch
        perform {
            let attemptID = bankLink?.id
            await store.loadPurchaseInbox(refresh: true)
            guard !Task.isCancelled, store.session?.account.id == account, store.dataEpoch == epoch,
                  bankLink?.id == attemptID else { return }
            bankLink?.update(from: store.purchaseInbox)
        }
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        guard !working else { return }
        let account = store.session?.account.id
        let epoch = store.dataEpoch
        working = true
        message = nil
        if bankLink?.state != .waiting { bankLink = nil }
        operation = Task { @MainActor in
            defer { working = false }
            do { try await action() }
            catch {
                guard store.session?.account.id == account, store.dataEpoch == epoch,
                      !Task.isCancelled, !(error is CancellationError) else { return }
                message = PurchaseFlowError.message(for: error)
            }
        }
    }
}
