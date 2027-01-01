import Foundation

/// Estimated API list-price rates in USD per 1,000,000 tokens.
struct ModelTokenPricing: Equatable, Sendable {
    let inputPerMillion: Double
    let outputPerMillion: Double
    let cacheReadPerMillion: Double
    let cacheWritePerMillion: Double

    func estimateCost(
        inputTokens: UInt64,
        outputTokens: UInt64,
        cacheReadTokens: UInt64 = 0,
        cacheWriteTokens: UInt64 = 0
    ) -> Double {
        let cachedTotal = cacheReadTokens + cacheWriteTokens
        let uncachedInput = inputTokens >= cachedTotal ? inputTokens - cachedTotal : 0
        let million = 1_000_000.0
        return (Double(uncachedInput) * inputPerMillion
            + Double(cacheReadTokens) * cacheReadPerMillion
            + Double(cacheWriteTokens) * cacheWritePerMillion
            + Double(outputTokens) * outputPerMillion) / million
    }
}

/// Estimates USD API cost from model identifiers across Claude, OpenAI/Codex,
/// Gemini, Cursor, DeepSeek, Qwen, Kimi, and Grok families.
enum AgentModelPricing {
    /// Returns list-price rates for a model identifier, or `nil` when unknown.
    static func pricing(for rawModel: String?) -> ModelTokenPricing? {
        guard let rawModel else { return nil }
        let normalized = normalize(rawModel)
        guard !normalized.isEmpty else { return nil }

        // OpenAI / Codex GPT-5 family (check before Claude so hybrid aliases
        // like `claude-gpt-5-6-sol` or `ferry-gpt-5-6-sol-max` match GPT-5).
        if normalized.contains("gpt-5") || normalized.contains("gpt5") {
            if normalized.contains("nano") {
                return ModelTokenPricing(
                    inputPerMillion: 0.05,
                    outputPerMillion: 0.40,
                    cacheReadPerMillion: 0.005,
                    cacheWritePerMillion: 0.05
                )
            }
            if normalized.contains("mini") {
                return ModelTokenPricing(
                    inputPerMillion: 0.25,
                    outputPerMillion: 2.00,
                    cacheReadPerMillion: 0.025,
                    cacheWritePerMillion: 0.25
                )
            }
            if normalized.contains("pro") {
                return ModelTokenPricing(
                    inputPerMillion: 15.0,
                    outputPerMillion: 120.0,
                    cacheReadPerMillion: 1.50,
                    cacheWritePerMillion: 15.0
                )
            }
            return ModelTokenPricing(
                inputPerMillion: 1.25,
                outputPerMillion: 10.0,
                cacheReadPerMillion: 0.125,
                cacheWritePerMillion: 1.25
            )
        }

        // Anthropic Claude family
        if normalized.contains("opus") {
            if normalized.contains("opus-4-0") || normalized.contains("opus-4-1")
                || normalized.contains("opus-4.0") || normalized.contains("opus-4.1")
                || normalized == "claude-opus-4" || normalized == "opus-4" {
                return ModelTokenPricing(
                    inputPerMillion: 15.0,
                    outputPerMillion: 75.0,
                    cacheReadPerMillion: 1.50,
                    cacheWritePerMillion: 18.75
                )
            }
            // Claude Opus 4.5 / 4.6+ standard pricing
            return ModelTokenPricing(
                inputPerMillion: 5.0,
                outputPerMillion: 25.0,
                cacheReadPerMillion: 0.50,
                cacheWritePerMillion: 6.25
            )
        }
        if normalized.contains("sonnet") {
            return ModelTokenPricing(
                inputPerMillion: 3.0,
                outputPerMillion: 15.0,
                cacheReadPerMillion: 0.30,
                cacheWritePerMillion: 3.75
            )
        }
        if normalized.contains("haiku") {
            if normalized.contains("3-5") || normalized.contains("3.5") {
                return ModelTokenPricing(
                    inputPerMillion: 0.80,
                    outputPerMillion: 4.0,
                    cacheReadPerMillion: 0.08,
                    cacheWritePerMillion: 1.00
                )
            }
            return ModelTokenPricing(
                inputPerMillion: 1.0,
                outputPerMillion: 5.0,
                cacheReadPerMillion: 0.10,
                cacheWritePerMillion: 1.25
            )
        }

        // OpenAI o-series & GPT-4 family
        if normalized.contains("o4-mini") || normalized.contains("o3-mini") {
            return ModelTokenPricing(
                inputPerMillion: 1.10,
                outputPerMillion: 4.40,
                cacheReadPerMillion: 0.275,
                cacheWritePerMillion: 1.10
            )
        }
        if normalized.contains("o3") {
            return ModelTokenPricing(
                inputPerMillion: 2.0,
                outputPerMillion: 8.0,
                cacheReadPerMillion: 0.50,
                cacheWritePerMillion: 2.0
            )
        }
        if normalized.contains("gpt-4.1-mini") || normalized.contains("gpt-4-1-mini") {
            return ModelTokenPricing(
                inputPerMillion: 0.40,
                outputPerMillion: 1.60,
                cacheReadPerMillion: 0.10,
                cacheWritePerMillion: 0.40
            )
        }
        if normalized.contains("gpt-4.1") || normalized.contains("gpt-4-1") {
            return ModelTokenPricing(
                inputPerMillion: 2.0,
                outputPerMillion: 8.0,
                cacheReadPerMillion: 0.50,
                cacheWritePerMillion: 2.0
            )
        }
        if normalized.contains("gpt-4o-mini") {
            return ModelTokenPricing(
                inputPerMillion: 0.15,
                outputPerMillion: 0.60,
                cacheReadPerMillion: 0.075,
                cacheWritePerMillion: 0.15
            )
        }
        if normalized.contains("gpt-4o") {
            return ModelTokenPricing(
                inputPerMillion: 2.50,
                outputPerMillion: 10.0,
                cacheReadPerMillion: 1.25,
                cacheWritePerMillion: 2.50
            )
        }

        // Google Gemini family
        if normalized.contains("gemini") {
            if normalized.contains("flash-lite") || normalized.contains("2.0-flash") || normalized.contains("2-0-flash") {
                return ModelTokenPricing(
                    inputPerMillion: 0.10,
                    outputPerMillion: 0.40,
                    cacheReadPerMillion: 0.025,
                    cacheWritePerMillion: 0.10
                )
            }
            if normalized.contains("flash") {
                return ModelTokenPricing(
                    inputPerMillion: 0.30,
                    outputPerMillion: 2.50,
                    cacheReadPerMillion: 0.075,
                    cacheWritePerMillion: 0.30
                )
            }
            // Gemini 2.5 Pro / Gemini 3 / Gemini 4 tier
            return ModelTokenPricing(
                inputPerMillion: 1.25,
                outputPerMillion: 10.0,
                cacheReadPerMillion: 0.3125,
                cacheWritePerMillion: 1.25
            )
        }

        // DeepSeek family
        if normalized.contains("deepseek") {
            if normalized.contains("r1") || normalized.contains("reasoner") {
                return ModelTokenPricing(
                    inputPerMillion: 0.55,
                    outputPerMillion: 2.19,
                    cacheReadPerMillion: 0.14,
                    cacheWritePerMillion: 0.55
                )
            }
            return ModelTokenPricing(
                inputPerMillion: 0.27,
                outputPerMillion: 1.10,
                cacheReadPerMillion: 0.07,
                cacheWritePerMillion: 0.27
            )
        }

        // Qwen / Kimi / Grok
        if normalized.contains("qwen") {
            return ModelTokenPricing(
                inputPerMillion: 0.30,
                outputPerMillion: 1.20,
                cacheReadPerMillion: 0.075,
                cacheWritePerMillion: 0.30
            )
        }
        if normalized.contains("kimi") {
            return ModelTokenPricing(
                inputPerMillion: 0.60,
                outputPerMillion: 2.50,
                cacheReadPerMillion: 0.15,
                cacheWritePerMillion: 0.60
            )
        }
        if normalized.contains("grok") {
            return ModelTokenPricing(
                inputPerMillion: 3.0,
                outputPerMillion: 15.0,
                cacheReadPerMillion: 0.75,
                cacheWritePerMillion: 3.0
            )
        }

        return nil
    }

