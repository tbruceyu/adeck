import AppKit

/// A native approval prompt for risky Agent Control CLI capabilities.
///
/// The terminal's "open capability" layer lets AI agents drive the terminal.
/// Safe capabilities (listing terminals, reading the screen, typing text
/// without submitting) run immediately, but capabilities that actually change
/// state — running a command, closing a terminal — are gated behind this
/// prompt. The Zig core blocks (on a background/server thread, with a timeout)
/// until the user decides; the decision is sent back via
/// `ghostty_app_complete_agent_approval`.
///
/// The prompt is presented **non-blocking** (a document-modal sheet when a
/// window is available, otherwise a floating panel) so the rest of the app —
/// including other terminals and agents — keeps running while it is shown.
///
/// This is deliberately standalone rather than the AdeckHUD session approval
/// bar: agent-control approvals must work regardless of whether any agent
/// session UI is active.
enum AgentApprovalPrompt {
    /// Present an approval prompt for `capability` (e.g. "run_command") with a
    /// human-facing `detail` (e.g. the command text). Calls `completion(true)`
    /// only if the user explicitly approves. Must be called on the main thread;
    /// `completion` is invoked on the main thread.
    static func present(
        capability: String,
        detail: String,
        completion: @escaping (Bool) -> Void
    ) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title(for: capability)
        alert.informativeText = informativeText(for: capability, detail: detail)
        let allow = alert.addButton(withTitle: String(
            localized: "Allow",
            comment: "Agent Control API: approve a risky agent action"
        ))
        let deny = alert.addButton(withTitle: String(
            localized: "Deny",
            comment: "Agent Control API: deny a risky agent action"
        ))
        // Make Deny the safe Return action and require a deliberate click for Allow.
        allow.keyEquivalent = ""
        deny.keyEquivalent = "\r"

        var escapeMonitor: Any?
        let handler: (NSApplication.ModalResponse) -> Void = { response in
            if let escapeMonitor {
                NSEvent.removeMonitor(escapeMonitor)
            }
            completion(response == .alertFirstButtonReturn)
        }
        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard EscapeClosableWindow.shouldDismiss(for: event),
                  alert.window.isKeyWindow else { return event }
            deny.performClick(nil)
            return nil
        }

        // Present as a sheet so we never spin a nested modal run loop (which
        // would block the app tick / mailbox drain and stall every other
        // terminal and agent while the prompt is up). If there is no visible
        // window to attach to (e.g. all terminals are closed), create a tiny
        // transient host window and attach the sheet to it, tearing it down
        // once the user decides.
        NSApp.activate(ignoringOtherApps: true)
        if let window = NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first(where: { $0.isVisible }) {
            alert.beginSheetModal(for: window, completionHandler: handler)
        } else {
            let host = makeHostWindow()
            host.makeKeyAndOrderFront(nil)
            alert.beginSheetModal(for: host) { response in
                handler(response)
                host.orderOut(nil)
            }
        }
    }

    /// A minimal, effectively invisible window used only to host the approval
    /// sheet when the app has no other window. Centered so the sheet appears in
    /// a sensible place.
    private static func makeHostWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 1),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isOpaque = false
        window.backgroundColor = .clear
        window.level = .floating
        window.center()
        return window
    }

    private static func title(for capability: String) -> String {
        switch capability {
        case "run_command":
            return String(
                localized: "Allow AI agent to run a command?",
                comment: "Agent Control API: run_command approval title"
            )
        case "close_terminal":
            return String(
                localized: "Allow AI agent to close a terminal?",
                comment: "Agent Control API: close_terminal approval title"
            )
        default:
            return String(
                localized: "Allow AI agent action?",
                comment: "Agent Control API: generic approval title"
            )
        }
    }

    private static func informativeText(for capability: String, detail: String) -> String {
        switch capability {
        case "run_command":
            let prefix = String(
                localized: "An AI agent wants to run this command in your terminal:",
                comment: "Agent Control API: run_command approval body prefix"
            )
            return "\(prefix)\n\n\(detail)"
        case "close_terminal":
            let prefix = String(
                localized: "An AI agent wants to close a terminal.",
                comment: "Agent Control API: close_terminal approval body"
            )
            return "\(prefix)\n\n\(detail)"
        default:
            let prefix = String(
                localized: "An AI agent requested a terminal action.",
                comment: "Agent Control API: generic approval body prefix"
            )
            return "\(prefix)\n\n\(capability)\n\(detail)"
        }
    }
}
