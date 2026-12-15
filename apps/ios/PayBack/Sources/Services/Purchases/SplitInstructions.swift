import Foundation

/// A small offline grammar. Every clause must be consumed before we return a proposal.
struct SplitInstructions {
    private let request: PurchaseSplitRequest
    private let everyone: Set<UUID>
    private var words: ArraySlice<String>
    private var names: [[String]: Set<UUID>] = [:]
    private var labels: [[String]: Set<String>] = [:]

    private enum Issue: Error {
        case unsupported
        case clarify(String)
    }

    static func interpret(_ request: PurchaseSplitRequest) -> PurchaseInterpretation? {
        guard request.instruction.utf16.count <= 1000, request.totalMinor > 0,
              request.people.filter(\.isMe).count == 1,
              Set(request.people.map(\.id)).count == request.people.count else { return nil }
        var parser = Self(request)
        do {
            return try parser.parse()
        } catch Issue.clarify(let message) {
            return .clarification(message)
        } catch {
            if request.mentionsPayment || parser.payerOwesOnlyShare {
                return .clarification(request.payerGuidance)
            }
            return nil
        }
    }

    private var payerOwesOnlyShare = false

    private static func tokens(_ text: String) -> [String] {
        text.lowercased().replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "'ll ", with: " will ")
            .replacingOccurrences(of: ". ", with: " ; ")
            .replacingOccurrences(of: ",", with: " , ")
            .replacingOccurrences(of: ";", with: " ; ")
            .split(whereSeparator: \.isWhitespace).map(String.init)
    }

    private init(_ request: PurchaseSplitRequest) {
        self.request = request
        everyone = Set(request.people.map(\.id))
        var text = request.instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.last == "." || text.last == "!" { text.removeLast() }
        words = Self.tokens(text)[...]
        for person in request.people {
            let name = Self.tokens(person.name)
            if let first = name.first {
                names[name, default: []].insert(person.id)
                names[[first], default: []].insert(person.id)
            }
            if person.isMe {
                names[["i"], default: []].insert(person.id)
                names[["me"], default: []].insert(person.id)
            }
        }
        for item in request.items {
            for phrase in item.splitLabels {
                var label = Self.tokens(phrase)
                if label.first == "the" { label.removeFirst() }
                if !label.isEmpty { labels[label, default: []].insert(item.id) }
            }
        }
    }

    @discardableResult
    private mutating func take(_ choices: String...) -> Bool {
        guard let next = words.first, choices.contains(next) else { return false }
        words.removeFirst()
        return true
    }

    private mutating func separator() -> Bool {
        if take(",") {
            take("and")
            return true
        }
        return take("and")
    }

    /// Prefer a complete name over its first word. Ties always need clarification.
    private mutating func match<ID>(_ lookup: [[String]: Set<ID>], ambiguity: String) throws -> ID? {
        let candidates = lookup.keys.filter { words.starts(with: $0) }
        guard let key = candidates.max(by: { $0.count < $1.count }) else { return nil }
        // “Soup and salad” could mean the combo or a list starting with “Soup”.
        let couldBeList = candidates.contains { $0.count < key.count && ["and", ","].contains(key[$0.count]) }
        guard !couldBeList, let matches = lookup[key], matches.count == 1, let id = matches.first else {
            throw Issue.clarify(ambiguity)
        }
        words = words.dropFirst(key.count)
        return id
    }

    private mutating func people(afterItem: Bool = false) throws -> Set<UUID> {
        let start = words
        let all = take("all")
        if !all { take("the") }
        if let count = words.first, words.dropFirst().starts(with: ["of", "us"]) {
            let cardinal = ["one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten"]
            let number = Int(count) ?? cardinal.firstIndex(of: count).map { $0 + 1 }
            guard number == everyone.count else {
                throw Issue.clarify("You selected \(everyone.count) people. Name who shares this part.")
            }
            words = words.dropFirst(3)
            return everyone
        }
        if all, words.starts(with: ["of", "us"]) {
            words = words.dropFirst(2)
            return everyone
        }
        words = start
        if let word = words.first, take("we", "everyone", "us") {
            guard names[[word]] == nil else { throw Issue.clarify("Use each person's full name.") }
            if word == "we" { take("all") }
            return everyone
        }
        var ids: Set<UUID> = []
        while true {
            guard let id = try match(names, ambiguity: "Which person do you mean? Use their full name.") else {
                throw Issue.unsupported
            }
            guard ids.insert(id).inserted else { throw Issue.clarify("List each person only once.") }
            let boundary = words
            guard separator() else { break }
            if afterItem && !names.keys.contains(where: { words.starts(with: $0) }) {
                words = boundary
                break
            }
        }
        return ids
    }

    private mutating func item() throws -> String? {
        let start = words
        let ambiguity = "Which items do you mean? Assign them individually."
        let definite = take("the")
        if let id = try match(labels, ambiguity: ambiguity) { return id }
        // Prefer a literal receipt label before treating “a” or “an” as an article.
        if !definite, take("a", "an"), let id = try match(labels, ambiguity: ambiguity) { return id }
        words = start
        return nil
    }

    /// An item may lead a clause ("the cab was for Alex and me").
    private mutating func leadingItem() throws -> String? {
        let start = words
        guard let id = try item() else { return nil }
        take("was", "were", "is", "are")
        take("only", "just")
        guard take("for") else { words = start; return nil }
        return id
    }

    private mutating func everyoneElse() -> Bool {
        guard words.starts(with: ["everyone", "else"]) || words.starts(with: ["everybody", "else"]) else { return false }
        words = words.dropFirst(2)
        return true
    }

    private mutating func takeRemainder() -> Bool {
        let phrases = [["the", "rest"], ["the", "remainder"], ["the", "balance"],
                       ["what's", "left"], ["what", "is", "left"]]
        guard let phrase = phrases.first(where: { words.starts(with: $0) }) else { return false }
        words = words.dropFirst(phrase.count)
        return true
    }

    /// "Put $19 on Maya's tab" assigns a share. "On Maya's card" could change who paid.
    private mutating func tabShare() throws -> (person: UUID, cents: Int64) {
        guard let amount = words.popFirst(), amount.hasPrefix("$"),
              let cents = try? ReceiptMoney.parseMinor(String(amount.dropFirst())),
              take("on"), let end = words.firstIndex(of: "tab") else { throw Issue.unsupported }
        var name = Array(words[..<end])
        if name == ["my"] {
            name = ["me"]
        } else {
            guard let last = name.popLast(), last.hasSuffix("'s") else { throw Issue.unsupported }
            name.append(String(last.dropLast(2)))
        }
        guard let matches = names[name], matches.count == 1, let person = matches.first else {
            throw Issue.clarify("Whose tab is it? Use the full name shown above.")
        }
        words = words[end...].dropFirst()
        return (person, cents)
    }

    private mutating func split(among eligible: Set<UUID>) throws -> Set<UUID> {
        let equally = take("equally", "evenly")
        if take("between", "among") {
            let ids = eligible != everyone && everyoneElse() ? eligible : try people()
            if !equally { take("equally", "evenly") }
            return ids
        }
        guard equally else { throw Issue.unsupported }
        return eligible
    }

    /// A spoken total is a cross-check, never a second charge or a change to the editor.
    private mutating func checkTotal() throws {
        guard let token = words.popFirst(),
              (try? ReceiptMoney.parseMinor(token.hasPrefix("$") ? String(token.dropFirst()) : token)) == request.totalMinor else {
            throw Issue.clarify("That total doesn’t match the expense. Check the amount above.")
        }
    }

    private mutating func parse() throws -> PurchaseInterpretation {
        if take("actually") { take(",") }
        take("please")
        if words.starts(with: ["make", "my", "share"]) { words.removeFirst() }
        if words.starts(with: ["my", "share"]) {
            words = words.dropFirst(2)
            take("is", "was")
            words = (["i", "take"] + Array(words))[...]
        }
        var fixed: [UUID: Int64] = [:]
        var items: [String: Set<UUID>] = [:]
        var rest: Set<UUID>?
        var confirmedPayment = false
        var previousFixed: [UUID: Int64] {
            if case .amounts(let old, _) = request.previous { return old }
            return [:]
        }
        repeat {
            if take("put") {
                let share = try tabShare()
                guard fixed[share.person] == nil else { throw Issue.clarify("Give one amount per person.") }
                fixed[share.person] = share.cents
                continue
            }
            if take("split") {
                if takeRemainder() || take("rest", "remainder") {
                    if fixed.isEmpty, items.isEmpty { fixed = previousFixed }
                    guard !fixed.isEmpty || !items.isEmpty else { throw Issue.clarify("Which amounts should stay fixed?") }
                } else {
                    guard items.isEmpty, fixed.isEmpty else { throw Issue.unsupported }
                    if take("the") {
                        guard take("bill", "total") else { throw Issue.unsupported }
                    } else { take("it", "this") }
                }
                rest = try split(among: everyone.subtracting(fixed.keys))
                break
            }
            if let id = try leadingItem() {
                guard items[id] == nil else { throw Issue.clarify("Who shared that item? List them together.") }
                items[id] = try people(afterItem: true)
                continue
            }
            if !fixed.isEmpty, everyoneElse() {
                take("will")
                guard take("split", "splits", "share", "shares", "cover", "covers"),
                      takeRemainder() else { throw Issue.unsupported }
                take("evenly", "equally")
                rest = everyone.subtracting(fixed.keys)
                break
            }
            let ids = try people()
            if take("paid", "fronted") {
                guard !confirmedPayment, let payer = request.payerID, ids == [payer] else {
                    throw Issue.clarify(request.payerGuidance)
                }
                confirmedPayment = true
                if take("the") {
                    take("whole", "entire")
                    guard take("bill", "fare", "check", "total", "tab") else { throw Issue.clarify(request.payerGuidance) }
                } else if let token = words.first, token.hasPrefix("$") || token.first?.isNumber == true {
                    try checkTotal()
                }
                continue
            }
            take("will", "should")
            if take("go") {
                guard take("halves") else { throw Issue.unsupported }
                guard ids.count == 2 else { throw Issue.clarify("Name exactly two people to go halves.") }
                if !words.isEmpty {
                    guard take("on"), takeRemainder() else { throw Issue.unsupported }
                    if items.isEmpty, fixed.isEmpty { fixed = previousFixed }
                    guard !fixed.isEmpty || !items.isEmpty else { throw Issue.clarify("Which shares should stay fixed?") }
                }
                rest = ids
                break
            }
            let each = take("each")
            let shared = take("share", "shared", "split")
            guard !shared || !each else { throw Issue.unsupported }
            if shared, ids.count == 1 {
                guard let id = try item(), take("with") else { throw Issue.clarify("Who else shared that item?") }
                // Match one partner. In “with Alex, and Maya and Jordan split …” Maya starts a new clause.
                guard let partner = try match(names, ambiguity: "Which person do you mean? Use their full name."),
                      !ids.contains(partner) else {
                    throw Issue.clarify("Name the other person who shared this item.")
                }
                guard items[id] == nil else { throw Issue.clarify("Who shared that item? List them together.") }
                items[id] = ids.union([partner])
                continue
            }
            let had = shared || take("had", "got", "ordered")
            let owes = !had && take("owe", "owes")
            var recipient: UUID?
            if !had {
                if owes {
                    recipient = try match(names, ambiguity: request.payerGuidance)
                    if let recipient {
                        guard request.payerID == recipient, !ids.contains(recipient) else {
                            throw Issue.clarify(request.payerGuidance)
                        }
                    }
                } else { take("cover", "covers", "pay", "pays", "take", "takes") }
            }
            if owes, !each, ids.count == 1, let payer = request.payerID, !ids.contains(payer),
               items.isEmpty, fixed.isEmpty {
                let start = words
                if take("the"), take("full", "whole", "entire") {
                    if !take("bill", "fare", "check", "total", "amount", "tab") { try checkTotal() }
                } else if words.starts(with: ["it", "all"]) {
                    words = words.dropFirst(2)
                } else if words.starts(with: ["all", "of", "it"]) {
                    words = words.dropFirst(3)
                } else {
                    words = start
                }
                if words.startIndex != start.startIndex, let debtor = ids.first {
                    guard words.isEmpty else { throw Issue.clarify("Check who owes the full amount.") }
                    return .amounts(fixed: [debtor: request.totalMinor], remainder: [])
                }
            }
            if takeRemainder() {
                if items.isEmpty, fixed.isEmpty { fixed = previousFixed }
                guard !each, !items.isEmpty || !fixed.isEmpty else { throw Issue.unsupported }
                if shared { take("evenly", "equally") }
                rest = ids
                break
            }
            if had, !each, var id = try item() {
                while true {
                    guard items[id] == nil else { throw Issue.clarify("Who shared that item? List them together.") }
                    items[id] = ids
                    // “and” may start a list or a new clause like “the parking was for Maya”.
                    let start = words
                    guard separator(), let next = try item(),
                          !["is", "was", "were", "are", "for", "only", "just"].contains(words.first ?? "") else {
                        words = start
                        break
                    }
                    id = next
                }
            } else {
                guard !shared, let token = words.popFirst() else { throw Issue.unsupported }
                let amount = token.hasPrefix("$") ? String(token.dropFirst()) : token
                guard let cents = try? ReceiptMoney.parseMinor(amount),
                      each || take("each") || ids.count == 1 else { throw Issue.unsupported }
                if !had, take("of") {
                    take("the")
                    try checkTotal()
                }
                if owes && take("to") {
                    guard recipient == nil, let payee = try match(names, ambiguity: request.payerGuidance),
                          payee == request.payerID, !ids.contains(payee) else { throw Issue.clarify(request.payerGuidance) }
                }
                if let payer = request.payerID, owes, fixed.isEmpty, ids == [payer] {
                    payerOwesOnlyShare = true
                }
                for person in ids {
                    guard fixed[person] == nil else { throw Issue.clarify("Give one amount per person.") }
                    fixed[person] = cents
                }
            }
        } while take(";") || separator()
        guard words.isEmpty else { throw Issue.unsupported }

        if !items.isEmpty {
            guard fixed.isEmpty else { throw Issue.clarify("Use either receipt items or dollar amounts for the whole split.") }
            let itemIDs = Set(request.items.map(\.id))
            if let rest {
                guard items.count < itemIDs.count else { throw Issue.clarify("Which items should count as the rest?") }
                for id in itemIDs.subtracting(items.keys) { items[id] = rest }
            } else if items.count < itemIDs.count, case .items(let previous) = request.previous {
                items.merge(previous) { changed, _ in changed }
            }
            guard itemIDs.count == request.items.count, Set(items.keys) == itemIDs,
                  items.values.allSatisfy({ !$0.isEmpty && $0.isSubset(of: everyone) }) else {
                throw Issue.clarify("Who had the remaining items? Assign each item to the current participants.")
            }
            return .items(items)
        }

        if payerOwesOnlyShare, fixed.count == 1, rest == nil {
            throw Issue.clarify(request.payerGuidance)
        }
        return try amounts(fixed, rest: rest)
    }

    private func amounts(_ changes: [UUID: Int64], rest: Set<UUID>?) throws -> PurchaseInterpretation {
        var fixed = changes
        var recipients = rest ?? []
        // Only incomplete follow-ups inherit shares from a prior proposal.
        if rest == nil, let other = request.otherPerson(for: changes) {
            recipients = [other]
        } else if rest == nil, changes.values.reduce(0, +) < request.totalMinor,
                  case .amounts(let previous, let remainder) = request.previous {
            recipients = remainder.subtracting(changes.keys)
            fixed.merge(previous) { changed, _ in changed }
        }
        guard recipients.isDisjoint(with: fixed.keys), recipients.isSubset(of: everyone),
              everyone.isSuperset(of: fixed.keys) else {
            throw Issue.clarify("Name each participant once, either with an amount or for the rest.")
        }
        guard fixed.values.allSatisfy({ (0...ReceiptMoney.maximumMinor).contains($0) }) else {
            throw Issue.clarify("Check each person’s amount.")
        }
        let remaining = request.totalMinor - fixed.values.reduce(0, +)
        if let issue = ReceiptMoney.splitIssue(remaining: remaining, hasRecipients: !recipients.isEmpty) {
            throw Issue.clarify(issue)
        }
        return .amounts(fixed: fixed, remainder: recipients)
    }
}
