// AdeckDaemon OpenCode remote event bridge plugin.
// Forwards OpenCode session and tool lifecycle events to adeck-daemon-hook.py.
import { spawn } from "node:child_process";

const HOOK_PATH =
  process.env.ADECK_DAEMON_HOOK_SCRIPT ||
  `${process.env.HOME}/.adeck/adeck-daemon/engine/adeck-daemon-hook.py`;

function emitEvent(eventName, payload) {
  try {
    const child = spawn("python3", [HOOK_PATH, "--event", eventName], {
      env: { ...process.env, ADECK_DAEMON_HOOK_SOURCE: "opencode" },
      stdio: ["pipe", "ignore", "ignore"],
    });
    child.stdin.write(JSON.stringify(payload));
    child.stdin.end();
  } catch {
    // Best-effort hook forwarding; never crash the host CLI.
  }
}

export const AdeckDaemonPlugin = async ({ directory }) => ({
  event: async ({ event }) => {
    if (!event || !event.type) return;
    const sessionId =
      event.properties?.sessionID ||
      event.properties?.info?.id ||
      "opencode-session";
    const base = {
      hook_event_name: event.type,
      session_id: sessionId,
      cwd: directory || process.cwd(),
      properties: event.properties || {},
    };
    if (event.type === "session.created") {
      emitEvent("SessionStart", base);
    } else if (event.type === "session.idle") {
      emitEvent("Stop", base);
    } else if (event.type === "permission.asked") {
      emitEvent("PermissionRequest", base);
    }
  },
});

export default AdeckDaemonPlugin;
