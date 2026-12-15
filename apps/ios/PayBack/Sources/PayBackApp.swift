import SwiftUI
import UIKit
import Foundation
import Network
import ClerkKit

#if !PAYBACK_CI_NO_CONVEX
import ConvexMobile
#endif

class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey : Any]? = nil) -> Bool {
        AppConfig.markTiming("AppDelegate.didFinishLaunching")
        return true
    }
}

struct RootViewWithStore: View {
    @StateObject private var store = AppStore()
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var networkMonitor = NetworkMonitor()
    @State private var pendingInviteToken: UUID?
    @State private var accountDeletionRecoveryError: String?

    var body: some View {
        Group {
            // Use store's state instead of local state to avoid view lifecycle delays
            if store.isAccountDeletionBlocking {
                accountDeletionRecoveryView
            } else if store.isCheckingAuth {
                // Show loading state while checking for existing session
                ZStack {
                    LinearGradient(
                        colors: [
                            Color(red: 0.18, green: 0.22, blue: 0.56),
                            Color(red: 0.41, green: 0.13, blue: 0.6),
                            Color(red: 0.06, green: 0.55, blue: 0.7)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    .ignoresSafeArea()

                    VStack(spacing: 16) {
                        ProgressView()
                            .progressViewStyle(.circular)
                            .tint(.white)
                            .scaleEffect(1.2)
                        Text("PayBack")
                            .font(.system(size: 32, weight: .bold, design: .rounded))
                            .foregroundStyle(.white)
                    }
                    .onAppear {
                         AppConfig.markTiming("Loading Screen appeared")
                    }
                }
            } else if store.isGroupHistoryRecoveryBlocking {
                groupHistoryRecoveryView
            } else if store.isAuthenticationSessionRecoveryBlocking {
                authenticationSessionRecoveryView
            } else if store.session != nil {
                RootView(pendingInviteToken: $pendingInviteToken)
                    .safeAreaInset(edge: .top) {
                        if store.hasGroupHistoryRecovery { groupHistoryRecoveryContent.padding().background(.regularMaterial) }
                    }
                    .onAppear {
                         AppConfig.markTiming("RootView appeared")
                    }
            } else {
                // Show AuthFlowView directly when not authenticated (matching original UX)
                // Show AuthFlowView directly when not authenticated (matching original UX)
                AuthFlowView(store: store) { session in
                    // Session setup is handled internally by AppStore.login/signup
                    #if DEBUG
                    print("Auth flow completed for: \(session.account.email)")
                    #endif
                }
                .onAppear {
                     AppConfig.markTiming("AuthFlowView appeared")
                }
            }
        }
        .environmentObject(store)
        .animation(.easeInOut(duration: 0.25), value: store.session != nil)
        .task {
            AppConfig.markTiming("RootViewWithStore.task triggered (Auth check already running in AppStore)")
        }
        .onChange(of: scenePhase) { oldPhase, newPhase in
            handleScenePhaseChange(oldPhase: oldPhase, newPhase: newPhase)
        }
        .onChange(of: networkMonitor.isConnected) { wasConnected, isConnected in
            handleNetworkChange(wasConnected: wasConnected, isConnected: isConnected)
        }
        .onOpenURL { url in
            handleDeepLink(url)
        }
        .alert(item: $store.logoutAlert) { alert in
            switch alert {
            case .accountDeleted:
                return Alert(
                    title: Text("Account Deleted"),
                    message: Text("Your account has been deleted. If this was a mistake, please contact support."),
                    dismissButton: .default(Text("OK"))
                )
            }
        }
    }

    private var groupHistoryRecoveryView: some View {
        ZStack {
            Color(.systemGroupedBackground).ignoresSafeArea()
            groupHistoryRecoveryContent
                .padding(28)
                .frame(maxWidth: 520)
        }
    }

    private var groupHistoryRecoveryContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(store.groupHistoryRecovery?.maintenanceRequired == true
                ? "Shared history needs attention" : "Shared history is updating",
                systemImage: "clock.arrow.circlepath")
                .font(.headline)
            Text(store.groupHistoryRecovery?.message ?? "Your account is still signed in. Check again to finish loading shared history.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if let recovery = store.groupHistoryRecovery {
                ForEach(recovery.jobs.filter(\.maintenanceRequired)) { job in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(historyGroupName(job.groupId)).font(.subheadline.weight(.semibold))
                        Text("Contact support with code: \(job.errorCode ?? "HISTORY_MAINTENANCE_REQUIRED")")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                if recovery.isRetrying {
                    ProgressView("Checking shared history…")
                } else {
                    Button(recovery.maintenanceRequired ? "Check status" : "Retry") {
                        Task { await store.retryGroupHistoryRecovery() }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
    }

    private func historyGroupName(_ id: String) -> String {
        guard let uuid = UUID(uuidString: id), let group = store.group(by: uuid) else { return "Shared group" }
        return group.name
    }

    private var authenticationSessionRecoveryView: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.18, green: 0.22, blue: 0.56),
                    Color(red: 0.41, green: 0.13, blue: 0.6),
                    Color(red: 0.06, green: 0.55, blue: 0.7)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()

            VStack(spacing: 20) {
                Image(systemName: "wifi.exclamationmark")
                    .font(.system(size: 52, weight: .semibold))
                    .foregroundStyle(.white)
                    .accessibilityHidden(true)

                VStack(spacing: 8) {
                    Text(store.session == nil ? "Couldn't Restore Your Session" : "Couldn't Load Your Data")
                        .font(.title2.bold())
                        .multilineTextAlignment(.center)
                    Text(store.authenticationSessionRecoveryMessage ?? "Check your connection and try again.")
                        .font(.body)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.white.opacity(0.82))
                }
                .foregroundStyle(.white)

                Button {
                    Task { await store.checkSession() }
                } label: {
                    Text("Retry")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                }
                .buttonStyle(.borderedProminent)
                .tint(.white)
                .foregroundStyle(Color(red: 0.25, green: 0.18, blue: 0.55))
            }
            .padding(32)
            .frame(maxWidth: 520)
        }
    }

    private var accountDeletionRecoveryView: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.18, green: 0.22, blue: 0.56),
                    Color(red: 0.41, green: 0.13, blue: 0.6),
                    Color(red: 0.06, green: 0.55, blue: 0.7)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()

