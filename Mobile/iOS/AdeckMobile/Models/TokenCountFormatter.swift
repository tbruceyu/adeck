import Foundation

/// Canonical token abbreviation, exact number formatting, and model context-window
/// lookup aligned with macOS `AgentTokenUsage.abbreviate(_:)` and `AgentModelPricing`.
enum TokenCountFormatter {
    private static let exactFormatter: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    /// Mirrors macOS `AgentTokenUsage.abbreviate(_:)` exactly:
    /// - `< 1,000`: exact integer (`842`)
    /// - `1,000..<10,000`: 1 decimal with `.0` stripped (`1.2k`, `2k`, `9.8k`)
    /// - `10,000..<1,000,000`: rounded integer (`128k`, `200k`)
    /// - `1,000,000..<10,000,000`: 1 decimal with `.0` stripped (`1.5M`, `2M`)
    /// - `10,000,000..<1,000,000,000`: rounded integer (`37M`)
    /// - `>= 1,000,000,000`: `B` suffix with the same `< 10` / `>= 10` rule
    static func abbreviate(_ value: UInt64) -> String {
        if value < 1_000 {
            return String(value)
        }
        if value < 1_000_000 {
            let scaled = Double(value) / 1_000.0
            return scaled >= 10
                ? String(format: "%.0fk", scaled)
                : String(format: "%.1fk", scaled).replacingOccurrences(of: ".0k", with: "k")
        }
        if value < 1_000_000_000 {
            let scaled = Double(value) / 1_000_000.0
            return scaled >= 10
                ? String(format: "%.0fM", scaled)
                : String(format: "%.1fM", scaled).replacingOccurrences(of: ".0M", with: "M")
        }
        let scaled = Double(value) / 1_000_000_000.0
        return scaled >= 10
            ? String(format: "%.0fB", scaled)
            : String(format: "%.1fB", scaled).replacingOccurrences(of: ".0B", with: "B")
    }

    static func exact(_ value: UInt64) -> String {
        exactFormatter.string(from: NSNumber(value: value)) ?? String(value)
    }

    /// Parses explicit `[1m]` / `[200k]` context window qualifiers inside model IDs.
    static func explicitContextWindowQualifier(in rawModel: String?) -> UInt64? {
        guard let rawModel, !rawModel.isEmpty else { return nil }
        let lower = rawModel.lowercased()
        guard let open = lower.range(of: "["),
              let close = lower[open.upperBound...].range(of: "]") else {
            return nil
        }
        let token = String(lower[open.upperBound..<close.lowerBound]).trimmingCharacters(in: .whitespaces)
        guard token.count >= 2, let unit = token.last, unit == "m" || unit == "k" else {
            return nil
        }
        guard let numeric = Double(token.dropLast()), numeric > 0 else {
            return nil
        }
        let multiplier: Double = unit == "m" ? 1_000_000.0 : 1_000.0
        return UInt64((numeric * multiplier).rounded())
    }

    /// Canonical context window fallback matching macOS `AgentModelPricing.contextWindowLimit`.
    static func contextWindowLimit(for rawModel: String?) -> UInt64? {
        guard let rawModel else { return nil }
        if let explicit = explicitContextWindowQualifier(in: rawModel) {
            return explicit
        }

        let normalized = rawModel
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .split(separator: "/")
            .last
            .map(String.init) ?? ""
        guard !normalized.isEmpty else { return nil }

        if normalized.contains("gpt-5") || normalized.contains("gpt5")
            || normalized.contains("gpt-6") || normalized.contains("gpt6") {
            return 272_000
        }
        if normalized.contains("gemini")
            || normalized.contains("neon")
            || normalized.contains("carbon")
            || normalized.contains("helium")
            || normalized.contains("hydrogen") {
            return 1_000_000
        }
        if normalized.contains("claude")
            || normalized.contains("opus")
            || normalized.contains("sonnet")
            || normalized.contains("haiku") {
            return 200_000
        }
        if normalized.contains("gpt-4.1") || normalized.contains("gpt-4-1") {
            return 1_047_576
        }
        if normalized.contains("o4-mini") || normalized.contains("o3") {
            return 200_000
        }
        if normalized.contains("gpt-4o") || normalized.contains("gpt-4") {
            return 128_000
        }
        if normalized.contains("deepseek") || normalized.contains("qwen") {
            return 128_000
        }
        if normalized.contains("kimi") || normalized.contains("grok") {
            return 256_000
        }
        return nil
    }
}

/// Formats a remote Agent session into a clean, shareable Markdown transcript.
enum AgentConversationMarkdownExporter {
    static func export(
        agent: RemoteAgent,
        detail: RemoteAgentExecutionDetail?,
        usage: RemoteAgentTokenUsage?,
        workingDirectory: String?
    ) -> String {
        var lines: [String] = []
        let cleanTitle = agent.title.trimmingCharacters(in: .whitespacesAndNewlines)
        lines.append("# \(cleanTitle.isEmpty ? agent.display_name : cleanTitle)")
        lines.append("")

        var metadata: [String] = []
        metadata.append("- **Agent**: \(agent.display_name)")
        if let model = usage?.model ?? agent.model, !model.isEmpty {
            metadata.append("- **Model**: `\(model)`")
        }
        if let cwd = workingDirectory ?? agent.cwd, !cwd.isEmpty {
            metadata.append("- **Workspace**: `\(cwd)`")
        }
        let sessionID = agent.resumableSessionID ?? agent.session_id
        if !sessionID.isEmpty {
            metadata.append("- **Session ID**: `\(sessionID)`")
        }
        if let usage, usage.hasData {
            if let pct = usage.contextUsagePercent(fallbackModel: agent.model),
               let limit = usage.resolvedContextWindowLimit(fallbackModel: agent.model) {
                metadata.append(
                    "- **Context**: \(pct)% (\(TokenCountFormatter.abbreviate(usage.effectiveContextTokens)) / \(TokenCountFormatter.abbreviate(limit)))"
                )
            }
            metadata.append(
                "- **Tokens**: \(TokenCountFormatter.abbreviate(usage.total_tokens)) (\(TokenCountFormatter.abbreviate(usage.input_tokens)) in / \(TokenCountFormatter.abbreviate(usage.output_tokens)) out)"
            )
        }
        lines.append(contentsOf: metadata)
        lines.append("")
        lines.append("---")
        lines.append("")

        let turns = detail?.turns ?? []
        if turns.isEmpty {
            if let prompt = agent.last_user_prompt?.trimmingCharacters(in: .whitespacesAndNewlines),
               !prompt.isEmpty {
                lines.append("## User")
                lines.append("")
                lines.append(prompt)
                lines.append("")
            }
            if let reply = agent.last_assistant_message?.trimmingCharacters(in: .whitespacesAndNewlines),
               !reply.isEmpty {
                lines.append("## Assistant")
                lines.append("")
                lines.append(reply)
                lines.append("")
            }
        } else {
            for (index, turn) in turns.enumerated() {
                let prompt = (turn.prompt ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !prompt.isEmpty {
                    lines.append("## User (\(index + 1))")
                    lines.append("")
                    lines.append(prompt)
                    lines.append("")
                }

                let responseBlocks = turn.responses
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                if !responseBlocks.isEmpty {
                    lines.append("## Assistant")
                    lines.append("")
                    lines.append(responseBlocks.joined(separator: "\n\n"))
                    lines.append("")
                }

                if !turn.diffs.isEmpty {
                    let paths = turn.diffs.map(\.file_path).joined(separator: ", ")
                    lines.append("> Edited files: \(paths)")
                    lines.append("")
                }
            }
        }

        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
    }
}
