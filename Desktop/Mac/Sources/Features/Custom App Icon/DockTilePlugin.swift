import AppKit

/// Dock tile plugin. Adeck uses only its default application icon, so this
/// plugin performs no custom icon rendering — it leaves the dock tile at the
/// system default.
class DockTilePlugin: NSObject, NSDockTilePlugIn {
    func setDockTile(_ dockTile: NSDockTile?) {
        // Clear any custom content so the default application icon is shown.
        dockTile?.contentView = nil
        dockTile?.display()
    }
}
