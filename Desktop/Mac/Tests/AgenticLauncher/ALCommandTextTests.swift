import Testing
@testable import Adeck

@Suite
struct ALCommandTextTests {
    @Test(arguments: [
        "\u{1B}[200~echo hello\u{1B}[201~",
        "[200~echo hello[201~",
        "[200~echo hello~",
        "[200~[200~echo hello~~",
        " [200~ [200~echo hello[201~ [201~ ",
        "[200~echo hello",
        "echo hello\u{1B}[201~",
    ])
    func pasteFramingIsRemovedAtCommandBoundaries(command: String) {
        let normalized = ALCommandText.normalized(command)
        #expect(normalized == "echo hello")
        #expect(ALCommandText.normalized(normalized) == normalized)
    }

    @Test(arguments: [
        "cd ~/project",
        "echo ~",
        "echo [value]",
        "printf '%s' '[200~literal[201~'",
        "echo value[201~",
    ])
    func legitimateShellSyntaxIsPreserved(command: String) {
        #expect(ALCommandText.normalized(command) == command)
    }

    @Test(arguments: [
        "[200~cd ~~",
        "[200~cd ~[201~",
        "\u{1B}[200~cd ~\u{1B}[201~",
    ])
    func legitimateTrailingTildeInsidePasteFramingIsPreserved(command: String) {
        #expect(ALCommandText.normalized(command) == "cd ~")
    }

    @Test(arguments: [
        "\u{1B}[200~ \u{1B}[201~",
        "[200~ ~",
    ])
    func emptyPasteFrameDoesNotBecomeACommand(command: String) {
        #expect(ALCommandText.normalized(command).isEmpty)
    }
}
