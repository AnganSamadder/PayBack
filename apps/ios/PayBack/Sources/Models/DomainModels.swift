import Foundation

struct GroupMember: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    var name: String
    var profileImageUrl: String?
    var profileColorHex: String?
    var isCurrentUser: Bool?
    var accountFriendMemberId: UUID?

    init(
        id: UUID = UUID(),
        name: String,
        profileImageUrl: String? = nil,
        profileColorHex: String? = nil,
        isCurrentUser: Bool? = nil,
        accountFriendMemberId: UUID? = nil
    ) {
        self.id = id
        self.name = name
        self.profileImageUrl = profileImageUrl
        self.profileColorHex = profileColorHex
        self.isCurrentUser = isCurrentUser
        self.accountFriendMemberId = accountFriendMemberId
    }

    // Helper to safely check if this is the current user
    var isMe: Bool { isCurrentUser ?? false }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    static func == (lhs: GroupMember, rhs: GroupMember) -> Bool {
        lhs.id == rhs.id
    }
}

struct SpendingGroup: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    var name: String
    var members: [GroupMember]
    var createdAt: Date
    // Direct person-to-person group if true; hidden from regular Groups list
    var isDirect: Bool?
    // Whether this is debug/test data
    var isDebug: Bool?
    /// Read-only server projection cached with this group, never mutation authority.
    let memberIdentityMap: [UUID: UUID]?

    init(
        id: UUID = UUID(),
        name: String,
        members: [GroupMember],
        createdAt: Date = Date(),
        isDirect: Bool? = false,
        isDebug: Bool? = false,
        memberIdentityMap: [UUID: UUID]? = nil
    ) {
        self.id = id
        self.name = name
        self.members = members
        self.createdAt = createdAt
        self.isDirect = isDirect
        self.isDebug = isDebug
        self.memberIdentityMap = memberIdentityMap
    }

    // Equality based on ID only (entity identity)
    static func == (lhs: SpendingGroup, rhs: SpendingGroup) -> Bool {
        lhs.id == rhs.id
    }

    // Hash based on ID only
    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

struct ExpenseSplit: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    let memberId: UUID
    var amount: Double
    var isSettled: Bool // Individual settlement status

    init(id: UUID = UUID(), memberId: UUID, amount: Double, isSettled: Bool = false) {
        self.id = id
        self.memberId = memberId
        self.amount = amount
        self.isSettled = isSettled
    }
}

/// A sub-cost breakdown within an expense (e.g., individual items on a receipt)
public struct Subexpense: Codable, Identifiable, Equatable, Hashable, Sendable {
    public let id: UUID
    public var amount: Double
    // No label needed as per requirements

    public init(id: UUID = UUID(), amount: Double) {
        self.id = id
        self.amount = amount
    }
}

enum ExpenseContextKind: String, Codable, Hashable, Sendable {
    case group
    case direct
    case groupedIndividual = "grouped_individual"
}

