import Foundation

/// A user-entered receipt row. Amounts are cents, never floating-point input.
struct ReceiptPurchaseItem: Identifiable, Sendable, Equatable, Decodable {
    let id: String
    let name: String
    let amountMinor: Int64

    init(id: String = UUID().uuidString, name: String, amountMinor: Int64) {
        self.id = id
        self.name = name
        self.amountMinor = amountMinor
    }

    private enum CodingKeys: String, CodingKey { case id, name; case amountMinor = "amount_minor" }
}

/// A checked receipt. Only the title, date, total and approved shares go into the expense.
struct ReceiptPurchaseInput: Sendable, Equatable {
    let requestID: String
    let merchant: String
    let date: String
    let amountMinor: Int64
    let receiptText: String
    let items: [ReceiptPurchaseItem]
    let taxMinor: Int64
    let tipMinor: Int64
    let discountMinor: Int64

    init(requestID: String = UUID().uuidString, merchant: String, date: String, amountMinor: Int64,
         receiptText: String = "", items: [ReceiptPurchaseItem], taxMinor: Int64 = 0,
         tipMinor: Int64 = 0, discountMinor: Int64 = 0) throws {
        let merchant = merchant.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !requestID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, requestID.utf16.count <= 200,
              !merchant.isEmpty, merchant.utf16.count <= 200, receiptText.utf16.count <= 20_000,
              ReceiptMoney.isValidDate(date) else {
            throw PurchaseFlowError.actionable("Add a merchant and a valid date. Keep pasted receipt text under 20,000 characters.")
        }
        let total = try ReceiptMoney.total(items: items, taxMinor: taxMinor, tipMinor: tipMinor, discountMinor: discountMinor)
        guard total == amountMinor else {
            throw PurchaseFlowError.actionable("Items plus tax and tip, minus discount, must match the receipt total.")
        }
        self.requestID = requestID
        self.merchant = merchant
        self.date = date
        self.amountMinor = amountMinor
        self.receiptText = receiptText
        self.items = items.map { ReceiptPurchaseItem(id: $0.id, name: $0.name.trimmingCharacters(in: .whitespacesAndNewlines), amountMinor: $0.amountMinor) }
        self.taxMinor = taxMinor
        self.tipMinor = tipMinor
        self.discountMinor = discountMinor
    }
}

