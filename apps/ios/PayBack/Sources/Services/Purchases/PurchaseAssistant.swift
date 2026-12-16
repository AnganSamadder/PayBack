import Foundation

enum PurchaseFlowError: LocalizedError {
    case actionable(String)
    var errorDescription: String? { if case .actionable(let text) = self { return text }; return nil }

    static func message(for error: Error) -> String {
        if let error = error as? PurchaseFlowError { return error.localizedDescription }
        return "This request could not finish. Refresh and try again, or contact support if it keeps happening."
    }
}

enum PurchaseEntryMode: String, Identifiable, CaseIterable {
    case describe = "Describe"
    case items = "Items"
    case amounts = "Amounts"
    var id: Self { self }
}

enum PurchaseDraftMethod: String, Sendable {
    case typed = "From your description"
    case device = "On-device AI"
    case equal = "Equal split"
    case items = "Item split"
    case manual = "Exact amounts"
}

enum PurchaseAssistant {
    /// Try exact rules first. Only the on-device model can interpret other wording.
    static func interpret(_ request: PurchaseSplitRequest,
                          device: (PurchaseSplitRequest) async throws -> PurchaseInterpretation? = DeviceSplitAssistant.interpret
    ) async throws -> (PurchaseInterpretation, PurchaseDraftMethod) {
        try Task.checkCancellation()
        guard !request.instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              request.instruction.utf16.count <= 1_000 else {
            throw PurchaseFlowError.actionable("Describe the split in up to 1,000 characters.")
        }
        if let issue = request.currencyClarification { return (issue, .typed) }
        if let result = SplitInstructions.interpret(request) { return (result, .typed) }
        do {
            if let result = try await device(request) {
                try Task.checkCancellation()
                return (result, .device)
            }
        } catch is CancellationError { throw CancellationError() }
        catch {
            throw PurchaseFlowError.actionable("On-device AI couldn’t finish. Try simpler wording or enter amounts.")
        }
        if !request.items.isEmpty {
            throw PurchaseFlowError.actionable("Use each item’s name as shown, or assign the lines to people yourself.")
        }
        throw PurchaseFlowError.actionable("Try a name and an amount, then say who covers the rest. You can also enter amounts directly.")
    }
}

extension AppStore {
    /// A linked friend's local ID may sort before the payer while their account ID sorts after it.
    /// Keep the recipient of a rounding cent stable when editing a direct split.
    @MainActor
    func purchaseRoundingIDs(for group: SpendingGroup) -> [UUID: UUID] {
        guard group.isDirect == true, let person = group.members.first(where: { !isMe($0.id) }),
              let friend = accountFriend(for: person), friend.hasLinkedAccount,
              let canonical = friend.linkedMemberId else { return [:] }
        return [person.id: canonical]
    }

    /// Do not publish to a different roster than the one the person reviewed.
    @MainActor
    func purchaseAudienceIsCurrent(_ group: SpendingGroup, individuallySelected: Bool = false) -> Bool {
        guard group.members.filter({ isMe($0.id) }).count == 1 else { return false }
        if group.isDirect == true || individuallySelected {
            let others = group.members.filter { !isMe($0.id) }
            guard group.isDirect == true ? others.count == 1 : others.count >= 2 else { return false }
            let friends = confirmedFriends
            return others.allSatisfy { partner in
                let aliases = accountFriendIdentityMemberIds(for: [partner.id] + (partner.accountFriendMemberId.map { [$0] } ?? []))
                return friends.contains { candidate in
                    aliases.contains(candidate.id) || areSamePerson(candidate.id, partner.id)
                }
            }
        }
        guard let current = navigationGroup(id: group.id), current.isDirect != true else { return false }
        let members = ExpenseAuthoringGroupProjection.draft(from: current).members
        return members.count == group.members.count && zip(members, group.members).allSatisfy {
            $0.id == $1.id && $0.name == $1.name
        }
    }
}