    static func estimateCost(
        model: String?,
        inputTokens: UInt64,
        outputTokens: UInt64,
        cacheReadTokens: UInt64 = 0,
        cacheWriteTokens: UInt64 = 0
    ) -> Double? {
        guard let rate = pricing(for: model) else { return nil }
        return rate.estimateCost(
            inputTokens: inputTokens,
            outputTokens: outputTokens,
            cacheReadTokens: cacheReadTokens,
            cacheWriteTokens: cacheWriteTokens
        )
    }

    static func formatUSD(_ amount: Double) -> String {
        if amount <= 0 { return "$0.00" }
        if amount < 0.01 { return String(format: "$%.4f", amount) }
        if amount < 100 { return String(format: "$%.2f", amount) }
        return String(format: "$%.1f", amount)
    }

    /// Extracts an explicit context window qualifier from a model ID or display
    /// name — such as `claude-opus-4-6[1m]`, `claude-opus-4-8[context=300k,effort=high]`,
    /// `Gemini Neon 300K High`, or `GPT-5.6 Sol 1M High`.
    static func explicitContextWindowQualifier(in rawModel: String?) -> UInt64? {
        guard let rawModel else { return nil }
        let trimmed = rawModel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }

        // 1. Respect bracket qualifiers such as `[1m]`, `[200k]`, or
        // Cursor's `[context=300k,effort=high,fast=false]`.
        if let open = trimmed.firstIndex(of: "["),
           let close = trimmed[open...].firstIndex(of: "]") {
            let inside = String(trimmed[trimmed.index(after: open)..<close])
            let segments = inside.split(separator: ",").map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            for segment in segments {
                let candidate: String
                if segment.hasPrefix("context=") {
                    candidate = String(segment.dropFirst("context=".count))
                } else if !segment.contains("=") {
                    candidate = segment
                } else {
                    continue
                }
                if let parsed = parseWindowTokenCount(candidate) {
                    return parsed
                }
            }
        }