enum ReceiptMoney {
    /// Check before reading prices or interpreting a description. A bare dollar sign means USD.
    static func hasForeignCurrency(_ text: String) -> Bool {
        if text.contains(#/(?!\$)\p{Sc}/#)
            || text.contains(#/(?i)\b(?:C|CA|A|AU|NZ|HK|R|S|SG|NT|MX|BR|TT|B|J)\$/#)
            || text.contains(#/(?i)\b(?:(?:canadian|australian|new zealand|hong kong|singapore|taiwan) dollars?|euros?|pounds? sterling|rupees?|pesos?|yen|yuan|francs?|krona|kronor)\b/#) {
            return true
        }
        // An explicit declaration may precede the amount by several lines.
        let declaration = #/(?i)\b(?:currency\h*[:=]?\h*|(?:prices?|amounts?|paid|billed|total|charges?)\h+in\h+)([a-z]{3})\b/#
        for match in text.matches(of: declaration) {
            let code = match.1.uppercased()
            if code != "USD", Locale.Currency(code).isISOCurrency { return true }
        }
        if text.contains(#/(?i)\b(?:CAD|EUR|GBP|JPY|CNY|INR|AUD|NZD|MXN|CHF|HKD|SGD|BRL|KRW|PHP|THB|ZAR)\b/#) {
            return true
        }
        let codePattern = #/(?im)\b([a-z]{3})(?=\h*\$?\d)|\d\h*([a-z]{3})\b|^\h*([a-z]{3})\h*$/#
        for match in text.matches(of: codePattern) {
            guard let value = match.1 ?? match.2 ?? match.3 else { continue }
            let code = value.uppercased()
            guard code != "USD", Locale.Currency(code).isISOCurrency else { continue }
            // These can be words or item names. A currency declaration above takes precedence.
            if code == "ALL", match.1 != nil, text[match.range.upperBound...].contains(#/^\h*\d+\h+\p{L}/#) { continue }
            if ["ALL", "TRY", "PEN", "MAD", "TOP", "BOB", "COP", "GEL", "BAM", "SOS", "CUP"].contains(code),
               value != code { continue }
            return true
        }
        return false
    }

    static let maximumMinor: Int64 = 100_000_000_000

    /// Decimal entry is explicit USD; sub-cent precision is rejected rather than rounded.
    static func parseMinor(_ text: String) throws -> Int64 {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), !parts[0].isEmpty,
              parts[0].utf8.allSatisfy({ (48...57).contains($0) }),
              parts.count == 1 || (1...2).contains(parts[1].count) && parts[1].utf8.allSatisfy({ (48...57).contains($0) }),
              let dollars = Int64(parts[0]), dollars <= maximumMinor / 100 else {
            throw PurchaseFlowError.actionable("Enter a USD amount with up to two decimal places, such as 12.30.")
        }
        let fraction = parts.count == 1 ? 0 : Int64(parts[1])! * (parts[1].count == 1 ? 10 : 1)
        let cents = dollars * 100 + fraction
        guard cents <= maximumMinor else { throw PurchaseFlowError.actionable("This amount is too large.") }
        return cents
    }

    /// Give the same correction for a typed, on-device or manually edited split.
    static func splitIssue(remaining: Int64, hasRecipients: Bool) -> String? {
        if remaining < 0 { return "The shares are $\(formatMinor(-remaining)) over the total." }
        if remaining > 0 && !hasRecipients { return "Who covers the remaining $\(formatMinor(remaining))?" }
        return nil
    }

    static func formatMinor(_ amount: Int64) -> String {
        let absolute = amount.magnitude
        return "\(amount < 0 ? "-" : "")\(absolute / 100).\(String(format: "%02llu", absolute % 100))"
    }

    static func isValidDate(_ date: String) -> Bool {
        guard date.utf8.count == 10 else { return false }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.isLenient = false
        guard let parsed = formatter.date(from: date) else { return false }
        return formatter.string(from: parsed) == date
    }

    static func total(items: [ReceiptPurchaseItem], taxMinor: Int64, tipMinor: Int64, discountMinor: Int64) throws -> Int64 {
        guard (1...100).contains(items.count), Set(items.map(\.id)).count == items.count,
              items.allSatisfy({ !$0.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.id.utf16.count <= 100 &&
                  !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.name.trimmingCharacters(in: .whitespacesAndNewlines).utf16.count <= 200 &&
                  (1...maximumMinor).contains($0.amountMinor) }),
              [taxMinor, tipMinor, discountMinor].allSatisfy({ (0...maximumMinor).contains($0) }) else {
            throw PurchaseFlowError.actionable("Add 1–100 named items with positive amounts, and nonnegative tax, tip, and discount.")
        }
        // At most 100 bounded item amounts plus two adjustments cannot overflow Int64.
        let total = items.reduce(Int64(0)) { $0 + $1.amountMinor } + taxMinor + tipMinor - discountMinor
        guard (1...maximumMinor).contains(total) else {
            throw PurchaseFlowError.actionable("The receipt total must be positive and within the supported amount.")
        }
        return total
    }
}

enum ReceiptItemSplit {
    /// Items are shared evenly among assignees. The adjusted total is proportional to those
    /// item shares; largest remainders receive leftover cents, with UUID order breaking ties.
    static func allocate(items: [ReceiptPurchaseItem], assignments: [String: Set<UUID>], taxMinor: Int64,
                         tipMinor: Int64, discountMinor: Int64, participantIDs: [UUID],
                         roundingIDs: [UUID: UUID] = [:]) throws -> [UUID: Int64] {
        let total = try ReceiptMoney.total(items: items, taxMinor: taxMinor, tipMinor: tipMinor, discountMinor: discountMinor)
        let allowed = Set(participantIDs)
        guard !allowed.isEmpty, allowed.count == participantIDs.count, Set(assignments.keys) == Set(items.map(\.id)) else {
            throw PurchaseFlowError.actionable("Assign every receipt item to current participants.")
        }
        func rank(_ id: UUID) -> String { (roundingIDs[id] ?? id).uuidString }
        var weights = Dictionary(uniqueKeysWithValues: participantIDs.map { ($0, Int64(0)) })
        for item in items {
            guard let assignees = assignments[item.id], !assignees.isEmpty, assignees.isSubset(of: allowed) else {
                throw PurchaseFlowError.actionable("Assign every receipt item to current participants.")
            }
            let sorted = assignees.sorted { rank($0) < rank($1) }
            let count = Int64(sorted.count)
            for (index, id) in sorted.enumerated() {
                weights[id, default: 0] += item.amountMinor / count + (Int64(index) < item.amountMinor % count ? 1 : 0)
            }
        }
        let subtotal = UInt64(items.reduce(Int64(0)) { $0 + $1.amountMinor })
        var shares: [UUID: Int64] = [:]
        var remainders: [(UUID, UInt64)] = []
        for (id, weight) in weights {
            // Full-width integer arithmetic also covers the largest supported receipts exactly.
            let product = UInt64(total).multipliedFullWidth(by: UInt64(weight))
            let division = subtotal.dividingFullWidth(product)
            shares[id] = Int64(division.quotient)
            remainders.append((id, division.remainder))
        }
        remainders.sort { $0.1 == $1.1 ? rank($0.0) < rank($1.0) : $0.1 > $1.1 }
        let remaining = total - shares.values.reduce(0, +)
        for index in 0..<Int(remaining) { shares[remainders[index].0, default: 0] += 1 }
        return shares
    }
}
