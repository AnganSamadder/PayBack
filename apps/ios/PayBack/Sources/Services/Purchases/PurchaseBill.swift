import Foundation

/// The split draft needs checked lines and totals. Original text stays in the receipt editor.
struct PurchaseBill: Sendable, Identifiable {
    let id = UUID()
    let title: String
    let date: Date
    let totalMinor: Int64
    let items: [ReceiptPurchaseItem]
    let tax: Int64
    let tip: Int64
    let discount: Int64

    init(receipt: ReceiptPurchaseInput) throws {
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

    func draft(_ proposal: PurchaseInterpretation, group: SpendingGroup, payerID: UUID,
               roundingIDs: [UUID: UUID] = [:]) throws -> PurchaseExpenseDraft {
        try PurchaseExpenseDraft(bill: self, group: group, payerID: payerID, proposal: proposal, roundingIDs: roundingIDs)
    }
}

struct PurchaseExpenseDraft: Identifiable, Sendable {
    let id = UUID()
    let bill: PurchaseBill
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
