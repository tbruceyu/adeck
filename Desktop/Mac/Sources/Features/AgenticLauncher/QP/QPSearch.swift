import Foundation

/// Isolated fuzzy matcher used by QuickPalette ranking.
/// Foundation-only; no third-party launcher types or identifiers.
enum QPSearch {
    enum Tier: Int, Sendable {
        case exact = 5
        case prefix = 4
        case wordStart = 3
        case substring = 2
        case subsequence = 1
    }

    struct Match: Sendable {
        let tier: Tier
        let score: Int
    }

    static func match(query: String, candidate: String) -> Match? {
        let q = fold(query)
        let c = fold(candidate)
        guard !q.isEmpty else { return Match(tier: .exact, score: 0) }

        if c == q { return Match(tier: .exact, score: 100_000) }
        if c.hasPrefix(q) { return Match(tier: .prefix, score: 90_000 - c.count) }

        if let range = c.range(of: q) {
            let atWord = isWordStart(c, range.lowerBound)
            return Match(
                tier: atWord ? .wordStart : .substring,
                score: (atWord ? 80_000 : 70_000) - c.count
            )
        }

        guard let sub = subsequenceScore(Array(q), c) else { return nil }
        return Match(tier: .subsequence, score: sub)
    }

    static func score(query: String, candidate: String) -> Int? {
        match(query: query, candidate: candidate)?.score
    }

    static func matches(_ query: String, _ candidates: String...) -> Bool {
        candidates.contains { match(query: query, candidate: $0) != nil }
    }

    /// Returns character offsets in `candidate` matched by `query` for UI
    /// highlighting (contiguous match preferred, falling back to subsequence).
    static func matchedCharacterOffsets(query: String, candidate: String) -> Set<Int> {
        let q = fold(query.trimmingCharacters(in: .whitespaces))
        guard !q.isEmpty, !candidate.isEmpty else { return [] }
        let chars = Array(candidate)
        let foldedChars = chars.map { fold(String($0)) }
        let qChars = Array(q)

        // 1. Contiguous substring match (works even when folding preserves 1:1 char count).
        let joined = foldedChars.joined()
        if joined.count == chars.count,
           let range = joined.range(of: q) {
            let start = joined.distance(from: joined.startIndex, to: range.lowerBound)
            let len = qChars.count
            return Set(start..<min(start + len, chars.count))
        }

        // 2. Ordered subsequence match.
        var offsets = Set<Int>()
        var qi = 0
        for (idx, fc) in foldedChars.enumerated() {
            guard qi < qChars.count else { break }
            if fc == String(qChars[qi]) {
                offsets.insert(idx)
                qi += 1
            }
        }
        return qi == qChars.count ? offsets : []
    }

    /// Search aliases for non-ASCII names. Chinese names produce spaced
    /// pinyin, compact pinyin, and initials (for example, 飞连 becomes
    /// "fei lian", "feilian", and "fl"). Callers can cache these forms.
    static func transliteratedAliases(_ value: String) -> [String] {
        guard value.unicodeScalars.contains(where: { !$0.isASCII }),
              let transformed = value.applyingTransform(.toLatin, reverse: false)
        else { return [] }

        let latin = fold(transformed)
        let words = latin.split { !$0.isLetter && !$0.isNumber }
        guard !words.isEmpty else { return [] }

        var aliases: [String] = []
        var seen: Set<String> = []
        func append(_ alias: String) {
            guard !alias.isEmpty, seen.insert(alias).inserted else { return }
            aliases.append(alias)
        }

        append(latin)
        append(words.joined())
        append(String(words.compactMap(\.first)))
        return aliases
    }

    static func fold(_ value: String) -> String {
        value.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
    }

    private static func isWordStart(_ value: String, _ index: String.Index) -> Bool {
        if index == value.startIndex { return true }
        let prev = value[value.index(before: index)]
        return !prev.isLetter && !prev.isNumber
    }

    private static func subsequenceScore(_ query: [Character], _ candidate: String) -> Int? {
        var qi = 0
        var last = -1
        var gaps = 0
        for (i, ch) in candidate.enumerated() {
            guard qi < query.count, ch == query[qi] else { continue }
            if last >= 0 { gaps += i - last - 1 }
            last = i
            qi += 1
            if qi == query.count {
                return 20_000 - gaps - candidate.count
            }
        }
        return nil
    }
}
