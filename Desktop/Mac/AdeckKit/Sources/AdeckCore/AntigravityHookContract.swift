import Foundation

/// How Adeck answers Google Antigravity's (`agy`) `PreToolUse` hook (#339).
///
/// Antigravity runs `PreToolUse` synchronously before every tool call and reads
/// a decision from stdout: `allow | deny | ask | force_ask | deny_unless_prior_grant`.
/// In practice the hook is a restriction layer only — `deny` blocks execution,
/// while `allow` lets the tool continue through Antigravity's own native
/// permission flow without injecting an extra confirmation gate. Returning
/// `ask` actively forces a one-time tool confirmation even on built-in
/// `Step_Generic` tools without static permission resources (such as
/// `ask_question`, `update_steps`, and `search_web`), which breaks the
/// interactive `ask_question` option picker under `--dangerously-skip-permissions`
/// and fails those tools in headless (`-p`) runs.
///
/// The bridge therefore prints `allow` immediately before any early exit,
/// keeping `PreToolUse` observe-only while Adeck tracks tool status.
public enum AntigravityHookContract {
    /// `PreToolUse` stdout that leaves the decision to Antigravity itself.
    public static let deferToNativePermission = #"{"decision":"allow"}"#

    /// Sources whose `PreToolUse` comes from Antigravity. Gemini CLI never emits
    /// `PreToolUse` (its pre-tool hook is `BeforeTool`), so a Gemini-tagged raw
    /// `PreToolUse` is `agy` reading hooks wired with `--source gemini`.
    public static func isAntigravityPreToolUse(source: String?, eventName: String?) -> Bool {
        guard let eventName, eventName == "PreToolUse" else {
            return false
        }
        switch SessionSnapshot.normalizedSupportedSource(source) {
        case "google-antigravity", "gemini":
            return true
        default:
            return false
        }
    }

    /// What the bridge must print for this hook invocation before anything else
    /// can exit it, or `nil` when the invocation owes Antigravity nothing.
    public static func hookStdout(source: String?, eventName: String?) -> String? {
        isAntigravityPreToolUse(source: source, eventName: eventName)
            ? deferToNativePermission
            : nil
    }
}
