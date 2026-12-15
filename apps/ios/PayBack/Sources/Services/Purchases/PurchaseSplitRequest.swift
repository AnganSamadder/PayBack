import Foundation

extension ReceiptPurchaseItem {
    /// “The cab” can refer to City Cab. Callers must still reject collisions such as two teas.
    var splitLabels: [String] {
        let parts = name.split(whereSeparator: \.isWhitespace)
        guard parts.count > 1, let last = parts.last, last.count >= 3,
              last.allSatisfy(\.isLetter),
              !["the", "and", "all", "rest", "item", "each", "for", "with"].contains(last.lowercased())
        else { return [name] }
        return [name, String(last)]
    }
}

/// Single-use context. The interpreter sees only the chosen people and reviewed item labels.
struct PurchaseSplitRequest: Sendable {
    struct Person: Equatable, Sendable {
        let id: UUID
        let name: String
        let isMe: Bool
    }

    let instruction: String
    let totalMinor: Int64
    let people: [Person]
    let items: [ReceiptPurchaseItem]
    var previous: PurchaseInterpretation? = nil
    /// The payer comes from the editor. A spoken name never changes who paid.
    var expensePayerID: UUID? = nil

    var payerID: UUID? { expensePayerID ?? people.first(where: \.isMe)?.id }

    var currencyClarification: PurchaseInterpretation? {
        guard ReceiptMoney.hasForeignCurrency(instruction) else { return nil }
        return .clarification("Enter the shares in US dollars (USD). PayBack can’t convert currencies.")
    }

    var payerGuidance: String {
        if expensePayerID == nil {
            return "Imported purchases use you as the payer. If someone else paid, choose them in Add Expense and enter the total there."
        }
        return "Check who paid above. For your part of the bill, try “My share is…”"
    }

    /// The model can propose shares, never a payer or a transfer. The rules
    /// may consume a matching payment clause before we consider a model call.
    var mentionsPayment: Bool {
        let text = instruction.lowercased()
        return text.contains(#/\b(?:paid|payer|owed|fronted|reimburs\w*|footed|covered|bought|lent|borrowed|card|picked\s+(?:it\s+)?up)\b/#)
            || text.contains(#/\b(?:owe|owes|pay|pays)\s+(?:\p{L}|\$?[\d.,]+\s+to\b)/#)
    }

    /// In a two-person expense a single exact share determines the other share.
    func otherPerson(for fixed: [UUID: Int64]) -> UUID? {
        guard people.count == 2, fixed.count == 1,
              let share = fixed.first, share.value < totalMinor,
              people.contains(where: { $0.id == share.key }) else { return nil }
        return people.first(where: { $0.id != share.key })?.id
    }
}

/// Both model and rule results are proposals. The app checks membership and reconciles every cent.
enum PurchaseInterpretation: Equatable, Sendable {
    case amounts(fixed: [UUID: Int64], remainder: Set<UUID>)
    case items([String: Set<UUID>])
    case clarification(String)
}

struct ReceiptReading: Equatable, Sendable {
    var merchant: String?
    var date: String?
    var items: [ReceiptPurchaseItem] = []
    var taxMinor: Int64?
    var tipMinor: Int64?
    var discountMinor: Int64?
    var totalMinor: Int64?
    var allowsCalculatedTotal = true
    var warnings: [String] = []
}
