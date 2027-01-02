import Foundation
import Testing
@testable import Adeck

struct TokenCountFormatterTests {
    @Test func abbreviateMatchesMacOSAgentTokenUsageRules() {
        #expect(TokenCountFormatter.abbreviate(0) == "0")
        #expect(TokenCountFormatter.abbreviate(842) == "842")
        #expect(TokenCountFormatter.abbreviate(1_000) == "1k")
        #expect(TokenCountFormatter.abbreviate(1_240) == "1.2k")
        #expect(TokenCountFormatter.abbreviate(9_800) == "9.8k")
        #expect(TokenCountFormatter.abbreviate(10_000) == "10k")
        #expect(TokenCountFormatter.abbreviate(128_430) == "128k")
        #expect(TokenCountFormatter.abbreviate(1_000_000) == "1M")
        #expect(TokenCountFormatter.abbreviate(1_540_000) == "1.5M")
        #expect(TokenCountFormatter.abbreviate(36_727_608) == "37M")
        #expect(TokenCountFormatter.abbreviate(1_200_000_000) == "1.2B")
        #expect(TokenCountFormatter.abbreviate(12_400_000_000) == "12B")
    }

    @Test func contextWindowLookupMatchesMacOSPricingTable() {
        #expect(TokenCountFormatter.contextWindowLimit(for: "claude-sonnet-4-6") == 200_000)
        #expect(TokenCountFormatter.contextWindowLimit(for: "claude-opus-4-6[1m]") == 1_000_000)
        #expect(TokenCountFormatter.contextWindowLimit(for: "gemini-4-neon-xhigh") == 1_000_000)
        #expect(TokenCountFormatter.contextWindowLimit(for: "gpt-5.4") == 272_000)
        #expect(TokenCountFormatter.contextWindowLimit(for: "gpt-4o") == 128_000)
        #expect(TokenCountFormatter.contextWindowLimit(for: "unknown-custom-model") == nil)
    }

    @Test func tokenUsageDecodesLegacyAndExtendedPayloads() throws {
        // Legacy 4-field payload from older daemons (cumulative multi-turn input only)
        // must never be misrepresented as live single-turn context-window occupancy.
        let legacyJSON = """
        {
          "input_tokens": 66000000,
          "output_tokens": 355000,
          "total_tokens": 66355000,
          "model": "gemini-4-neon-xhigh"
        }
        """
        let legacy = try JSONDecoder().decode(RemoteAgentTokenUsage.self, from: Data(legacyJSON.utf8))
        #expect(legacy.hasData)
        #expect(legacy.total_tokens == 66_355_000)
        #expect(!legacy.hasContextOccupancy)
        #expect(!legacy.isLiveSingleTurnContext)
        #expect(legacy.effectiveContextTokens == 0)
        #expect(legacy.contextUsageFraction() == nil)
        #expect(legacy.contextUsagePercent() == nil)
        #expect(legacy.resolvedContextWindowLimit() == 1_000_000)
        #expect(legacy.cacheHitPercent == nil)

        // Extended payload prefers last_turn_input_tokens for context occupancy.
        let extendedJSON = """
        {
          "input_tokens": 75517028,
          "output_tokens": 425118,
          "total_tokens": 75942146,
          "cached_input_tokens": 74071354,
          "last_turn_input_tokens": 502721,
          "last_turn_cached_input_tokens": 497311,
          "context_window": 1000000,
          "call_count": 259,
          "reports_cache": true,
          "model": "gemini-4-neon-xhigh"
        }
        """
        let extended = try JSONDecoder().decode(RemoteAgentTokenUsage.self, from: Data(extendedJSON.utf8))
        #expect(extended.hasContextOccupancy)
        #expect(extended.effectiveContextTokens == 502_721)
        #expect(extended.isLiveSingleTurnContext)
        #expect(extended.contextUsagePercent() == 50)
        #expect(extended.cacheHitPercent == 99)
        #expect(TokenCountFormatter.abbreviate(extended.total_tokens) == "76M")
    }

    @Test func imageAnnotatorLayoutPreservesNoteInputRoomAcrossKeyboardHeights() {
        // Idle iPhone sheet: tool picker visible, spacious canvas and notes area.
        #expect(MobileImageAnnotatorLayout.showsToolPicker(availableHeight: 720, isEditingNote: false))
        let idleCanvas = MobileImageAnnotatorLayout.canvasHeight(availableHeight: 720, isEditingNote: false)
        #expect(idleCanvas >= 300)
        #expect(720 - MobileImageAnnotatorLayout.pickerHeightEstimate - idleCanvas >= MobileImageAnnotatorLayout.minNotesHeightIdle)

        // Standard iPhone with CJK keyboard open (~350pt remaining): hides tool picker
        // and shrinks canvas so the note input never gets squished or clipped.
        #expect(!MobileImageAnnotatorLayout.showsToolPicker(availableHeight: 350, isEditingNote: true))
        let editingCanvas = MobileImageAnnotatorLayout.canvasHeight(availableHeight: 350, isEditingNote: true)
        #expect(editingCanvas > 100 && editingCanvas <= 200)
        #expect(350 - editingCanvas - 1 >= MobileImageAnnotatorLayout.minNotesHeightEditing)

        // Compact iPhone SE with tall keyboard (~220pt remaining): still guarantees >= 140pt for notes.
        let compactCanvas = MobileImageAnnotatorLayout.canvasHeight(availableHeight: 220, isEditingNote: true)
        #expect(220 - compactCanvas - 1 >= MobileImageAnnotatorLayout.minNotesHeightEditing)

        // Extreme short viewport (~140pt): collapses canvas entirely rather than clipping the input.
        #expect(MobileImageAnnotatorLayout.canvasHeight(availableHeight: 140, isEditingNote: true) == 0)

        // Large Pro Max / iPad viewport while editing (~420pt): keeps picker and >= 140pt notes area.
        #expect(MobileImageAnnotatorLayout.showsToolPicker(availableHeight: 420, isEditingNote: true))
        let largeCanvas = MobileImageAnnotatorLayout.canvasHeight(availableHeight: 420, isEditingNote: true)
        #expect(420 - MobileImageAnnotatorLayout.pickerHeightEstimate - largeCanvas - 1 >= MobileImageAnnotatorLayout.minNotesHeightEditing)
    }
}
