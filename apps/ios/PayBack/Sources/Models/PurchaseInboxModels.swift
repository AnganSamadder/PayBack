import Foundation

struct PurchaseConnection: Decodable, Identifiable, Sendable, Equatable {
    let id: String
    let institution_name: String
    let status: String
    let last_synced_at: Double?
    var revocation_pending: Bool?
    var disconnect_reason: String?

    var disconnectedTitle: String {
        switch disconnect_reason {
        case "consent": return "Bank permissions don’t match"
        case "unsupported": return "Account not supported"
        case "revoked": return "Access ended"
        default: return "Disconnected"
        }
    }

    func endedMessage(canLink: Bool) -> String {
        if disconnect_reason == "consent" {
            return "Imports stopped because the bank permissions don’t match PayBack’s use of your data. Contact support before trying again."
        }
        if disconnect_reason == "unsupported" {
            return canLink
                ? "This account can’t share purchases. Try another US checking account or credit card."
                : "This account can’t share purchases with PayBack."
        }
        if revocation_pending == true { return "Imports have stopped. Removal is pending." }
        return canLink && disconnect_reason == "revoked"
            ? "Access to \(institution_name) ended. Connect it again to resume imports."
            : "\(institution_name) is disconnected."
    }
}

struct ImportedPurchase: Decodable, Identifiable, Sendable, Equatable {
    let id: String
    let connection_id: String
    let merchant: String
    let description: String
    let amount_minor: Double
    let currency_code: String
    let date: String
    let pending: Bool
    let removed: Bool
    let review_status: String
    let expense_id: String?
    let excluded_reason: String?
    let revision: Double
    let updated_at: Double
    let source_kind: String?
    let receipt_text: String?
    let items: [ReceiptPurchaseItem]?
    let tax_minor: Double?
    let tip_minor: Double?
    let discount_minor: Double?
    /// Display only. A bank amount that can't be represented in whole cents has no allocatable cents.
    var unrounded_amount: String?

    var canDraft: Bool {
        !pending && !removed && excluded_reason == nil && unrounded_amount == nil &&
            review_status == "new" && expense_id == nil &&
            currency_code == "USD" && amount_minor.isFinite && amount_minor > 0 &&
            amount_minor <= 100_000_000_000 && amount_minor.rounded() == amount_minor
    }

    var unavailableReason: String? {
        if pending { return "This purchase is pending. Refresh after it posts." }
        if removed { return "Your bank removed this purchase." }
        if unrounded_amount != nil { return "Only whole cents can be split." }
        if excluded_reason != nil { return "Transfers and card payments cannot become expenses." }
        if review_status == "converted" || expense_id != nil { return "This purchase was already used for an expense." }
        if review_status == "dismissed" { return "This purchase was dismissed." }
        if currency_code != "USD" { return "Only USD purchases can become expenses." }
        if amount_minor <= 0 { return "Refunds and credits cannot become expenses." }
        return canDraft ? nil : "This purchase has an unsupported amount."
    }

    var purchaseDate: Date {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.date(from: date) ?? .distantPast
    }
}

struct PurchaseInboxSnapshot: Decodable, Sendable, Equatable {
    let connections: [PurchaseConnection]
    let purchases: [ImportedPurchase]
    let has_more: Bool
    let next_cursor: String?
    let bank_configured: Bool?
    let bank_environment: String?

    init(connections: [PurchaseConnection], purchases: [ImportedPurchase], has_more: Bool = false,
         next_cursor: String? = nil, bank_configured: Bool? = nil, bank_environment: String? = nil) {
        self.connections = connections
        self.purchases = purchases
        self.has_more = has_more
        self.next_cursor = next_cursor
        self.bank_configured = bank_configured
        self.bank_environment = bank_environment
    }

    var canLinkBank: Bool {
        bank_configured == true && (bank_environment == "sandbox" || bank_environment == "production")
    }
    var isBankSandbox: Bool { canLinkBank && bank_environment == "sandbox" }
    var requiresBankSignIn: Bool {
        canLinkBank && connections.contains { $0.status == "reauth_required" }
    }

