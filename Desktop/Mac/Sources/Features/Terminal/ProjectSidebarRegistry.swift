import Foundation

/// Identifies a project workspace by its canonical absolute directory path
/// (or remote SSH host + normalized remote path) so File Tree and Git Changes
/// models are shared across all tabs and splits pointing to the same project.
enum ProjectSidebarKey: Hashable, Sendable {
    case local(String)
    case remote(hostKey: String, port: Int?, remotePath: String)

    static func canonicalLocalPath(for url: URL) -> String {
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
        return WorkspaceProject.trimmedPath(for: resolved)
    }

    static func from(
        _ target: WorkspaceTarget?,
        fallbackLocalURL: URL? = nil
    ) -> ProjectSidebarKey? {
        switch target {
        case .local(let url):
            return .local(canonicalLocalPath(for: url))
        case .remote(let endpoint):
            return .remote(
                hostKey: endpoint.hostKey,
                port: endpoint.port,
                remotePath: WorkspaceTargetResolver.normalizeRemotePath(endpoint.remotePath)
            )
        case nil:
            guard let fallbackLocalURL else { return nil }
            return .local(canonicalLocalPath(for: fallbackLocalURL))
        }
    }
}

/// Process-wide registry that shares `FileTreeSidebarModel` and
/// `ChangesSidebarModel` instances per canonical absolute directory path.
///
/// Entries are held weakly so a project's models stay shared across every tab,
/// split, and diff-review window pointing at the same directory, and deallocate
/// automatically once the last consumer leaves or closes that project.
@MainActor
final class ProjectSidebarRegistry {
    static let shared = ProjectSidebarRegistry()

    private final class WeakBox<Object: AnyObject> {
        weak var value: Object?

        init(_ value: Object) {
            self.value = value
        }
    }

    private var fileTreeModels: [ProjectSidebarKey: WeakBox<FileTreeSidebarModel>] = [:]
    private var changesModels: [ProjectSidebarKey: WeakBox<ChangesSidebarModel>] = [:]

    init() {}

    /// Returns the shared `FileTreeSidebarModel` for `target` (falling back to the
    /// user's home directory when `target` is nil, matching single-model behavior).
    func fileTreeModel(for target: WorkspaceTarget?) -> FileTreeSidebarModel {
        let fallbackHome = FileManager.default.homeDirectoryForCurrentUser
        let effectiveTarget = target ?? .local(fallbackHome)
        guard let key = ProjectSidebarKey.from(effectiveTarget, fallbackLocalURL: fallbackHome) else {
            let model = FileTreeSidebarModel()
            model.setTarget(effectiveTarget)
            return model
        }

        pruneDeadEntries()

        if let existing = fileTreeModels[key]?.value {
            if case .remote(let endpoint) = effectiveTarget {
                existing.refreshRemoteEndpointIfNeeded(endpoint)
            }
            return existing
        }

        let model = FileTreeSidebarModel()
        switch effectiveTarget {
        case .local(let url):
            let canonicalURL = URL(
                fileURLWithPath: ProjectSidebarKey.canonicalLocalPath(for: url),
                isDirectory: true
            )
            model.setTarget(.local(canonicalURL))
        case .remote(let endpoint):
            model.setTarget(.remote(endpoint))
        }
        fileTreeModels[key] = WeakBox(model)
        return model
    }

    /// Returns the shared `ChangesSidebarModel` for `target`, or a detached empty
    /// model when `target` is nil.
    func changesModel(for target: WorkspaceTarget?) -> ChangesSidebarModel {
        guard let target, let key = ProjectSidebarKey.from(target) else {
            return ChangesSidebarModel()
        }

        pruneDeadEntries()

        if let existing = changesModels[key]?.value {
            if case .remote(let endpoint) = target {
                existing.refreshRemoteEndpointIfNeeded(endpoint)
            }
            return existing
        }

        let model = ChangesSidebarModel()
        switch target {
        case .local(let url):
            let canonicalURL = URL(
                fileURLWithPath: ProjectSidebarKey.canonicalLocalPath(for: url),
                isDirectory: true
            )
            model.setTarget(.local(canonicalURL))
        case .remote(let endpoint):
            model.setTarget(.remote(endpoint))
        }
        changesModels[key] = WeakBox(model)
        return model
    }

    /// Live count of registered project entries (for diagnostics and tests).
    var activeFileTreeCount: Int {
        pruneDeadEntries()
        return fileTreeModels.count
    }

    var activeChangesCount: Int {
        pruneDeadEntries()
        return changesModels.count
    }

    private func pruneDeadEntries() {
        fileTreeModels = fileTreeModels.filter { $0.value.value != nil }
        changesModels = changesModels.filter { $0.value.value != nil }
    }
}