            VStack(spacing: 20) {
                Image(systemName: "person.crop.circle.badge.minus")
                    .font(.system(size: 52, weight: .semibold))
                    .foregroundStyle(.white)
                    .accessibilityHidden(true)

                VStack(spacing: 8) {
                    Text("Finish Deleting Your Account")
                        .font(.title2.bold())
                        .multilineTextAlignment(.center)
                    Text(accountDeletionRecoveryDescription)
                        .font(.body)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.white.opacity(0.82))
                }
                .foregroundStyle(.white)

                if store.accountDeletionState == .deletingBackendAccount ||
                    store.accountDeletionState == .deletingAuthenticationAccount {
                    ProgressView("Finishing account deletion…")
                        .tint(.white)
                        .foregroundStyle(.white)
                } else {
                    Button(action: retryAccountDeletion) {
                        Text("Retry Account Deletion")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.white)
                    .foregroundStyle(Color(red: 0.25, green: 0.18, blue: 0.55))
                }

                if let recoveryError = accountDeletionRecoveryError ?? store.accountDeletionRecoveryErrorMessage {
                    Text(recoveryError)
                        .font(.footnote)
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .accessibilityLabel("Account deletion error: \(recoveryError)")
                }
            }
            .padding(32)
            .frame(maxWidth: 520)
        }
    }

    private var accountDeletionRecoveryDescription: String {
        switch store.accountDeletionState {
        case .deletingBackendAccount, .awaitingBackendDeletion:
            "Your account deletion is in progress. Finish deleting your PayBack data and sign-in account before continuing."
        case .deletingAuthenticationAccount, .awaitingAuthenticationDeletion:
            "Your PayBack data is deleted. Finish removing your sign-in account before continuing."
        case .idle:
            "Finish deleting your PayBack account before continuing."
        }
    }

    private func retryAccountDeletion() {
        accountDeletionRecoveryError = nil
        Task {
            do {
                try await store.selfDeleteAccount()
            } catch {
                accountDeletionRecoveryError = error.userFacingMessage(
                    fallback: "We couldn't finish deleting your sign-in account. Check your connection and try again."
                )
            }
        }
    }

    private func handleScenePhaseChange(oldPhase: ScenePhase, newPhase: ScenePhase) {
        AppConfig.markTiming("ScenePhase changed: \(oldPhase) -> \(newPhase)")
        // Trigger reconciliation when app becomes active
        if oldPhase != .active && newPhase == .active {
            #if DEBUG
            print("[App] App became active - triggering link state reconciliation")
            #endif

            Task {
                await store.reconcileAfterNetworkRecovery()
            }
        }
    }

    private func handleNetworkChange(wasConnected: Bool, isConnected: Bool) {
        // Trigger reconciliation when network is restored
        if !wasConnected && isConnected {
            #if DEBUG
            print("[App] Network connection restored - triggering link state reconciliation")
            #endif

            Task {
                await store.reconcileAfterNetworkRecovery()
            }
        }
    }

    private func handleDeepLink(_ url: URL) {
        #if DEBUG
        print("[DeepLink] Received URL: \(url.absoluteString)")
        #endif

        // Parse the URL: payback://link/claim?token=<uuid>
        guard url.scheme == "payback" else {
            #if DEBUG
            print("[DeepLink] Invalid scheme: \(url.scheme ?? "nil")")
            #endif
            return
        }

        guard url.host == "link" else {
            #if DEBUG
            print("[DeepLink] Invalid host: \(url.host ?? "nil")")
            #endif
            return
        }

        guard url.path == "/claim" else {
            #if DEBUG
            print("[DeepLink] Invalid path: \(url.path)")
            #endif
            return
        }

        // Extract token parameter
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let queryItems = components.queryItems,
              let tokenString = queryItems.first(where: { $0.name == "token" })?.value,
              let tokenId = UUID(uuidString: tokenString) else {
            #if DEBUG
            print("[DeepLink] Failed to extract token from URL")
            #endif
            return
        }

        #if DEBUG
        print("[DeepLink] Extracted token: \(tokenId)")
        #endif

        // Store the token to be handled by RootView
        pendingInviteToken = tokenId
    }
}