struct Expense: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    let groupId: UUID
    var contextKind: ExpenseContextKind
    var description: String
    var date: Date
    var totalAmount: Double
    var paidByMemberId: UUID
    var involvedMemberIds: [UUID]
    var splits: [ExpenseSplit] // amounts owed per member with individual settlement status
    var isSettled: Bool // Overall settlement status (all splits settled)
    var participantNames: [UUID: String]? // Optional cache of participant display names from remote payload
    var isDebug: Bool // Whether this is debug/test data (not synced to real transactions)
    var subexpenses: [Subexpense]? // Optional breakdown of the total amount into sub-costs
    var notes: String?
    var ownerEmail: String?
    var ownerAccountId: String?
    /// Nil means the historical denomination was never recorded. Preserve this
    /// value in storage and transport; display compatibility is computed below.
    let currencyCode: String?
    /// Older app versions displayed all amounts in the device's currency without
    /// saving a denomination. Keep that presentation for those records without
    /// rewriting their history or converting explicitly recorded currencies.
    var displayCurrencyCode: String { currencyCode ?? ExpenseMoneyText.legacyCurrencyCode }
    /// Server-derived owner-scoped identity retained with the trusted local snapshot.
    /// Portable imports and mutation DTOs never accept it as authority.
    let financialIdentityMap: [UUID: UUID]?

    /// Older records may list only the people taking a share. Keep their raw rows intact.
    func involvesMember(where matches: (UUID) -> Bool) -> Bool {
        matches(paidByMemberId) || involvedMemberIds.contains(where: matches) ||
            splits.contains { matches($0.memberId) }
    }

    enum CodingKeys: String, CodingKey {
        case id, groupId, contextKind, description, date, totalAmount, paidByMemberId, involvedMemberIds, splits, isSettled, participantNames, isDebug, subexpenses, notes, ownerEmail, ownerAccountId, currencyCode, financialIdentityMap
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        groupId = try container.decode(UUID.self, forKey: .groupId)
        contextKind = try container.decodeIfPresent(ExpenseContextKind.self, forKey: .contextKind) ?? .group
        description = try container.decode(String.self, forKey: .description)
        date = try container.decode(Date.self, forKey: .date)
        totalAmount = try container.decode(Double.self, forKey: .totalAmount)
        paidByMemberId = try container.decode(UUID.self, forKey: .paidByMemberId)
        involvedMemberIds = try container.decode([UUID].self, forKey: .involvedMemberIds)
        splits = try container.decode([ExpenseSplit].self, forKey: .splits)
        isSettled = try container.decode(Bool.self, forKey: .isSettled)
        // participantNames is optional - decode if present, otherwise nil
        participantNames = try container.decodeIfPresent([UUID: String].self, forKey: .participantNames)
        // isDebug defaults to false if not present (backward compatibility)
        isDebug = try container.decodeIfPresent(Bool.self, forKey: .isDebug) ?? false
        // subexpenses is optional - decode if present, otherwise nil
        subexpenses = try container.decodeIfPresent([Subexpense].self, forKey: .subexpenses)
        notes = try container.decodeIfPresent(String.self, forKey: .notes)
        ownerEmail = try container.decodeIfPresent(String.self, forKey: .ownerEmail)
        ownerAccountId = try container.decodeIfPresent(String.self, forKey: .ownerAccountId)
        currencyCode = try container.decodeIfPresent(String.self, forKey: .currencyCode)
        financialIdentityMap = try container.decodeIfPresent([UUID: UUID].self, forKey: .financialIdentityMap)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(groupId, forKey: .groupId)
        try container.encode(contextKind, forKey: .contextKind)
        try container.encode(description, forKey: .description)
        try container.encode(date, forKey: .date)
        try container.encode(totalAmount, forKey: .totalAmount)
        try container.encodeIfPresent(currencyCode, forKey: .currencyCode)
        try container.encodeIfPresent(financialIdentityMap, forKey: .financialIdentityMap)
        try container.encode(paidByMemberId, forKey: .paidByMemberId)
        try container.encode(involvedMemberIds, forKey: .involvedMemberIds)
        try container.encode(splits, forKey: .splits)
        try container.encode(isSettled, forKey: .isSettled)
        // Only encode participantNames if it's not nil (backward compatibility)
        if let participantNames = participantNames {
            try container.encode(participantNames, forKey: .participantNames)
        }
        // Only encode isDebug if true (to minimize payload for normal expenses)
        if isDebug {
            try container.encode(isDebug, forKey: .isDebug)
        }
        // Only encode subexpenses if present
        if let subexpenses = subexpenses, !subexpenses.isEmpty {
            try container.encode(subexpenses, forKey: .subexpenses)
        }
        if let notes {
            try container.encode(notes, forKey: .notes)
        }
        if let ownerEmail {
            try container.encode(ownerEmail, forKey: .ownerEmail)
        }
        if let ownerAccountId {
            try container.encode(ownerAccountId, forKey: .ownerAccountId)
        }
    }

    init(
        id: UUID = UUID(),
        groupId: UUID,
        description: String,
        date: Date = Date(),
        totalAmount: Double,
        paidByMemberId: UUID,
        involvedMemberIds: [UUID],
        splits: [ExpenseSplit],
        isSettled: Bool = false,
        contextKind: ExpenseContextKind = .group,
        participantNames: [UUID: String]? = nil,
        isDebug: Bool = false,
        subexpenses: [Subexpense]? = nil,
        notes: String? = nil,
        ownerEmail: String? = nil,
        ownerAccountId: String? = nil,
        currencyCode: String? = "USD",
        financialIdentityMap: [UUID: UUID]? = nil
    ) {
        self.id = id
        self.groupId = groupId
        self.contextKind = contextKind
        self.description = description
        self.date = date
        self.totalAmount = totalAmount
        self.paidByMemberId = paidByMemberId
        self.involvedMemberIds = involvedMemberIds
        self.splits = splits
        self.isSettled = isSettled
        self.participantNames = participantNames
        self.isDebug = isDebug
        self.subexpenses = subexpenses
        let trimmedNotes = notes?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.notes = trimmedNotes?.isEmpty == false ? trimmedNotes : nil
        self.ownerEmail = ownerEmail
        self.ownerAccountId = ownerAccountId
        self.currencyCode = currencyCode
        self.financialIdentityMap = financialIdentityMap
    }

    // Computed property to check if all splits are settled
    var allSplitsSettled: Bool {
        splits.allSatisfy { $0.isSettled }
    }

    // Computed property to get unsettled splits
    var unsettledSplits: [ExpenseSplit] {
        splits.filter { !$0.isSettled }
    }

    // Computed property to get settled splits
    var settledSplits: [ExpenseSplit] {
        splits.filter { $0.isSettled }
    }

    // Check if a specific member's split is settled
    func isSettled(for memberId: UUID) -> Bool {
        let matching = splits.filter { $0.memberId == memberId }
        return !matching.isEmpty && matching.allSatisfy(\.isSettled)
    }

    // Get split for a specific member
    func split(for memberId: UUID) -> ExpenseSplit? {
        let matching = splits.filter { $0.memberId == memberId }
        guard let first = matching.first else { return nil }
        // A read-only summary; the original stable rows remain in `splits`.
        return ExpenseSplit(id: first.id, memberId: memberId, amount: matching.reduce(0) { $0 + $1.amount }, isSettled: matching.allSatisfy(\.isSettled))
    }

    // Check if expense has subexpenses breakdown
    var hasSubexpenses: Bool {
        guard let subs = subexpenses else { return false }
        return !subs.isEmpty
    }
}

struct AppData: Codable, Sendable {
    var groups: [SpendingGroup]
    var expenses: [Expense]
}
