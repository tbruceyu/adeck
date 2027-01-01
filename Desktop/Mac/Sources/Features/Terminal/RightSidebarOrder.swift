#if os(macOS)
import AppKit
import Combine
import SwiftUI

/// Presentation mode controlling which Right Sidebar tabs are visible while
/// sharing a single global tab order (`RightSidebarOrder`).
enum RightSidebarPresentationMode: Equatable, Sendable {
    case terminal
    case bot

    var supportedModules: Set<SidebarModule> {
        switch self {
        case .terminal:
            return Set(SidebarModule.allCases)
        case .bot:
            return [.fileTree, .changes]
        }
    }

    func supports(_ module: SidebarModule) -> Bool {
        supportedModules.contains(module)
    }
}

enum SidebarModule: String, CaseIterable, Identifiable, Sendable {
    case agent
    case fileTree
    case changes
    case history

    var id: String { rawValue }

    var title: String {
        switch self {
        case .agent: String(localized: "Agent")
        case .fileTree: String(localized: "File Tree")
        case .changes: String(localized: "Changes")
        case .history: String(localized: "History")
        }
    }

    var systemImage: String {
        switch self {
        case .agent: "sparkles"
        case .fileTree: "folder"
        case .changes: "arrow.triangle.branch"
        case .history: "clock"
        }
    }

    static func normalizedOrder(_ identifiers: [String]) -> [Self] {
        var seen = Set<Self>()
        return (identifiers.compactMap(Self.init(rawValue:)) + allCases)
            .filter { seen.insert($0).inserted }
    }

    static func reordered(
        _ order: [Self],
        dragging module: Self,
        translation: CGFloat,
        frames: [Self: CGRect],
        axis: Axis = .horizontal
    ) -> [Self] {
        guard let frame = frames[module] else { return order }
        let center: CGFloat = axis == .horizontal ? (frame.midX + translation) : (frame.midY + translation)
        var result = order.filter { $0 != module }
        let index = result.firstIndex { candidate in
            let candidateCenter = frames[candidate].map {
                axis == .horizontal ? $0.midX : $0.midY
            } ?? .infinity
            return center < candidateCenter
        } ?? result.endIndex
        result.insert(module, at: index)
        return result
    }

    /// Merges a reordered visible subset back into the full global order while
    /// keeping hidden modules fixed in their original slots.
    ///
    /// Example:
    /// - Global: `[.agent, .fileTree, .changes, .history]`
    /// - Visible Bot subset reordered to: `[.changes, .fileTree]`
    /// - Result: `[.agent, .changes, .fileTree, .history]`
    static func mergingVisibleOrder(
        _ reorderedVisible: [Self],
        into fullOrder: [Self]
    ) -> [Self] {
        let normalizedFull = normalizedOrder(fullOrder.map(\.rawValue))
        var seen = Set<Self>()
        let uniqueVisible = reorderedVisible.filter { seen.insert($0).inserted }
        guard !uniqueVisible.isEmpty else { return normalizedFull }

        let visibleSet = Set(uniqueVisible)
        var nextVisibleIndex = 0
        var merged: [Self] = []
        merged.reserveCapacity(normalizedFull.count)

        for module in normalizedFull {
            if visibleSet.contains(module) {
                if nextVisibleIndex < uniqueVisible.count {
                    merged.append(uniqueVisible[nextVisibleIndex])
                    nextVisibleIndex += 1
                }
            } else {
                merged.append(module)
            }
        }
        return normalizedOrder(merged.map(\.rawValue))
    }
}

/// Global canonical Right Sidebar tab ordering shared across all Terminal and
/// Bot views, persisted in `UserDefaults.ghostty`.
@MainActor
final class RightSidebarOrder: ObservableObject {
    static let shared = RightSidebarOrder()
    static let defaultsKey = "rightSidebarModuleOrder"

    @Published private(set) var modules: [SidebarModule]
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .ghostty) {
        self.defaults = defaults
        modules = SidebarModule.normalizedOrder(defaults.stringArray(forKey: Self.defaultsKey) ?? [])
    }

    func modules(for mode: RightSidebarPresentationMode) -> [SidebarModule] {
        let filtered = modules.filter { mode.supports($0) }
        return filtered.isEmpty ? SidebarModule.allCases.filter { mode.supports($0) } : filtered
    }

    func fallbackModule(for mode: RightSidebarPresentationMode) -> SidebarModule {
        modules(for: mode).first ?? (mode == .bot ? .fileTree : .agent)
    }

    func update(_ modules: [SidebarModule]) {
        let normalized = SidebarModule.normalizedOrder(modules.map(\.rawValue))
        guard normalized != self.modules else { return }
        defaults.set(normalized.map(\.rawValue), forKey: Self.defaultsKey)
        self.modules = normalized
    }

    /// Applies a drag-reorder performed within a specific presentation mode
    /// (e.g. Bot mode showing only File Tree & Changes) to the global order so
    /// both Terminal and Bot windows stay synchronized.
    func updateVisible(_ reorderedVisible: [SidebarModule], for mode: RightSidebarPresentationMode) {
        let merged = SidebarModule.mergingVisibleOrder(reorderedVisible, into: modules)
        update(merged)
    }
}
#endif