/// Monitors network connectivity status
class NetworkMonitor: ObservableObject {
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "NetworkMonitor")

    @Published var isConnected: Bool = true
    @Published var connectionType: NWInterface.InterfaceType?

    init() {
        AppConfig.markTiming("NetworkMonitor init started")
        monitor.pathUpdateHandler = { [weak self] path in
            DispatchQueue.main.async {
                self?.isConnected = path.status == .satisfied
                self?.connectionType = path.availableInterfaces.first?.type

                #if DEBUG
                if path.status == .satisfied && AppConfig.verboseLogging {
                    print("[Network] Connection available: \(path.availableInterfaces.first?.type.debugDescription ?? "unknown")")
                } else if AppConfig.verboseLogging {
                    print("[Network] Connection unavailable")
                }
                #endif
            }
        }
        monitor.start(queue: queue)
        AppConfig.markTiming("NetworkMonitor init completed")
    }

    deinit {
        monitor.cancel()
    }
}

extension NWInterface.InterfaceType {
    var debugDescription: String {
        switch self {
        case .wifi: return "WiFi"
        case .cellular: return "Cellular"
        case .wiredEthernet: return "Ethernet"
        case .loopback: return "Loopback"
        case .other: return "Other"
        @unknown default: return "Unknown"
        }
    }
}

@main
struct PayBackApp: App {
    private static var usesExpenseFixture: Bool {
        #if DEBUG && targetEnvironment(simulator)
        ExpenseAssistantFixture.isEnabled || PurchaseJourneyFixture.isPlaidSandbox
            || ProcessInfo.processInfo.arguments.contains("--purchase-journey-fixture")
        #else
        false
        #endif
    }

    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @State private var clerk: Clerk?

    #if !PAYBACK_CI_NO_CONVEX
    let convexClient: ConvexClientWithAuth<ClerkAuthResult>?
    #endif

    init() {
        // Start performance tracking
        AppConfig.markAppStart()

        // The isolated simulator fixture must never initialize a networked auth session.
        let clerk = Self.usesExpenseFixture ? nil : Clerk.configure(publishableKey: AppConfig.clerkPublishableKey)
        _clerk = State(initialValue: clerk)

        // Log startup configuration
        AppConfig.logStartupInfo()
        AppConfig.markTiming("Configuration logged")

        #if !PAYBACK_CI_NO_CONVEX
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil && !Self.usesExpenseFixture {
            let authProvider = ClerkAuthProvider(jwtTemplate: "convex")
            AppConfig.markTiming("ClerkAuthProvider created")

            let client = ConvexClientWithAuth(
                deploymentUrl: ConvexConfig.deploymentUrl,
                authProvider: authProvider
            )
            convexClient = client
            AppConfig.markTiming("ConvexClient created")

            Dependencies.configure(client: client)
            AppConfig.markTiming("Dependencies configured")
        } else {
            convexClient = nil
            AppConfig.markTiming("Convex bootstrap skipped for unit tests")
        }
        #else
        AppConfig.markTiming("Convex disabled for CI")
        #endif

        AppAppearance.configure()
        AppConfig.markTiming("Appearance configured")

        AppConfig.log("PayBack initialization complete")
    }

    var body: some Scene {
        WindowGroup {
            // Unit tests mount the views they exercise. Starting the real auth scene here
            // also starts autofocus and async account work outside each test's ownership.
            if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
                Color.clear
            } else if let clerk {
                RootViewWithStore().environment(clerk).tint(AppTheme.brand)
            } else {
                #if DEBUG && targetEnvironment(simulator)
                if ExpenseAssistantFixture.isEnabled {
                    ExpenseAssistantFixture().tint(AppTheme.brand)
                } else {
                    PurchaseJourneyFixture().tint(AppTheme.brand)
                }
                #endif
            }
        }
    }
}
