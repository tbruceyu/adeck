import Foundation

/// Keeps lazy-restored window controllers alive until their first activation.
/// AppKit tab groups retain windows, not their NSWindowController objects, and
/// pending tabs have no live terminal surface to retain the controller yet.
@MainActor
final class PendingRestorationControllerRetainer {
    private var controllers: [ObjectIdentifier: AnyObject] = [:]

    var count: Int { controllers.count }

    func retain(_ controller: AnyObject, for window: AnyObject) {
        controllers[ObjectIdentifier(window)] = controller
    }

    func release(for window: AnyObject) {
        controllers.removeValue(forKey: ObjectIdentifier(window))
    }

    func contains(window: AnyObject) -> Bool {
        controllers[ObjectIdentifier(window)] != nil
    }
}
