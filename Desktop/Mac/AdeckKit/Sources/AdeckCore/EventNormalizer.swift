import Foundation

public enum EventNormalizer {
    /// Normalize event names from various CLIs to internal PascalCase names.
    /// Keep synchronized with `AdeckDaemon/crates/adeck-daemon/src/hook_bridge.rs`
    /// (`normalize_event`) and `Resources/adeck-remote-hook.py` (`_normalize_event`).
    public static func normalize(_ name: String) -> String {
        switch name {
        // Cursor (camelCase)
        case "beforeSubmitPrompt":    return "UserPromptSubmit"
        case "beforeShellExecution":  return "PreToolUse"
        case "afterShellExecution":   return "PostToolUse"
        case "beforeReadFile":        return "PreToolUse"
        case "afterFileEdit":         return "PostToolUse"
        case "beforeMCPExecution":    return "PreToolUse"
        case "afterMCPExecution":     return "PostToolUse"
        case "afterAgentThought":     return "AgentThought"
        case "afterAgentResponse":    return "AfterAgentResponse"
        case "postToolUseFailure":    return "PostToolUseFailure"
        case "subagentStart":         return "SubagentStart"
        case "subagentStop":          return "SubagentStop"
        case "preCompact":            return "PreCompact"
        case "stop":                  return "Stop"
        // Gemini CLI (BeforeTool is observe-only PreToolUse; permission waits emit Notification(ToolPermission))
        case "BeforeTool":            return "PreToolUse"
        case "AfterTool":             return "PostToolUse"
        case "BeforeAgent":           return "UserPromptSubmit"
        case "AfterAgent":            return "Stop"
        case "PreCompress":           return "PreCompact"
        // GitHub Copilot CLI
        case "sessionStart":          return "SessionStart"
        case "sessionEnd":            return "SessionEnd"
        case "userPromptSubmitted":   return "UserPromptSubmit"
        case "preToolUse":            return "PreToolUse"
        case "postToolUse":           return "PostToolUse"
        case "agentStop":             return "Stop"
        case "errorOccurred":         return "Stop"
        // Kiro CLI (camelCase, agent-scoped)
        case "agentSpawn":            return "SessionStart"
        case "userPromptSubmit":      return "UserPromptSubmit"
        // Traecli / generic snake_case
        case "session_start":         return "SessionStart"
        case "session_end":           return "SessionEnd"
        case "user_prompt_submit":    return "UserPromptSubmit"
        case "pre_tool_use":          return "PreToolUse"
        case "post_tool_use":         return "PostToolUse"
        case "post_tool_use_failure": return "PostToolUseFailure"
        case "permission_request":    return "PermissionRequest"
        case "permission_denied":     return "PermissionDenied"
        case "subagent_start":        return "SubagentStart"
        case "subagent_stop":         return "SubagentStop"
        case "pre_compact":           return "PreCompact"
        case "post_compact":          return "PostCompact"
        case "notification":          return "Notification"
        case "elicitation":           return "Elicitation"
        case "elicitation_result":    return "ElicitationResult"
        case "task_completed":        return "TaskCompleted"
        case "teammate_idle":         return "TeammateIdle"
        case "post_invocation":       return "PostInvocation"
        // Hermes (Nous Research) — snake_case but diverged from Claude/Gemini (#226).
        // `subagent_stop` already maps to SubagentStop in the snake_case block above.
        case "pre_tool_call":         return "PreToolUse"
        case "post_tool_call":        return "PostToolUse"
        case "pre_llm_call":          return "UserPromptSubmit"
        case "post_llm_call":         return "Stop"
        case "on_session_start":      return "SessionStart"
        // Hermes fires this after every run_conversation call, not only when
        // the long-lived CLI exits. Process monitoring removes the final session.
        case "on_session_end":        return "Stop"
        case "on_session_reset":      return "SessionEnd"
        // Windsurf Cascade Hooks (snake_case)
        case "pre_user_prompt":       return "UserPromptSubmit"
        case "pre_read_code":         return "PreToolUse"
        case "post_read_code":        return "PostToolUse"
        case "pre_write_code":        return "PreToolUse"
        case "post_write_code":       return "PostToolUse"
        case "pre_run_command":       return "PreToolUse"
        case "post_run_command":      return "PostToolUse"
        case "pre_mcp_tool_use":      return "PreToolUse"
        case "post_mcp_tool_use":     return "PostToolUse"
        case "post_cascade_response": return "Stop"
        // Amp (Sourcegraph) plugin events & OpenCode native events
        case "session.start":         return "SessionStart"
        case "agent.start":           return "UserPromptSubmit"
        case "tool.call":             return "PreToolUse"
        case "tool.result":           return "PostToolUse"
        case "agent.end":             return "Stop"
        case "session.idle":          return "Stop"
        case "session.error":         return "Stop"
        case "session.busy":          return "SessionBusy"
        case "session.retry":         return "SessionBusy"
        // Claude Code error/abort stop hook
        case "StopFailure", "stop_failure": return "Stop"
        // Cline (VSCode extension)
        case "TaskStart":             return "SessionStart"
        case "TaskResume":            return "UserPromptSubmit"
        case "TaskComplete":          return "TaskRoundComplete"
        case "TaskCancel":            return "TaskRoundComplete"
        default:                      return name
        }
    }
}
