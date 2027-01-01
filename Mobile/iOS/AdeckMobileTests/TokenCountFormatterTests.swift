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
        // Legacy 4-field payload from older daemons still decodes cleanly.
        let legacyJSON = """
        {
          "input_tokens": 50000,
          "output_tokens": 4000,
          "total_tokens": 54000,
          "model": "claude-sonnet-4-6"
        }
        """
        let legacy = try JSONDecoder().decode(RemoteAgentTokenUsage.self, from: Data(legacyJSON.utf8))
        #expect(legacy.total_tokens == 54_000)
        #expect(legacy.effectiveContextTokens == 50_000)
        #expect(legacy.contextUsagePercent() == 25)
        #expect(legacy.cacheHitPercent == nil)

        // Extended payload prefers last_turn_input_tokens for context occupancy.
        let extendedJSON = """
        {
          "input_tokens": 36315200,
          "output_tokens": 412408,
          "total_tokens": 36727608,
          "cached_input_tokens": 30500000,
          "last_turn_input_tokens": 128000,
          "last_turn_cached_input_tokens": 102400,
          "context_window": 200000,
          "call_count": 14,
          "reports_cache": true,
          "model": "claude-sonnet-4-6"
        }
        """
        let extended = try JSONDecoder().decode(RemoteAgentTokenUsage.self, from: Data(extendedJSON.utf8))
        #expect(extended.effectiveContextTokens == 128_000)
        #expect(extended.isLiveSingleTurnContext)
        #expect(extended.contextUsagePercent() == 64)
        #expect(extended.cacheHitPercent == 80)
        #expect(TokenCountFormatter.abbreviate(extended.total_tokens) == "37M")
    }
}
