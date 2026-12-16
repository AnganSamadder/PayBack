import Foundation

/// The ordinary Add Expense editor supplies the total and audience directly.
/// No inbox record, transaction, or instructions are needed to save these shares.
struct ExpenseSplitContext: Identifiable, Sendable {
    let id = UUID()
    let totalMinor: Int64
    let payerID: UUID
    let people: [PurchaseSplitRequest.Person]
    private let kind: ExpenseContextKind

    init(total: Double, payerID: UUID?, people: [PurchaseSplitRequest.Person], kind: ExpenseContextKind) throws {
        guard let cents = ExpenseMoneyLogic.cents(total), cents > 0 else {
            throw PurchaseFlowError.actionable("Enter the expense total first.")
        }
        let ids = Set(people.map(\.id))
        guard ids.count == people.count, ids.count >= 2, kind != .direct || ids.count == 2,
              people.filter(\.isMe).count == 1 else {
            throw PurchaseFlowError.actionable("In Split, include yourself and at least one other person.")
        }
        guard let payerID, ids.contains(payerID) else {
            throw PurchaseFlowError.actionable("Include the person who paid in the split.")
        }
        self.totalMinor = cents
        self.payerID = payerID
        self.people = people
        self.kind = kind
    }

    func request(_ instruction: String, previous: PurchaseInterpretation? = nil) -> PurchaseSplitRequest {
        PurchaseSplitRequest(instruction: instruction, totalMinor: totalMinor, people: people, items: [],
                             previous: previous, expensePayerID: payerID)
    }

    func changingPayer(to id: UUID) throws -> Self {
        try Self(total: Double(totalMinor) / 100, payerID: id, people: people, kind: kind)
    }

    func review(_ plan: PurchaseInterpretation, method: PurchaseDraftMethod) throws -> ExpenseSplitReview {
        var cents = try plan.amountShares(totalMinor: totalMinor, orderedIDs: people.map(\.id))
        if cents[payerID] == nil { cents[payerID] = 0 }
        guard kind != .direct || cents.count == 2 else {
            throw PurchaseFlowError.actionable("Give the person who didn’t pay a share of the expense.")
        }
        if kind == .groupedIndividual {
            guard cents.count > 1, people.contains(where: { $0.isMe && cents[$0.id] != nil }) else {
                throw PurchaseFlowError.actionable("Include yourself and at least one friend, or split in a group.")
            }
        }
        return ExpenseSplitReview(context: self, interpretation: plan, method: method,
                                  amounts: cents.mapValues { Double($0) / 100 })
    }
}

struct ExpenseSplitReview: Sendable {
    let context: ExpenseSplitContext
    let interpretation: PurchaseInterpretation
    let method: PurchaseDraftMethod
    let amounts: [UUID: Double]

    func validation(total: Double, payerID: UUID?) -> String? {
        if ExpenseMoneyLogic.cents(total) != context.totalMinor { return "The total changed. Review the split again." }
        if payerID != context.payerID { return "The payer changed. Review the split again." }
        return nil
    }
}

extension PurchaseInterpretation {
    static func manual(people: [PurchaseSplitRequest.Person], values: [UUID: String],
                       shareRemaining: Bool) throws -> Self {
        var fixed: [UUID: Int64] = [:]
        var remainder: Set<UUID> = []
        for person in people {
            let text = values[person.id, default: ""].trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { fixed[person.id] = try ReceiptMoney.parseMinor(text) }
            else if shareRemaining { remainder.insert(person.id) }
        }
        return .amounts(fixed: fixed, remainder: remainder)
    }

    /// Both imported and typed totals use the same cent allocation in review order.
    func amountShares(totalMinor: Int64, orderedIDs: [UUID]) throws -> [UUID: Int64] {
        if case .clarification(let message) = self { throw PurchaseFlowError.actionable(message) }
        let allowed = Set(orderedIDs)
        guard case .amounts(let fixed, let remainder) = self, allowed.count == orderedIDs.count,
              Set(fixed.keys).isSubset(of: allowed), remainder.isSubset(of: allowed),
              remainder.isDisjoint(with: fixed.keys),
              fixed.values.allSatisfy({ (0...ReceiptMoney.maximumMinor).contains($0) }) else {
            throw PurchaseFlowError.actionable("Use one nonnegative share per person in this split.")
        }
        let remaining = totalMinor - fixed.values.reduce(0, +)
        if let issue = ReceiptMoney.splitIssue(remaining: remaining, hasRecipients: !remainder.isEmpty) {
            throw PurchaseFlowError.actionable(issue)
        }
        var cents = fixed
        let count = Int64(remainder.count)
        for (offset, id) in orderedIDs.filter({ remainder.contains($0) }).enumerated() {
            cents[id] = remaining / count + (Int64(offset) < remaining % count ? 1 : 0)
        }
        // Zero excludes a nonpayer from the expense and its visibility.
        return cents.filter { $0.value > 0 }
    }
}