        // 2. Respect standalone human-readable window tokens in display names
        // (e.g. `Gemini Neon 300K High`, `GPT-5.6 Sol 1M High`, `Amazon Ergo 300K Medium`).
        let tokens = trimmed.components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".")).inverted)
        for token in tokens where !token.isEmpty {
            if let parsed = parseWindowTokenCount(token) {
                return parsed
            }
        }

        return nil
    }

    private static func parseWindowTokenCount(_ token: String) -> UInt64? {
        guard token.count >= 2 else { return nil }
        let unit = token.last
        guard unit == "k" || unit == "m" else { return nil }
        let numberPart = String(token.dropLast())
        guard let num = Double(numberPart), num > 0 else { return nil }
        let multiplier = unit == "m" ? 1_000_000.0 : 1_000.0
        let count = UInt64((num * multiplier).rounded())
        guard count >= 16_000, count <= 10_000_000 else { return nil }
        return count
    }

    /// Returns the known context window limit (in tokens) for a model identifier,
    /// or `nil` when unknown. Callers should prefer explicit provider-reported
    /// window sizes (such as Cursor `store.db`, Codex `model_context_window`, or
    /// Claude `modelUsage.contextWindow`) and fall back to this canonical table.
    static func contextWindowLimit(for rawModel: String?) -> UInt64? {
        guard let rawModel else { return nil }
        if let explicit = explicitContextWindowQualifier(in: rawModel) {
            return explicit
        }

        let normalized = normalize(rawModel)
        guard !normalized.isEmpty else { return nil }

        // OpenAI / Codex GPT-5 & GPT-6 family (check before Claude for hybrid gateway aliases).
        if normalized.contains("gpt-5") || normalized.contains("gpt5")
            || normalized.contains("gpt-6") || normalized.contains("gpt6") {
            return 272_000
        }

        // Google Gemini & Antigravity Gemini families (1M context window).
        if normalized.contains("gemini")
            || normalized.contains("neon")
            || normalized.contains("carbon")
            || normalized.contains("helium")
            || normalized.contains("hydrogen") {
            return 1_000_000
        }

        // Anthropic Claude family (standard 200k window unless `[1m]` was specified above).
        if normalized.contains("claude")
            || normalized.contains("opus")
            || normalized.contains("sonnet")
            || normalized.contains("haiku") {
            return 200_000
        }

        // OpenAI o-series & GPT-4 family
        if normalized.contains("gpt-4.1") || normalized.contains("gpt-4-1") {
            return 1_047_576
        }
        if normalized.contains("o4-mini") || normalized.contains("o3") {
            return 200_000
        }
        if normalized.contains("gpt-4o") || normalized.contains("gpt-4") {
            return 128_000
        }

        // DeepSeek / Qwen / Kimi / Grok
        if normalized.contains("deepseek") || normalized.contains("qwen") {
            return 128_000
        }
        if normalized.contains("kimi") || normalized.contains("grok") {
            return 256_000
        }

        return nil
    }

    static func normalize(_ rawModel: String) -> String {
        var s = rawModel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let bracket = s.firstIndex(of: "[") {
            s = String(s[..<bracket])
        }
        if let slash = s.lastIndex(of: "/") {
            s = String(s[s.index(after: slash)...])
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
