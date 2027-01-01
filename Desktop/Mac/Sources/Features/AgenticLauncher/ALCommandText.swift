import Foundation

/// Remove paste framing at command boundaries, not shell syntax inside a command.
enum ALCommandText {
    static func normalized(_ command: String) -> String {
        var result = command.trimmingCharacters(in: .whitespacesAndNewlines)
        var openingCount = 0
        var closingCount = 0
        let openingMarkers = ["\u{1B}[200~", "[200~"]
        let closingMarkers = ["\u{1B}[201~", "[201~"]
        while let marker = openingMarkers.first(where: { result.hasPrefix($0) }) {
            result.removeFirst(marker.count)
            result = result.trimmingCharacters(in: .whitespacesAndNewlines)
            openingCount += 1
        }
        while let marker = closingMarkers.first(where: {
            result.hasSuffix($0) && (openingCount > 0 || $0.hasPrefix("\u{1B}"))
        }) {
            result.removeLast(marker.count)
            result = result.trimmingCharacters(in: .whitespacesAndNewlines)
            closingCount += 1
        }
        // When zsh consumes `\x1B[201` of `\x1B[201~` as an unbound prefix, only
        // the trailing `~` remains. Strip at most one trailing `~` per unmatched
        // opening marker so legitimate trailing tildes like `cd ~` stay intact.
        var unmatchedOpenings = max(0, openingCount - closingCount)
        while unmatchedOpenings > 0 && result.hasSuffix("~") {
            result.removeLast()
            result = result.trimmingCharacters(in: .whitespacesAndNewlines)
            unmatchedOpenings -= 1
        }
        return result
    }
}
