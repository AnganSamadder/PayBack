import Foundation

struct PurchaseSourceReference: Codable, Equatable, Sendable {
    let id: String
    let revision: Double
}

extension ImportedPurchase {
    var title: String { merchant.isEmpty ? description : merchant }
    var reference: PurchaseSourceReference { .init(id: id, revision: revision) }
}

/// The split draft needs checked lines and totals. Original text stays in the receipt editor.
struct PurchaseBill: Sendable, Identifiable {
    static let limit = 8
    let sources: [ImportedPurchase]
    var isCombined: Bool { sources.count > 1 }
    var isImported: Bool { !sources.isEmpty }
    let id = UUID()
    let title: String
    let date: Date
    let totalMinor: Int64
    let items: [ReceiptPurchaseItem]
    let tax: Int64
    let tip: Int64
    let discount: Int64

    init(receipt: ReceiptPurchaseInput) throws {
        sources = []
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd"
        guard let day = formatter.date(from: receipt.date) else {
            throw PurchaseFlowError.actionable("Check the receipt date.")
        }
        date = day
        title = receipt.merchant
        totalMinor = receipt.amountMinor
        items = receipt.items
        tax = receipt.taxMinor
        tip = receipt.tipMinor
        discount = receipt.discountMinor
    }

    init(_ sources: [ImportedPurchase]) throws {
        guard (1...Self.limit).contains(sources.count),
              Set(sources.map(\.id)).count == sources.count,
              sources.allSatisfy({ $0.canDraft && !$0.id.isEmpty && ReceiptMoney.isValidDate($0.date)
                && $0.revision.isFinite && $0.revision >= 0 && $0.revision.rounded() == $0.revision }) else {
            throw PurchaseFlowError.actionable("Choose up to eight different posted purchases in US dollars.")
        }
        self.sources = sources
        title = sources.count > 1 ? "\(sources.count) purchases" : sources[0].title
        date = sources.map(\.purchaseDate).max() ?? .distantPast
        totalMinor = sources.reduce(0) { $0 + Int64($1.amount_minor) }
        guard totalMinor <= ReceiptMoney.maximumMinor else {
            throw PurchaseFlowError.actionable("Choose fewer purchases to stay within the expense limit.")
        }
        func adjustment(_ number: Double?) throws -> Int64 {
            guard let number else { return 0 }
            guard let amount = Int64(exactly: number), (0...ReceiptMoney.maximumMinor).contains(amount) else {
                throw PurchaseFlowError.actionable("Check the tax, tip and discount on this receipt.")
            }
            return amount
        }
        if sources.count == 1 {
            let source = sources[0]
            items = source.items ?? []
            tax = try adjustment(source.tax_minor)
            tip = try adjustment(source.tip_minor)
            discount = try adjustment(source.discount_minor)
        } else {
            items = sources.map { ReceiptPurchaseItem(id: $0.id, name: $0.title, amountMinor: Int64($0.amount_minor)) }
            tax = 0
            tip = 0
            discount = 0
        }
        if !items.isEmpty || sources[0].source_kind == "receipt" {
            let total = try ReceiptMoney.total(items: items, taxMinor: tax, tipMinor: tip, discountMinor: discount)
            guard total == totalMinor else { throw PurchaseFlowError.actionable("These items no longer match the purchase. Refresh and review it again.") }
        }
    }

    func draft(_ proposal: PurchaseInterpretation, group: SpendingGroup, payerID: UUID,
               roundingIDs: [UUID: UUID] = [:]) throws -> PurchaseExpenseDraft {
        try PurchaseExpenseDraft(bill: self, group: group, payerID: payerID, proposal: proposal, roundingIDs: roundingIDs)
    }
}

struct PurchaseExpenseDraft: Identifiable, Sendable {
    let id = UUID()
    let bill: PurchaseBill
    var sources: [PurchaseSourceReference] { bill.sources.map(\.reference) }
    var method: PurchaseDraftMethod = .manual
    var description: String
    let amount: Double
    let date: Date
    let payerID: UUID
    let amounts: [UUID: Double]
    let interpretation: PurchaseInterpretation
    let itemSubtotals: [UUID: Int64]?
    /// Preserve the same tie-break order when refining a reviewed draft.
    let roundingIDs: [UUID: UUID]

    fileprivate init(bill: PurchaseBill, group: SpendingGroup, payerID: UUID, proposal: PurchaseInterpretation,
                     roundingIDs: [UUID: UUID]) throws {
        let ids = group.members.map(\.id)
        let allowed = Set(ids)
        guard allowed.count == ids.count, allowed.contains(payerID),
              Set(ids.map { roundingIDs[$0] ?? $0 }).count == ids.count else {
            throw PurchaseFlowError.actionable("Choose a current group or friend again.")
        }
        self.roundingIDs = roundingIDs
        var cents: [UUID: Int64]
        switch proposal {
        case .amounts, .clarification:
            cents = try proposal.amountShares(totalMinor: bill.totalMinor, orderedIDs: ids)
            itemSubtotals = nil
        case .items(let assignments):
            func allocate(_ tax: Int64, _ tip: Int64, _ discount: Int64) throws -> [UUID: Int64] {
                try ReceiptItemSplit.allocate(items: bill.items, assignments: assignments, taxMinor: tax,
                    tipMinor: tip, discountMinor: discount, participantIDs: ids, roundingIDs: roundingIDs)
                    .filter { $0.value > 0 }
            }
            cents = try allocate(bill.tax, bill.tip, bill.discount)
            itemSubtotals = try allocate(0, 0, 0)
        }
        guard cents.values.reduce(0, +) == bill.totalMinor else {
            throw PurchaseFlowError.actionable("The shares need to match the full amount.")
        }
        if cents[payerID] == nil { cents[payerID] = 0 }
        if group.isDirect == true, cents.count != 2 {
            throw PurchaseFlowError.actionable("Give the person who didn’t pay a share of the expense.")
        }
        self.bill = bill
        self.payerID = payerID
        interpretation = proposal
        amounts = cents.mapValues { Double($0) / 100 }
        description = bill.title
        amount = Double(bill.totalMinor) / 100
        date = bill.date
    }
}
