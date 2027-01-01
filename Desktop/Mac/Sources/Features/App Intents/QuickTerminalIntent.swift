import AppKit
import AppIntents

struct QuickTerminalIntent: AppIntent {
    static var title: LocalizedStringResource = "Open the Quick Terminal"
    static var description = IntentDescription("Open the Quick Terminal. If it is already open, then do nothing.")

#if compiler(>=6.2)
    @available(macOS 26.0, *)
    static var supportedModes: IntentModes = .background
#endif

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<[TerminalEntity]> {
        guard await requestIntentPermission() else {
            throw GhosttyIntentError.permissionDenied
        }

        guard let delegate = NSApp.delegate as? AppDelegate else {
            throw GhosttyIntentError.appUnavailable
        }

        let existingSurfaces = ALManager.shared
            .ensureController(ghostty: delegate.ghostty)
            .launcherTerminalSurfaces
        let hadExistingTerminals = !existingSurfaces.isEmpty

        let controller = ALManager.shared.openQuickTerminal(ghostty: delegate.ghostty)

        // Grab all our launcher terminals.
        var terminals: [TerminalEntity] = []
        for view in controller.launcherTerminalSurfaces {
            if hadExistingTerminals {
                terminals.append(TerminalEntity(view))
            } else {
                terminals.append(await TerminalEntity(view: view))
            }
        }

        return .result(value: terminals)
    }
}
