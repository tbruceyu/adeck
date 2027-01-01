// Adeck Amp plugin
// version: v1

/**
 * @fileoverview Adeck Integration Plugin for Sourcegraph Amp.
 *
 * Bridges a running Amp CLI session to Adeck by forwarding lifecycle events
 * over the user-scoped Unix domain socket that Adeck listens on.
 *
 * Installation:
 *   ~/.config/amp/plugins/adeck.ts (auto-discovered by Amp)
 */

import { execFileSync } from "node:child_process";
import { connect } from "node:net";
import { getuid } from "node:process";

const userId = typeof getuid === "function" ? getuid() : 0;
const SOCKET_PATH =
  process.env.ADECK_HOOK_SOCKET_PATH || `/tmp/adeck-hook-${userId}.sock`;

const ENV_KEYS = [
  "TERM_PROGRAM",
  "ITERM_SESSION_ID",
  "TERM_SESSION_ID",
  "TMUX",
  "TMUX_PANE",
  "KITTY_WINDOW_ID",
  "CMUX_SURFACE_ID",
  "CMUX_WORKSPACE_ID",
  "ZELLIJ",
  "ZELLIJ_PANE_ID",
  "ZELLIJ_SESSION_NAME",
  "WEZTERM_PANE",
  "SUPERSET_WORKSPACE_ID",
  "SUPERSET_PANE_ID",
  "SUPERSET_TERMINAL_ID",
  "__CFBundleIdentifier",
  "ADECK_SURFACE_ID",
  "ADECK_CWD",
  "ADECK_RUN_ID",
  "ADECK_PARENT_RUN_ID",
  "ADECK_ROOT_RUN_ID",
  "ADECK_DEFINITION_ID",
  "ADECK_RUN_ROLE",
  "ADECK_NOTIFICATION_POLICY",
] as const;

function collectEnv(): Record<string, string> {
  const env: Record<string, string> = {};
  for (const key of ENV_KEYS) {
    if (process.env[key]) env[key] = process.env[key]!;
  }
  return env;
}

function detectTty(): string | null {
  try {
    let pid = process.pid;
    for (let i = 0; i < 8; i++) {
      const out = execFileSync("ps", ["-o", "tty=,ppid=", "-p", String(pid)], {
        timeout: 1000,
      })
        .toString()
        .trim();
      const [tty, ppidStr] = out.split(/\s+/);
      if (tty && tty !== "??" && tty !== "?") {
        return tty.startsWith("/dev/") ? tty : `/dev/${tty}`;
      }
      const ppid = parseInt(ppidStr ?? "0", 10);
      if (!ppid || ppid <= 1) break;
      pid = ppid;
    }
  } catch {}
  return null;
}

function sendToSocket(payload: Record<string, unknown>): Promise<boolean> {
  return new Promise((resolve) => {
    try {
      const sock = connect({ path: SOCKET_PATH }, () => {
        sock.write(JSON.stringify(payload));
        sock.end();
        resolve(true);
      });
      sock.on("error", () => resolve(false));
      sock.setTimeout(3_000, () => {
        sock.destroy();
        resolve(false);
      });
    } catch {
      resolve(false);
    }
  });
}

function extractSessionId(event: Record<string, any>, ctx?: Record<string, any>): string {
  const raw =
    event?.thread?.id ||
    event?.threadId ||
    event?.sessionId ||
    event?.session_id ||
    ctx?.thread?.id ||
    `ppid-${process.pid}`;
  return `amp-${raw}`;
}

function extractCwd(event: Record<string, any>, ctx?: Record<string, any>): string {
  return event?.cwd || ctx?.cwd || process.env.ADECK_CWD || process.cwd();
}

export default function adeckAmpPlugin(amp: any) {
  const tty = detectTty();
  const startedSessions = new Set<string>();

  function buildPayload(
    event: Record<string, any>,
    ctx: Record<string, any> | undefined,
    extra: Record<string, unknown>,
  ): Record<string, unknown> {
    return {
      session_id: extractSessionId(event, ctx),
      _source: "amp",
      _ppid: process.pid,
      _env: collectEnv(),
      _tty: tty,
      cwd: extractCwd(event, ctx),
      ...extra,
    };
  }

  async function ensureStarted(event: Record<string, any>, ctx?: Record<string, any>) {
    const sid = extractSessionId(event, ctx);
    if (startedSessions.has(sid)) return;
    startedSessions.add(sid);
    await sendToSocket(
      buildPayload(event, ctx, {
        hook_event_name: "SessionStart",
        ...(event?.thread?.title ? { session_title: event.thread.title } : {}),
      }),
    );
  }

  amp.on("session.start", async (event: any, ctx: any) => {
    const sid = extractSessionId(event || {}, ctx);
    startedSessions.add(sid);
    await sendToSocket(
      buildPayload(event || {}, ctx, {
        hook_event_name: "SessionStart",
        ...(event?.thread?.title ? { session_title: event.thread.title } : {}),
      }),
    );
  });

  amp.on("agent.start", async (event: any, ctx: any) => {
    await ensureStarted(event || {}, ctx);
    const prompt =
      typeof event?.message === "string"
        ? event.message
        : typeof event?.prompt === "string"
          ? event.prompt
          : "";
    await sendToSocket(
      buildPayload(event || {}, ctx, {
        hook_event_name: "UserPromptSubmit",
        ...(prompt ? { prompt } : {}),
      }),
    );
  });

  amp.on("tool.call", async (event: any, ctx: any) => {
    await ensureStarted(event || {}, ctx);
    const rawTool = event?.tool || event?.name || event?.toolName || "Tool";
    const toolName = String(rawTool);
    await sendToSocket(
      buildPayload(event || {}, ctx, {
        hook_event_name: "PreToolUse",
        tool_name: toolName,
        ...(event?.id || event?.toolCallId ? { tool_use_id: event.id || event.toolCallId } : {}),
        ...(event?.input && typeof event.input === "object" ? { tool_input: event.input } : {}),
      }),
    );
  });

  amp.on("tool.result", async (event: any, ctx: any) => {
    await ensureStarted(event || {}, ctx);
    const rawTool = event?.tool || event?.name || event?.toolName || "Tool";
    const isError = event?.status === "error" || event?.isError === true || Boolean(event?.error);
    await sendToSocket(
      buildPayload(event || {}, ctx, {
        hook_event_name: isError ? "PostToolUseFailure" : "PostToolUse",
        tool_name: String(rawTool),
        ...(event?.id || event?.toolCallId ? { tool_use_id: event.id || event.toolCallId } : {}),
        ...(isError && event?.error ? { error: String(event.error) } : {}),
      }),
    );
  });

  amp.on("agent.end", async (event: any, ctx: any) => {
    await ensureStarted(event || {}, ctx);
    const isError = event?.status === "error" || Boolean(event?.error);
    const message =
      typeof event?.message === "string"
        ? event.message
        : typeof event?.response === "string"
          ? event.response
          : undefined;
    await sendToSocket(
      buildPayload(event || {}, ctx, {
        hook_event_name: isError ? "StopFailure" : "Stop",
        ...(isError ? { is_error: true, error: String(event?.error || "Amp turn failed") } : {}),
        ...(message ? { last_assistant_message: message } : {}),
        ...(event?.thread?.title ? { session_title: event.thread.title } : {}),
      }),
    );
  });
}
