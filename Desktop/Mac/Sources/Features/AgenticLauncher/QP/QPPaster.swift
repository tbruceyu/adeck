import AppKit
import ApplicationServices

enum QPPaster {
    static func paste(into app: NSRunningApplication?) {
        if let app {
            app.activate(options: [.activateIgnoringOtherApps])
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            postCommandV()
        }
    }

    static func copyText(_ text: String, to pasteboard: NSPasteboard = .general) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    @MainActor
    static func copyImage(at url: URL, to pasteboard: NSPasteboard = .general) -> Bool {
        AdeckImageClipboard.copyImage(at: url, to: pasteboard)
    }

    static func copyAndPaste(_ text: String, into app: NSRunningApplication?) {
        copyText(text)
        paste(into: app)
    }

    private static func postCommandV() {
        let src = CGEventSource(stateID: .hidSystemState)
        let down = CGEvent(keyboardEventSource: src, virtualKey: 9, keyDown: true)
        let up = CGEvent(keyboardEventSource: src, virtualKey: 9, keyDown: false)
        down?.flags = .maskCommand
        up?.flags = .maskCommand
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
    }
}