    func inactiveBankReason(for connectionID: String) -> String {
        switch connections.first(where: { $0.id == connectionID })?.status {
        case "reauth_required" where canLinkBank: return "Reconnect this bank to split this purchase."
        case "disconnected": return "This purchase belongs to a disconnected bank."
        default: return "This bank connection is unavailable."
        }
    }

    var bankAccountsSubtitle: String {
        guard canLinkBank else { return "Linking unavailable" }
        if requiresBankSignIn {
            return isBankSandbox ? "Plaid Sandbox · Reconnect a test account" : "Reconnect to resume imports"
        }
        if isBankSandbox { return "Plaid Sandbox · Test accounts only" }
        let banks = connections.filter { $0.status == "active" }.map(\.institution_name)
        return banks.isEmpty ? "US checking accounts and credit cards" : banks.joined(separator: ", ")
    }

    static let empty = PurchaseInboxSnapshot(connections: [], purchases: [])
}

/// An app switch alone tells us nothing about the outcome of Hosted Link.
/// Keep checking on foreground until the requested bank appears or the link expires.
struct PurchaseBankLink: Identifiable, Sendable {
    enum State: Equatable, Sendable { case waiting, connected, ended, expired }
    let id = UUID()
    private let knownIDs: Set<String>
    private let reconnecting: String?
    private let expiresAt: Date
    private(set) var state: State = .waiting
    private(set) var message = "Finish in your browser and return to PayBack. If you cancelled, you can try again."

    init(previous: [PurchaseConnection], reconnecting: String?, now: Date = Date()) {
        knownIDs = Set(previous.map(\.id))
        self.reconnecting = reconnecting
        expiresAt = now.addingTimeInterval(1800) // Hosted Link's url_lifetime_seconds
    }

    mutating func update(from inbox: PurchaseInboxSnapshot, now: Date = Date()) {
        guard state == .waiting else { return }
        let matching = inbox.connections.filter { bank in
            if let reconnecting { return bank.id == reconnecting }
            return !knownIDs.contains(bank.id)
        }
        if let bank = matching.first(where: { $0.status == "active" }) {
            state = .connected
            message = reconnecting == nil
                ? "\(bank.institution_name) connected. Purchases may take a few minutes to appear."
                : "\(bank.institution_name) reconnected. Your previous purchases are still here."
        } else if let bank = matching.first(where: { $0.status == "disconnected" }) {
            state = .ended
            message = bank.endedMessage(canLink: inbox.canLinkBank)
        } else if now >= expiresAt {
            state = .expired
            message = "This sign-in link expired. Start a new sign-in to continue."
        } else {
            message = reconnecting == nil
                ? "No new account yet. Finish signing in and return here, or try again if you cancelled."
                : "Reconnection hasn’t finished. Return here after signing in or tap Reconnect account to retry."
        }
    }
}

enum PurchaseFlowError: LocalizedError {
    case actionable(String)
    var errorDescription: String? { if case .actionable(let text) = self { return text }; return nil }

    static func message(for error: Error) -> String {
        if let error = error as? PurchaseFlowError { return error.localizedDescription }
        return "This request could not finish. Refresh and try again, or contact support if it keeps happening."
    }
}

struct PurchaseDuplicateCandidate: Decodable, Identifiable, Sendable, Equatable {
    let id: String
    let merchant: String
    let amount_minor: Double
    let currency_code: String
    let date: String
    let review_status: String
    let revision: Double
    let expense_id: String?
    var source: String? = nil
    var same_transaction: Bool? = nil

    var sourceName: String {
        switch source {
        case "inactive_bank": return "Inactive bank account"
        case "bank": return "Bank purchase"
        case "receipt": return "Receipt"
        default: return "Other purchase"
        }
    }
}

struct PurchaseDuplicateCandidates: Decodable, Sendable, Equatable {
    let purchase_revision: Double
    let candidates: [PurchaseDuplicateCandidate]
    let has_more: Bool
}

enum PurchaseDuplicateResolution: String, Sendable {
    case distinct, duplicate
    case keepSelected = "keep_selected"
}
