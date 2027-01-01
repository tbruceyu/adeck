import AppKit

enum QPAppActions {
    static func runningApps() -> [NSRunningApplication] {
        NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && !$0.isTerminated }
    }

    static func isRunning(path: String) -> Bool {
        runningApps().contains { $0.bundleURL?.path == path }
    }

    static func quit(path: String) {
        runningApps().first { $0.bundleURL?.path == path }?.terminate()
    }

    static func quitAll() {
        let ours = Bundle.main.bundlePath
        for app in runningApps() where app.bundleURL?.path != ours {
            app.terminate()
        }
    }

    static func toggle(path: String) {
        if let running = runningApps().first(where: { $0.bundleURL?.path == path }) {
            if running.isActive {
                running.hide()
            } else {
                running.activate(options: [.activateIgnoringOtherApps])
            }
            return
        }
        let url = URL(fileURLWithPath: path)
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { _, _ in }
    }

    static func setAlias(forPath path: String, alias: String) {
        let trimmed = alias.trimmingCharacters(in: .whitespaces)
        var items = QPAliases.all().filter { $0.target != path }
        if !trimmed.isEmpty {
            items.append(QPAlias(alias: trimmed, target: path))
        }
        QPAliases.save(items)
    }
}
