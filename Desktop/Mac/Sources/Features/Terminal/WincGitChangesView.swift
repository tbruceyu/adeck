import AppKit
import AdeckHUD
import SwiftUI

// MARK: - Winc Git Visual Tokens (`WINC_NIGHT` / `WINC_DAY`)

struct WincGitPalette {
    let isDark: Bool
    let sidebarBg: Color
    let headerBg: Color
    let cardBg: Color
    let popupBg: Color
    let hoverBg: Color
    let selectedBg: Color
    let text: Color
    let textMuted: Color
    let textDim: Color
    let accent: Color
    let accentFill: Color
    let border: Color
    let indentGuide: Color
    let gitModified: Color
    let gitAdded: Color
    let gitDeleted: Color
    let gitConflict: Color

    static func forScheme(_ scheme: ColorScheme, themeBgRGB: UInt32? = nil) -> Self {
        let isDark = (scheme == .dark)
        let surfaceRGB = AdeckTerminalTheme.resolvedBackgroundRGB(
            isDark: isDark,
            overrideRGB: themeBgRGB
        )
        if isDark {
            let popupRGB = AdeckThemeColorMath.mixRGB(surfaceRGB, 0xFFFFFF, t: 0.06)
            let textRGB = AdeckThemeColorMath.mixRGB(
                AdeckTerminalTheme.resolvedForegroundRGB(isDark: true),
                0xF2F5FA,
                t: 0.45
            )
            let textMutedRGB = AdeckThemeColorMath.mixRGB(textRGB, surfaceRGB, t: 0.36)
            let textDimRGB = AdeckThemeColorMath.mixRGB(textRGB, surfaceRGB, t: 0.56)
            let surfaceColor = AdeckThemeColorMath.color(rgb: surfaceRGB)
            return Self(
                isDark: true,
                sidebarBg: surfaceColor,
                headerBg: surfaceColor,
                cardBg: Color.white.opacity(0.04),
                popupBg: AdeckThemeColorMath.color(rgb: popupRGB),
                hoverBg: Color.white.opacity(0.06),
                selectedBg: AdeckHighlight.darkAccent.opacity(0.18),
                text: AdeckThemeColorMath.color(rgb: textRGB),
                textMuted: AdeckThemeColorMath.color(rgb: textMutedRGB),
                textDim: AdeckThemeColorMath.color(rgb: textDimRGB),
                accent: AdeckHighlight.darkAccent,
                accentFill: AdeckHighlight.darkSolidFill,
                border: Color.white.opacity(0.085),
                indentGuide: Color.white.opacity(0.075),
                gitModified: AdeckHighlight.darkAccent,
                gitAdded: Color(red: 0x5F / 255.0, green: 0xBF / 255.0, blue: 0xA0 / 255.0),
                gitDeleted: Color(red: 0xEB / 255.0, green: 0x7F / 255.0, blue: 0x6C / 255.0),
                gitConflict: Color(red: 0xD8 / 255.0, green: 0x98 / 255.0, blue: 0xE0 / 255.0)
            )
        } else {
            let isNearWhite = AdeckThemeColorMath.luma(surfaceRGB) > 0.96
            let popupRGB = isNearWhite
                ? UInt32(0xFFFFFF)
                : AdeckThemeColorMath.mixRGB(surfaceRGB, 0xFFFFFF, t: 0.65)
            let textRGB = AdeckThemeColorMath.mixRGB(
                AdeckTerminalTheme.resolvedForegroundRGB(isDark: false),
                0x161B22,
                t: 0.45
            )
            let textMutedRGB = AdeckThemeColorMath.mixRGB(textRGB, surfaceRGB, t: 0.36)
            let textDimRGB = AdeckThemeColorMath.mixRGB(textRGB, surfaceRGB, t: 0.54)
            let surfaceColor = AdeckThemeColorMath.color(rgb: surfaceRGB)
            return Self(
                isDark: false,
                sidebarBg: surfaceColor,
                headerBg: surfaceColor,
                cardBg: Color.black.opacity(0.028),
                popupBg: AdeckThemeColorMath.color(rgb: popupRGB),
                hoverBg: Color.black.opacity(0.045),
                selectedBg: AdeckHighlight.lightAccent.opacity(0.15),
                text: AdeckThemeColorMath.color(rgb: textRGB),
                textMuted: AdeckThemeColorMath.color(rgb: textMutedRGB),
                textDim: AdeckThemeColorMath.color(rgb: textDimRGB),
                accent: AdeckHighlight.lightForeground,
                accentFill: AdeckHighlight.lightSolidFill,
                border: Color.black.opacity(0.085),
                indentGuide: Color.black.opacity(0.075),
                gitModified: AdeckHighlight.lightForeground,
                gitAdded: Color(red: 0x16 / 255.0, green: 0x80 / 255.0, blue: 0x5F / 255.0),
                gitDeleted: Color(red: 0xC4 / 255.0, green: 0x43 / 255.0, blue: 0x2F / 255.0),
                gitConflict: Color(red: 0xA4 / 255.0, green: 0x3F / 255.0, blue: 0x98 / 255.0)
            )
        }
    }

    /// Translucent palette for panels embedded in `RightVerticalSidebar`, so
    /// Changes and File Tree blend seamlessly with the sidebar's material,
    /// subtle cyan chrome, and the Agent / History tabs.
    static func forSidebar(_ scheme: ColorScheme) -> Self {
        let base = forScheme(scheme)
        if scheme == .dark {
            let accent = AdeckHighlight.darkAccent
            return Self(
                isDark: true,
                sidebarBg: .clear,
                headerBg: .clear,
                cardBg: Color.primary.opacity(0.045),
                popupBg: Color.primary.opacity(0.055),
                hoverBg: Color.primary.opacity(0.06),
                selectedBg: accent.opacity(0.16),
                text: .primary,
                textMuted: .secondary,
                textDim: Color.secondary.opacity(0.72),
                accent: accent,
                accentFill: AdeckHighlight.darkSolidFill,
                border: Color.primary.opacity(0.09),
                indentGuide: Color.primary.opacity(0.08),
                gitModified: base.gitModified,
                gitAdded: base.gitAdded,
                gitDeleted: base.gitDeleted,
                gitConflict: base.gitConflict
            )
        } else {
            let accent = AdeckHighlight.lightForeground
            return Self(
                isDark: false,
                sidebarBg: .clear,
                headerBg: .clear,
                cardBg: Color.primary.opacity(0.04),
                popupBg: Color.primary.opacity(0.05),
                hoverBg: Color.primary.opacity(0.055),
                selectedBg: AdeckHighlight.lightAccent.opacity(0.15),
                text: .primary,
                textMuted: .secondary,
                textDim: Color.secondary.opacity(0.72),
                accent: accent,
                accentFill: AdeckHighlight.lightSolidFill,
                border: Color.primary.opacity(0.09),
                indentGuide: Color.primary.opacity(0.08),
                gitModified: base.gitModified,
                gitAdded: base.gitAdded,
                gitDeleted: base.gitDeleted,
                gitConflict: base.gitConflict
            )
        }
    }

    func statusColor(for status: DiffReviewFileStatus) -> Color {
        switch status {
        case .added, .new: return gitAdded
        case .modified, .changed: return gitModified
        case .deleted: return gitDeleted
        case .renamed, .copied, .conflict: return gitConflict
        }
    }
}

// MARK: - File Type Icon & Tri-State Checkbox

/// Winc-authentic file type icon (ported from `winc-app/src/theme/kinds.rs`).
struct WincFileTypeIcon: View {
    let fileName: String
    let isDark: Bool

    private enum Glyph {
        case letters(String)
        case symbol(String)
    }

    private static func hex(_ rgb: UInt32) -> Color {
        Color(
            red: Double((rgb >> 16) & 0xFF) / 255.0,
            green: Double((rgb >> 8) & 0xFF) / 255.0,
            blue: Double(rgb & 0xFF) / 255.0
        )
    }

    private func resolve() -> (Glyph, Color) {
        let lower = fileName.lowercased()
        let pick = { (dark: UInt32, light: UInt32) -> Color in
            Self.hex(isDark ? dark : light)
        }

        // Exact file names first.
        if lower == "dockerfile" || lower.hasPrefix("dockerfile.") || lower.hasSuffix(".dockerfile") || lower == ".dockerignore" {
            return (.symbol("shippingbox"), pick(0x5AA9E6, 0x1D63B8))
        }
        if lower.hasPrefix(".git") || lower == ".mailmap" {
            return (.symbol("arrow.triangle.branch"), pick(0xF0806A, 0xC4442E))
        }
        if lower.hasSuffix(".lock") || lower == "package-lock.json" || lower == "go.sum" || lower == "package.resolved" {
            return (.symbol("lock"), pick(0x80858F, 0x8A8F99))
        }
        if lower == "package.json" || lower == "cargo.toml" || lower == "go.mod" || lower == "package.swift" || lower == "pyproject.toml" || lower == "podfile" {
            let color: Color = switch lower {
            case "cargo.toml": pick(0xE79A6C, 0xB4551E)
            case "go.mod": pick(0x6CC4DC, 0x1C7F99)
            case "package.swift": pick(0xF0845E, 0xC4441E)
            case "pyproject.toml": pick(0x6CA6E0, 0x2F6FB0)
            default: pick(0xE57373, 0xC03A3A)
            }
            return (.symbol("shippingbox.fill"), color)
        }
        if lower == "makefile" || lower == "justfile" || lower == "cmakelists.txt" || lower == "gradlew" {
            return (.symbol("terminal"), pick(0x8CCB84, 0x3D7F35))
        }

        let ext = (lower as NSString).pathExtension
        switch ext {
        case "swift":
            return (.letters("SW"), pick(0xF0845E, 0xC4441E))
        case "kt", "kts":
            return (.letters("KT"), pick(0xB38BE6, 0x7246B5))
        case "rs":
            return (.letters("RS"), pick(0xE79A6C, 0xB4551E))
        case "py", "pyi", "ipynb":
            return (.letters("PY"), pick(0x6CA6E0, 0x2F6FB0))
        case "js", "mjs", "cjs":
            return (.letters("JS"), pick(0xE6C35C, 0x9A7A0E))
        case "jsx":
            return (.letters("JS"), pick(0x61D0EC, 0x0E8AA8))
        case "ts", "mts", "cts":
            return (.letters("TS"), pick(0x6C9FE0, 0x2D62B0))
        case "tsx":
            return (.letters("TS"), pick(0x61D0EC, 0x0E8AA8))
        case "go":
            return (.letters("GO"), pick(0x6CC4DC, 0x1C7F99))
        case "c", "h":
            return (.letters("C"), pick(0x8FA6D6, 0x4A65A0))
        case "cpp", "cc", "hpp", "cxx", "mm", "m":
            return (.letters("C++"), pick(0x8FA6D6, 0x4A65A0))
        case "cs":
            return (.letters("C#"), pick(0x9B8BE0, 0x5A47B0))
        case "rb", "erb", "gemspec":
            return (.letters("RB"), pick(0xE57373, 0xB23A3A))
        case "java":
            return (.letters("JV"), pick(0xE08C5A, 0xA9521D))
        case "zig":
            return (.letters("ZG"), pick(0xE0BD6A, 0x93700F))
        case "xml", "html", "htm", "xhtml", "plist", "xib", "storyboard", "vue", "svelte", "svg":
            return (.symbol("chevron.left.forwardslash.chevron.right"), pick(0xE68C66, 0xB04F24))
        case "css", "scss", "less", "sass":
            return (.symbol("chevron.left.forwardslash.chevron.right"), pick(0x72A8E0, 0x2F68A8))
        case "json", "jsonc", "xcstrings", "arb":
            return (.symbol("curlybraces"), pick(0xE0BD6A, 0x93700F))
        case "yml", "yaml", "toml", "ini", "conf", "cfg", "properties", "env":
            return (.symbol("slider.horizontal.3"), pick(0xD89A6A, 0x9A5A25))
        case "sh", "bash", "zsh", "fish":
            return (.symbol("terminal"), pick(0x8CCB84, 0x3D7F35))
        case "md", "markdown", "mdx":
            return (.letters("MD"), pick(0x8FB3D9, 0x44709E))
        case "png", "jpg", "jpeg", "gif", "webp", "heic", "icns", "ico", "tiff", "bmp":
            return (.symbol("photo"), pick(0x7CC38A, 0x2E8540))
        case "pdf", "doc", "docx", "epub", "rtf":
            return (.symbol("doc.richtext"), pick(0xE57373, 0xB23A3A))
        case "csv", "tsv", "xlsx", "xls":
            return (.symbol("tablecells"), pick(0x5CC6B8, 0x16806F))
        case "sql":
            return (.symbol("cylinder"), pick(0xE0BD6A, 0x93700F))
        case "gradle", "groovy", "scala", "proto":
            return (.symbol("chevron.left.forwardslash.chevron.right"), pick(0xB38BE6, 0x7246B5))
        case "txt", "log":
            return (.symbol("doc.text"), pick(0x8FB3D9, 0x44709E))
        default:
            return (.symbol("doc"), pick(0x9AA0AA, 0x6B707A))
        }
    }

    var body: some View {
        let (glyph, color) = resolve()
        Group {
            switch glyph {
            case .letters(let text):
                Text(text)
                    .font(.system(size: text.count >= 3 ? 7.5 : 8.5, weight: .bold, design: .rounded))
                    .foregroundStyle(color)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            case .symbol(let name):
                Image(systemName: name)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(color)
            }
        }
        .frame(width: 16, height: 16)
    }
}

enum WincCheckState: Equatable {
    case unchecked
    case mixed
    case checked
}

/// Crisp Winc-style tri-state checkbox (`14x14` rounded square).
struct WincTriStateCheckbox: View {
    let state: WincCheckState
    let palette: WincGitPalette
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            ZStack {
                RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                    .fill(state == .unchecked ? Color.clear : palette.accent)
                    .overlay(
                        RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                            .stroke(
                                state == .unchecked
                                    ? (isHovered ? palette.textMuted : palette.textDim.opacity(0.65))
                                    : Color.clear,
                                lineWidth: 1.1
                            )
                    )
                    .frame(width: 13.5, height: 13.5)

                if state == .checked {
                    Image(systemName: "checkmark")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(Color.white)
                } else if state == .mixed {
                    Image(systemName: "minus")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(Color.white)
                }
            }
            .frame(width: 16, height: 16)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

// MARK: - Directory Tree Builder (Flat Virtualized Rows for LazyVStack)

enum WincFlatTreeRow<Payload>: Identifiable {
    case folder(
        id: String,
        collapseKey: String,
        name: String,
        fullPath: String,
        depth: Int,
        isExpanded: Bool,
        descendants: [Payload]
    )
    case file(
        id: String,
        depth: Int,
        payload: Payload
    )

    var id: String {
        switch self {
        case .folder(let id, _, _, _, _, _, _): return id
        case .file(let id, _, _): return id
        }
    }
}

enum WincFileTreeBuilder {
    private final class DirNode<Payload> {
        var name: String
        var fullPath: String
        var dirs: [String: DirNode<Payload>] = [:]
        var files: [(id: String, payload: Payload)] = []

        init(name: String, fullPath: String) {
            self.name = name
            self.fullPath = fullPath
        }
    }

    /// Builds a flat array of visible tree rows (compact single-child folders + files)
    /// ready for a single `LazyVStack` with zero recursive view nesting.
    static func flatten<Payload>(
        items: [(id: String, path: String, payload: Payload)],
        keyPrefix: String = "",
        baseDepth: Int = 0,
        collapsedKeys: Set<String>,
        expandAll: Bool = false
    ) -> [WincFlatTreeRow<Payload>] {
        let root = DirNode<Payload>(name: "", fullPath: "")
        for item in items {
            let comps = item.path.split(separator: "/").map(String.init)
            if comps.count <= 1 {
                root.files.append((item.id, item.payload))
                continue
            }
            var node = root
            var accum = ""
            for dirPart in comps.dropLast() {
                accum = accum.isEmpty ? dirPart : "\(accum)/\(dirPart)"
                if let existing = node.dirs[dirPart] {
                    node = existing
                } else {
                    let next = DirNode<Payload>(name: dirPart, fullPath: accum)
                    node.dirs[dirPart] = next
                    node = next
                }
            }
            node.files.append((item.id, item.payload))
        }

        // Precompute descendants bottom-up in O(N) total time.
        func collectDescendants(_ node: DirNode<Payload>) -> [Payload] {
            var all: [Payload] = []
            for child in node.dirs.values {
                all.append(contentsOf: collectDescendants(child))
            }
            for f in node.files {
                all.append(f.payload)
            }
            return all
        }

        var rows: [WincFlatTreeRow<Payload>] = []
        rows.reserveCapacity(items.count)

        func emit(_ node: DirNode<Payload>, depth: Int) {
            let sortedDirs = node.dirs.values.sorted {
                $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
            for child in sortedDirs {
                // Compact single-child directory chains (`a/b/c`) just like Winc.
                var current = child
                var compactedName = current.name
                while current.files.isEmpty && current.dirs.count == 1,
                      let only = current.dirs.values.first {
                    compactedName += "/\(only.name)"
                    current = only
                }
                let collapseKey = keyPrefix.isEmpty
                    ? current.fullPath
                    : "\(keyPrefix)::dir::\(current.fullPath)"
                let isExpanded = expandAll || !collapsedKeys.contains(collapseKey)
                let descendants = collectDescendants(current)
                rows.append(.folder(
                    id: "dir::\(collapseKey)",
                    collapseKey: collapseKey,
                    name: compactedName,
                    fullPath: current.fullPath,
                    depth: depth,
                    isExpanded: isExpanded,
                    descendants: descendants
                ))
                if isExpanded {
                    emit(current, depth: depth + 1)
                }
            }
            for f in node.files {
                let rowID = keyPrefix.isEmpty ? "file::\(f.id)" : "file::\(keyPrefix)::\(f.id)"
                rows.append(.file(id: rowID, depth: depth, payload: f.payload))
            }
        }

        emit(root, depth: baseDepth)
        return rows
    }
}

// MARK: - Unified Winc File Row (Shared by Right Sidebar & DiffReviewWindow)

private struct WincOptionalFileDragModifier: ViewModifier {
    let url: URL?
    let name: String
    let isDirectory: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if let url {
            content.onDrag {
                FileTreeDragItemProvider.make(for: url)
            } preview: {
                FileTreeDragPreview(
                    url: url,
                    name: name,
                    isDirectory: isDirectory
                )
            }
        } else {
            content
        }
    }
}

enum WincGitSortMode: String, CaseIterable {
    case path
    case name
    case status
}

struct WincGitFileRowView: View {
    let fileName: String
    let compactParentDir: String?
    let fullPathTooltip: String
    let statusLetter: String
    let statusColor: Color
    let isDeleted: Bool
    let additions: Int
    let deletions: Int
    let fileSizeLabel: String?
    let fileSizeIsLarge: Bool
    let checkState: WincCheckState?
    let isSelected: Bool
    let isDirty: Bool
    let isLoading: Bool
    let searchMatchCount: Int
    let searchPattern: AgentSessionSearchPattern?
    let indentDepth: Int
    let palette: WincGitPalette
    var dragURL: URL? = nil
    var stageActionIsUnstage: Bool = false
    var onStageAction: (() -> Void)? = nil
    var onStashFile: (() -> Void)? = nil
    var onAddToGitIgnore: ((GitIgnorePatternKind) -> Void)? = nil
    var gitIgnoreExtension: String? = nil
    var gitIgnoreParentDir: String? = nil
    var onCopyAbsolutePath: (() -> Void)? = nil
    var onResolveConflicts: (() -> Void)? = nil
    var onAcceptOurs: (() -> Void)? = nil
    var onAcceptTheirs: (() -> Void)? = nil
    var onMarkResolved: (() -> Void)? = nil
    var onViewDiff: (() -> Void)? = nil
    let onSelect: () -> Void
    let onToggleCheck: (() -> Void)?
    let onOpenFile: (() -> Void)?
    let onRevert: (() -> Void)?
    let onRevealInFinder: (() -> Void)?
    let onCopyPath: (() -> Void)?

    @State private var isHovered = false
    @State private var lastTapTimestamp: TimeInterval = 0

    var body: some View {
        HStack(spacing: 0) {
            // Optional vertical indent guide lines for Tree view mode.
            if indentDepth > 0 {
                HStack(spacing: 0) {
                    ForEach(0..<indentDepth, id: \.self) { _ in
                        ZStack(alignment: .leading) {
                            Color.clear.frame(width: 14)
                            Rectangle()
                                .fill(palette.indentGuide)
                                .frame(width: 1)
                                .padding(.leading, 5)
                        }
                    }
                }
            }

            HStack(spacing: 6) {
                if let checkState, let onToggleCheck {
                    WincTriStateCheckbox(state: checkState, palette: palette, action: onToggleCheck)
                }

                WincFileTypeIcon(fileName: fileName, isDark: palette.isDark)

                // Filename + compact parent path with smooth Winc trailing fade (matching Image #2).
                HStack(spacing: 5) {
                    filenameText
                        .font(.system(size: 12.5, weight: isSelected ? .medium : .regular))
                        .foregroundStyle(isDeleted ? palette.textMuted : palette.text)
                        .strikethrough(isDeleted, color: palette.textMuted.opacity(0.6))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)

                    if let compactParentDir, !compactParentDir.isEmpty {
                        parentDirText(compactParentDir)
                            .font(.system(size: 11))
                            .foregroundStyle(palette.textDim)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                .clipped()
                .mask(
                    HStack(spacing: 0) {
                        Color.black
                        LinearGradient(
                            colors: [.black, .clear],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        .frame(width: 18)
                    }
                )

                if isDirty {
                    Circle()
                        .fill(palette.accent)
                        .frame(width: 5.5, height: 5.5)
                }

                if searchMatchCount > 0 {
                    Text("\(searchMatchCount)")
                        .font(.system(size: 9, weight: .bold, design: .rounded))
                        .foregroundStyle(palette.accent)
                        .padding(.horizontal, 4.5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(palette.accent.opacity(0.16)))
                        .fixedSize()
                }

                // Hover quick actions replace diff stats cleanly (matching Winc `actions.rs`).
                if isHovered && (onResolveConflicts != nil || onOpenFile != nil || onRevert != nil || onStageAction != nil) {
                    HStack(spacing: 2) {
                        if let onResolveConflicts {
                            WincRowMiniActionButton(
                                systemName: "arrow.triangle.merge",
                                help: String(localized: "Resolve Conflicts…"),
                                palette: palette,
                                action: onResolveConflicts
                            )
                        }
                        if let onRevert {
                            WincRowMiniActionButton(
                                systemName: "arrow.uturn.backward",
                                help: String(localized: "Discard Changes"),
                                palette: palette,
                                action: onRevert
                            )
                        }
                        if let onOpenFile {
                            WincRowMiniActionButton(
                                systemName: "arrow.up.right.square",
                                help: String(localized: "Open File"),
                                palette: palette,
                                action: onOpenFile
                            )
                        }
                        if let onStageAction {
                            WincRowMiniActionButton(
                                systemName: stageActionIsUnstage ? "minus" : "plus",
                                help: stageActionIsUnstage ? String(localized: "Unstage") : String(localized: "Stage"),
                                palette: palette,
                                action: onStageAction
                            )
                        }
                    }
                    .fixedSize()
                } else if isLoading {
                    // Pure SwiftUI indicator avoids hosting AppKit ProgressView inside
                    // LazyVStack on macOS 26.
                    Image(systemName: "arrow.trianglehead.2.clockwise")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(palette.textDim)
                } else if additions > 0 || deletions > 0 {
                    HStack(spacing: 4) {
                        if additions > 0 {
                            Text("+\(additions)")
                                .foregroundStyle(palette.gitAdded.opacity(0.9))
                        }
                        if deletions > 0 {
                            Text("-\(deletions)")
                                .foregroundStyle(palette.gitDeleted.opacity(0.9))
                        }
                    }
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .fixedSize()
                } else if let fileSizeLabel {
                    Text(fileSizeLabel)
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(fileSizeIsLarge ? Color.orange : palette.textDim)
                        .fixedSize()
                }

                Text(statusLetter)
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(statusColor)
                    .frame(width: 14, alignment: .center)
            }
            .padding(.leading, checkState != nil ? 12 : 8)
            .padding(.trailing, 8)
        }
        .frame(height: 24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isSelected ? palette.selectedBg : (isHovered ? palette.hoverBg : Color.clear))
        )
        .contentShape(Rectangle())
        .onTapGesture {
            // Fire selection immediately (0ms delay) instead of chaining
            // `.onTapGesture(count: 2)` before single-tap, which makes SwiftUI
            // wait the full system double-click interval (~500ms) on every click.
            let now = ProcessInfo.processInfo.systemUptime
            if onOpenFile != nil,
               lastTapTimestamp > 0,
               now - lastTapTimestamp <= NSEvent.doubleClickInterval {
                lastTapTimestamp = 0
                onOpenFile?()
            } else {
                lastTapTimestamp = now
                onSelect()
            }
        }
        .onHover { isHovered = $0 }
        .modifier(WincOptionalFileDragModifier(url: dragURL, name: fileName, isDirectory: false))
        .help(fullPathTooltip)
        .contextMenu {
            if let onResolveConflicts {
                Button(String(localized: "Resolve Conflicts…")) { onResolveConflicts() }
                if let onAcceptOurs {
                    Button(String(localized: "Accept Yours")) { onAcceptOurs() }
                }
                if let onAcceptTheirs {
                    Button(String(localized: "Accept Theirs")) { onAcceptTheirs() }
                }
                if let onMarkResolved {
                    Button(String(localized: "Mark as Resolved")) { onMarkResolved() }
                }
                Divider()
            }
            Button(String(localized: "View Diff")) { (onViewDiff ?? onSelect)() }
            if let onOpenFile {
                Button(String(localized: "Open File")) { onOpenFile() }
            }
            if let onStageAction {
                Divider()
                Button(stageActionIsUnstage ? String(localized: "Unstage") : String(localized: "Stage")) {
                    onStageAction()
                }
            } else if let checkState, let onToggleCheck {
                Divider()
                Button(checkState == .checked ? String(localized: "Unstage") : String(localized: "Stage")) {
                    onToggleCheck()
                }
            }
            if let onStashFile {
                Button(String(localized: "Stash File...")) { onStashFile() }
            }
            if let onRevert {
                Button(String(localized: "Discard Changes..."), role: .destructive) { onRevert() }
            }
            if let onAddToGitIgnore {
                Divider()
                Menu(String(localized: "Add to .gitignore")) {
                    Button(fullPathTooltip) { onAddToGitIgnore(.exactFile) }
                    if let ext = gitIgnoreExtension, !ext.isEmpty {
                        Button("*.\(ext)") { onAddToGitIgnore(.fileExtension(ext)) }
                    }
                    if let dir = gitIgnoreParentDir, !dir.isEmpty {
                        Button("\(dir)/") { onAddToGitIgnore(.parentDirectory(dir)) }
                    }
                }
            }
            if onCopyAbsolutePath != nil || onCopyPath != nil || onRevealInFinder != nil {
                Divider()
            }
            if let onCopyAbsolutePath {
                Button(String(localized: "Copy Path")) { onCopyAbsolutePath() }
            }
            if let onCopyPath {
                Button(String(localized: "Copy Relative Path")) { onCopyPath() }
            }
            if let onRevealInFinder {
                Button(String(localized: "Reveal in Finder")) { onRevealInFinder() }
            }
        }
    }

    private var filenameText: Text {
        if let searchPattern {
            return Text(AgentSearchHighlighter.highlightedText(fileName, pattern: searchPattern))
        }
        return Text(fileName)
    }

    private func parentDirText(_ dir: String) -> Text {
        if let searchPattern {
            return Text(AgentSearchHighlighter.highlightedText(dir, pattern: searchPattern))
        }
        return Text(dir)
    }
}

struct WincRowMiniActionButton: View {
    let systemName: String
    let help: String
    let palette: WincGitPalette
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(isHovered ? palette.text : palette.textMuted)
                .frame(width: 20, height: 20)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(isHovered ? palette.hoverBg : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(help)
    }
}

// MARK: - Winc Interactive Git Changes Panel (Right Sidebar + Live DiffReviewWindow)

enum WincGitPanelMode {
    case sidebar(openDiff: (_ file: GitChangedFile, _ section: ProjectChangesScan) -> Void)
    case diffReview(
        selectedID: String?,
        dirtyEntryID: String?,
        loadingIDs: Set<String>,
        searchPattern: AgentSessionSearchPattern?,
        searchMatchCounts: [String: Int],
        visibleEntryIDs: Set<String>?,
        fileSizesByID: [String: Int64],
        onSelectEntryID: (_ id: String) -> Void
    )
}

/// Complete Winc-inspired Git Changes panel supporting single-repo AND multi-subrepo
/// workspaces (`.adeck/sub_projects.conf`), staging checkboxes, branch switcher,
/// remote sync pill, Flat/Tree layouts, commit history, quick commit, and stashes.
struct WincGitChangesPanelView: View {
    @ObservedObject var model: ChangesSidebarModel
    let mode: WincGitPanelMode
    var hostingWindow: NSWindow?

    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("wincGitChanges.treeMode") private var isTreeMode = false
    @AppStorage("wincGitChanges.stagingArea") private var isStagingAreaMode = false
    @AppStorage("wincGitChanges.sortMode") private var sortModeRaw = WincGitSortMode.path.rawValue

    @State private var collapsedKeys: Set<String> = []
    @State private var isCleanReposExpanded = false
    @State private var isHistoryExpanded = false
    @State private var isWorktreesExpanded = false
    @State private var isStashesExpanded = false
    @State private var isCommitComposerOpen = false
    @State private var commitMessage = ""
    @State private var commitAmend = false
    @State private var commitSignOff = false
    @State private var commitNoVerify = false
    @State private var isCommitting = false
    @ObservedObject private var branchPicker = WincBranchPickerPanelController.shared
    @State private var branchRowAnchors: [String: NSView] = [:]
    @State private var branchTriggerAnchors: [String: NSView] = [:]
    @State private var hoveredBranchButtonID: String?

    private var sortMode: WincGitSortMode {
        WincGitSortMode(rawValue: sortModeRaw) ?? .path
    }

    private var activeTargetScan: ProjectChangesScan? {
        singleDisplayScan
            ?? model.projectScans.first(where: { $0.isRepo && !$0.files.isEmpty })
            ?? model.projectScans.first(where: \.isRepo)
            ?? model.primaryScan
    }

    private var isSidebarMode: Bool {
        if case .sidebar = mode { return true }
        return false
    }

    @ObservedObject private var terminalTheme = AdeckTerminalTheme.shared

    private var palette: WincGitPalette {
        isSidebarMode
            ? WincGitPalette.forSidebar(colorScheme)
            : WincGitPalette.forScheme(colorScheme)
    }

    private var focusedScan: ProjectChangesScan? {
        guard let focusedID = model.focusedProjectID else { return nil }
        return model.projectScans.first(where: { $0.id == focusedID })
    }

    /// The single scan displayed in single-repo mode (or when a subrepo is focused).
    private var singleDisplayScan: ProjectChangesScan? {
        if model.isMultiProject {
            return focusedScan
        }
        return model.primaryScan
    }

    private var isShowingAllSubrepos: Bool {
        model.isMultiProject && focusedScan == nil
    }

    private var aggregatedStashes: [(section: ProjectChangesScan, stash: GitStashItem)] {
        if let single = singleDisplayScan {
            return single.stashes.map { (single, $0) }
        }
        return model.projectScans.flatMap { scan in
            scan.stashes.map { (scan, $0) }
        }
    }

    private var aggregatedRecentCommits: [(section: ProjectChangesScan, commit: GitCommitLogItem)] {
        if let single = singleDisplayScan {
            return single.recentCommits.map { (single, $0) }
        }
        return []
    }

    private var aggregatedWorktrees: [(section: ProjectChangesScan, worktree: GitWorktreeItem)] {
        if let single = singleDisplayScan {
            guard single.isRepo, single.worktrees.count > 1 else { return [] }
            return single.worktrees.map { (single, $0) }
        }
        return model.projectScans.flatMap { scan -> [(section: ProjectChangesScan, worktree: GitWorktreeItem)] in
            guard scan.isRepo, scan.worktrees.count > 1 else { return [] }
            return scan.worktrees.map { (scan, $0) }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            topRepoHeaderBar

            if let single = singleDisplayScan, single.isRepo {
                branchAndSyncRow(for: single)
            } else if isShowingAllSubrepos {
                multiRepoSummaryBar
            }

            if let toast = model.toastMessage {
                toastBanner(message: toast, isError: model.toastIsError)
            }

            if isCommitComposerOpen, let target = activeTargetScan, target.isRepo {
                commitComposerCard(for: target)
                Rectangle().fill(palette.border).frame(height: 1)
            }

            mainChangesBody
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            if let single = singleDisplayScan, single.isRepo,
               let lastCommit = single.lastCommit, lastCommit.isUnpushed {
                undoLastCommitBar(for: single, commit: lastCommit)
            }

            if !aggregatedRecentCommits.isEmpty {
                historyFooterDrawer
            }

            if !aggregatedWorktrees.isEmpty {
                worktreesFooterDrawer
            }

            if !aggregatedStashes.isEmpty {
                stashesFooterDrawer
            }
        }
        .background(palette.sidebarBg)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onDisappear {
            if let activeID = branchPicker.activeSectionID,
               model.projectScans.contains(where: { $0.id == activeID }) {
                branchPicker.dismiss()
            }
        }
    }

    // MARK: Top Header Bar (`[AP] SampleApp v` ... `[history] [refresh] [...]`)

    private var topRepoHeaderBar: some View {
        let headerName: String = {
            if let single = singleDisplayScan {
                return single.project.name
            }
            if model.isMultiProject {
                return String(localized: "All Repositories")
            }
            return model.primaryScan?.project.name ?? String(localized: "Changes")
        }()

        return HStack(spacing: 4) {
            if model.isMultiProject {
                Menu {
                    Button {
                        model.focusedProjectID = nil
                    } label: {
                        HStack {
                            Text(String(localized: "All Repositories"))
                            if model.focusedProjectID == nil {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                    Divider()
                    ForEach(model.projectScans) { scan in
                        Button {
                            model.focusedProjectID = scan.id
                        } label: {
                            let badge = scan.files.isEmpty ? "" : " (\(scan.files.count))"
                            let branchLabel = scan.branch.map { " · \($0)" } ?? ""
                            HStack {
                                Text("\(scan.project.name)\(branchLabel)\(badge)")
                                if model.focusedProjectID == scan.id {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Text(headerName)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(palette.text)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(palette.textDim)
                    }
                    .padding(.vertical, 3)
                    .padding(.horizontal, 4)
                    .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize(horizontal: false, vertical: true)
            } else {
                Menu {
                    if let scan = singleDisplayScan, model.remoteEndpoint == nil {
                        WorkspaceProjectContextMenuContent(
                            target: projectMenuTarget(for: scan)
                        )
                    } else if let root = singleDisplayScan?.worktreeRoot ?? singleDisplayScan?.project.path {
                        if model.remoteEndpoint == nil {
                            Button(String(localized: "Reveal in Finder")) {
                                NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: root)
                            }
                        }
                        Button(String(localized: "Copy Repository Path")) {
                            let pb = NSPasteboard.general
                            pb.clearContents()
                            pb.setString(root, forType: .string)
                            model.flashToast(String(localized: "Copied path"))
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Text(headerName)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(palette.text)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(palette.textDim)
                    }
                    .padding(.vertical, 3)
                    .padding(.horizontal, 4)
                    .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize(horizontal: false, vertical: true)
                .lazyAppKitContextMenu {
                    guard let scan = singleDisplayScan else { return nil }
                    return makeProjectContextMenu(for: scan)
                }
            }

            Spacer(minLength: 4)

            // Git Log icon button (opens dedicated Winc-style Git Log window)
            WincHeaderIconButton(
                systemName: "clock.arrow.circlepath",
                active: false,
                spinning: false,
                help: String(localized: "Git Log"),
                palette: palette
            ) {
                openGitLogWindow()
            }

            // Refresh icon button
            WincHeaderIconButton(
                systemName: "arrow.clockwise",
                active: false,
                spinning: model.isRefreshing,
                help: String(localized: "Refresh"),
                palette: palette
            ) {
                model.refresh()
            }

            // Quick Stash icon button (matches Image #1 header toolbar)
            if let target = activeTargetScan, target.isRepo {
                WincHeaderIconButton(
                    systemName: "tray.and.arrow.down",
                    active: false,
                    spinning: false,
                    help: String(localized: "Stash Changes..."),
                    palette: palette
                ) {
                    promptStashChanges(in: target)
                }
            }

            // Complete Winc Overflow `...` menu (matches Image #1)
            Menu {
                wincOverflowMenuContent
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(palette.textMuted)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 24, height: 24)
            .help(String(localized: "More Actions"))
        }
        .padding(.horizontal, 10)
        .padding(.top, 8)
        .padding(.bottom, 4)
    }

    @ViewBuilder
    private var wincOverflowMenuContent: some View {
        let target = activeTargetScan

        if let target, target.isRepo {
            if let op = target.operation {
                Button(String(format: String(localized: "Continue %@"), op.label)) {
                    model.continueOperation(in: target)
                }
                .disabled(!target.unresolvedConflictPaths.isEmpty)

                if op.canSkip {
                    Button(String(format: String(localized: "Skip %@"), op.label)) {
                        model.skipOperation(in: target)
                    }
                }

                Button(String(format: String(localized: "Abort %@"), op.label), role: .destructive) {
                    model.abortOperation(in: target)
                }

                Divider()
            }

            // Pull (with subtitle like Image #1)
            Button {
                model.pull(section: target, rebase: false)
            } label: {
                Text(String(localized: "Pull"))
                Text(pullSubtitle(for: target))
            }
            .disabled(!target.hasRemote)

            // Push (with subtitle like Image #1)
            Button {
                model.push(section: target)
            } label: {
                Text(String(localized: "Push"))
                Text(pushSubtitle(for: target))
            }
            .disabled(!target.hasRemote)

            // Fetch (with subtitle like Image #1)
            Button {
                model.fetch(section: target)
            } label: {
                Text(String(localized: "Fetch"))
                Text(String(localized: "Download remote updates without modifying local branches"))
            }
            .disabled(!target.hasRemote)

            Divider()

            // Stash Changes...
            Button(String(localized: "Stash Changes...")) {
                promptStashChanges(in: target)
            }
            .disabled(target.files.isEmpty)

            Divider()

            // Remote submenu
            Menu(String(localized: "Remote")) {
                Button(String(localized: "Pull (Merge)")) {
                    model.pull(section: target, rebase: false)
                }
                .disabled(!target.hasRemote)

                Button(String(localized: "Pull (Rebase)")) {
                    model.pull(section: target, rebase: true)
                }
                .disabled(!target.hasRemote)

                Button(String(localized: "Pull From...")) {
                    promptPullFrom(in: target)
                }
                .disabled(target.remotes.isEmpty)

                Button(String(localized: "Push To...")) {
                    promptPushTo(in: target)
                }
                .disabled(target.remotes.isEmpty)

                if !target.remotes.isEmpty {
                    Divider()
                    ForEach(target.remotes) { remote in
                        Menu(remote.name) {
                            Button(remote.url) {}
                                .disabled(true)
                            Divider()
                            Button(String(localized: "Change URL...")) {
                                promptEditRemote(remote, in: target)
                            }
                            Button(String(localized: "Remove Remote..."), role: .destructive) {
                                model.removeRemote(name: remote.name, in: target)
                            }
                        }
                    }
                }

                Divider()

                Button(String(localized: "Add Remote...")) {
                    promptAddRemote(in: target)
                }
            }

            // Commit submenu
            Menu(String(localized: "Commit")) {
                Button(isCommitComposerOpen ? String(localized: "Hide Commit Box") : String(localized: "Open Commit Box")) {
                    withAnimation(.easeOut(duration: 0.14)) {
                        isCommitComposerOpen.toggle()
                    }
                }

                Divider()

                Button(String(localized: "Commit")) {
                    triggerCommitFromMenu(push: false, syncAfter: false, in: target)
                }

                Button(String(localized: "Commit & Push")) {
                    triggerCommitFromMenu(push: true, syncAfter: false, in: target)
                }
                .disabled(!target.hasRemote)

                Button(String(localized: "Commit & Sync")) {
                    triggerCommitFromMenu(push: false, syncAfter: true, in: target)
                }
                .disabled(!target.hasRemote)

                Divider()

                Button {
                    toggleAmend(for: target)
                } label: {
                    HStack {
                        Text(String(localized: "Amend Last Commit"))
                        if commitAmend { Image(systemName: "checkmark") }
                    }
                }

                Button(String(localized: "Undo Last Commit")) {
                    Task {
                        if let msg = await model.undoLastCommit(in: target) {
                            commitMessage = msg
                            withAnimation(.easeOut(duration: 0.14)) {
                                isCommitComposerOpen = true
                            }
                        }
                    }
                }
                .disabled(target.lastCommit == nil)

                Button(String(localized: "Edit Last Commit Message...")) {
                    promptEditLastCommitMessage(in: target)
                }
                .disabled(target.lastCommit == nil)

                Divider()

                Button {
                    commitSignOff.toggle()
                } label: {
                    HStack {
                        Text(String(localized: "Sign Off (-s)"))
                        if commitSignOff { Image(systemName: "checkmark") }
                    }
                }

                Button {
                    commitNoVerify.toggle()
                } label: {
                    HStack {
                        Text(String(localized: "Skip Hooks (--no-verify)"))
                        if commitNoVerify { Image(systemName: "checkmark") }
                    }
                }
            }

            // Changes submenu
            Menu(String(localized: "Changes")) {
                if isStagingAreaMode {
                    Button(String(localized: "Stage All Changes")) {
                        model.setStaged(true, files: target.files, in: target)
                    }
                    .disabled(target.files.isEmpty)

                    Button(String(localized: "Unstage All Changes")) {
                        model.setStaged(false, files: target.files, in: target)
                    }
                    .disabled(!target.files.contains(where: \.isStaged))
                } else {
                    Button(String(localized: "Select All")) {
                        model.setStaged(true, files: target.files, in: target)
                    }
                    .disabled(target.files.isEmpty)

                    Button(String(localized: "Unselect All")) {
                        model.setStaged(false, files: target.files, in: target)
                    }
                    .disabled(!target.files.contains(where: \.isStaged))
                }

                Divider()

                Button(String(localized: "Discard All Changes..."), role: .destructive) {
                    model.revertFiles(target.files, in: target)
                }
                .disabled(target.files.isEmpty)
            }

            // Branch submenu
            Menu(String(localized: "Branch")) {
                Button(String(localized: "Switch Branch...")) {
                    openBranchPicker(for: target)
                }

                Button(String(localized: "New Branch...")) {
                    promptNewBranch(in: target)
                }

                if let branch = target.branch, branch != "HEAD" {
                    Button(String(localized: "Rename Current Branch...")) {
                        promptRenameBranch(branch, in: target)
                    }
                }

                Divider()

                Button(String(localized: "Show Log...")) {
                    openGitLogWindow()
                }
            }

            // Tag submenu
            Menu(String(localized: "Tag")) {
                Button(String(localized: "New Tag...")) {
                    promptNewTag(in: target)
                }

                if !target.tags.isEmpty {
                    Divider()
                    ForEach(target.tags.prefix(15), id: \.self) { tag in
                        Menu(tag) {
                            Button(String(localized: "Checkout Tag")) {
                                model.checkoutTag(tag, in: target)
                            }
                            Button(String(localized: "Push to Remote")) {
                                model.pushTag(tag, in: target)
                            }
                            .disabled(!target.hasRemote)
                            Button(String(localized: "Copy Tag Name")) {
                                copyToPasteboard(tag)
                            }
                            Divider()
                            Button(String(localized: "Delete Tag..."), role: .destructive) {
                                model.deleteTag(tag, remote: false, in: target)
                            }
                            Button(String(localized: "Delete from Remote..."), role: .destructive) {
                                model.deleteTag(tag, remote: true, in: target)
                            }
                            .disabled(!target.hasRemote)
                        }
                    }
                }
            }

            // Worktree submenu
            Menu(String(localized: "Worktree")) {
                Button(String(localized: "New Worktree...")) {
                    promptNewWorktree(in: target)
                }

                Button(String(localized: "Prune Stale Worktrees")) {
                    model.pruneWorktrees(in: target)
                }

                if !target.worktrees.isEmpty {
                    Divider()
                    let isRemote = model.remoteEndpoint != nil
                    ForEach(target.worktrees) { wt in
                        let label = wt.branch.map { "\(wt.name) (\($0))" } ?? wt.name
                        let openTabs = wt.isCurrent || wt.isMissing
                            ? []
                            : WincWorktreeTabLocator.openTabs(
                                matching: wt.path,
                                remoteEndpoint: model.remoteEndpoint
                            )
                        Menu(wt.isCurrent ? "✓ \(label)" : label) {
                            if !wt.isMissing {
                                if !openTabs.isEmpty {
                                    Button(String(localized: "Switch to Open Tab")) {
                                        openWorktree(wt, in: target, action: .newTab, forceNew: false)
                                    }
                                }
                                Button(String(localized: "Open in New Tab")) {
                                    openWorktree(wt, in: target, action: .newTab, forceNew: true)
                                }
                                Divider()
                            }
                            if !isRemote {
                                Button(String(localized: "Reveal in Finder")) {
                                    NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: wt.path)
                                }
                            }
                            Button(String(localized: "Copy Path")) {
                                copyToPasteboard(wt.path)
                            }
                            if !wt.isCurrent && !wt.isMain {
                                Divider()
                                Button(String(localized: "Remove Worktree..."), role: .destructive) {
                                    model.removeWorktree(wt, force: false, in: target)
                                }
                            }
                        }
                    }
                }
            }
        }

        // Repository submenu (available for both Git repos and non-repo folders)
        Menu(String(localized: "Repository")) {
            if let target, !target.isRepo, target.project.exists {
                Button(String(localized: "Initialize Repository")) {
                    model.initRepository(at: target.project.path)
                }
                Divider()
            }

            Button(String(localized: "Clone Repository...")) {
                promptCloneRepository(defaultParent: target?.project.path)
            }

            if let root = target?.worktreeRoot ?? target?.project.path {
                Divider()
                Button(String(localized: "Reveal in Finder")) {
                    NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: root)
                }
                Button(String(localized: "Copy Repository Path")) {
                    copyToPasteboard(root)
                }
            }
        }

        Divider()

        // View & Sort submenu
        Menu(String(localized: "View & Sort")) {
            Button {
                isTreeMode = false
            } label: {
                HStack {
                    Text(String(localized: "Flat List"))
                    if !isTreeMode { Image(systemName: "checkmark") }
                }
            }

            Button {
                isTreeMode = true
            } label: {
                HStack {
                    Text(String(localized: "Directory Tree"))
                    if isTreeMode { Image(systemName: "checkmark") }
                }
            }

            Divider()

            Button {
                isStagingAreaMode = false
            } label: {
                HStack {
                    Text(String(localized: "Change List"))
                    if !isStagingAreaMode { Image(systemName: "checkmark") }
                }
            }

            Button {
                isStagingAreaMode = true
            } label: {
                HStack {
                    Text(String(localized: "Staging Area"))
                    if isStagingAreaMode { Image(systemName: "checkmark") }
                }
            }

            Divider()

            Button {
                sortModeRaw = WincGitSortMode.path.rawValue
            } label: {
                HStack {
                    Text(String(localized: "Sort by Path"))
                    if sortMode == .path { Image(systemName: "checkmark") }
                }
            }

            Button {
                sortModeRaw = WincGitSortMode.name.rawValue
            } label: {
                HStack {
                    Text(String(localized: "Sort by Name"))
                    if sortMode == .name { Image(systemName: "checkmark") }
                }
            }

            Button {
                sortModeRaw = WincGitSortMode.status.rawValue
            } label: {
                HStack {
                    Text(String(localized: "Sort by Status"))
                    if sortMode == .status { Image(systemName: "checkmark") }
                }
            }

            Divider()

            Button(String(localized: "Expand All")) {
                withAnimation(.easeOut(duration: 0.12)) {
                    collapsedKeys.removeAll()
                }
            }

            Button(String(localized: "Collapse All")) {
                collapseAllSections()
            }
        }

        Divider()

        // Show Log (⌘9)
        Button(String(localized: "Show Log")) {
            openGitLogWindow()
        }
        .keyboardShortcut("9", modifiers: .command)
        .disabled(target?.isRepo != true)

        // Show Git Output
        Button(String(localized: "Show Git Output")) {
            WincGitOutputWindowController.shared.present(over: hostingWindow)
        }
    }

    private func pullSubtitle(for section: ProjectChangesScan) -> String {
        if let upstream = section.upstreamName, !upstream.isEmpty {
            return String(format: String(localized: "From %@ · merge"), upstream)
        }
        if let remote = section.remotes.first?.name {
            return String(format: String(localized: "From %@ · merge"), remote)
        }
        return String(localized: "No remote configured")
    }

    private func pushSubtitle(for section: ProjectChangesScan) -> String {
        if let upstream = section.upstreamName, !upstream.isEmpty {
            if section.ahead > 0 {
                return String(format: String(localized: "To %@ · %lld to push"), upstream, section.ahead)
            }
            return String(format: String(localized: "To %@, nothing to push"), upstream)
        }
        if let remote = section.remotes.first?.name {
            return String(format: String(localized: "Publish branch to %@"), remote)
        }
        return String(localized: "No remote configured")
    }

    // MARK: Branch & Sync Row (`⑂ feature/hfl_base v` ... `↓1 Pull ↓`)

    private func branchAndSyncRow(for section: ProjectChangesScan) -> some View {
        let isOpen = branchPicker.activeSectionID == section.id
        let isHovered = hoveredBranchButtonID == section.id
        return HStack(spacing: 6) {
            Button {
                openBranchPicker(for: section)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(isOpen || isHovered ? palette.text : palette.textMuted)
                    Text(section.branch ?? "HEAD")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(palette.text)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(isOpen || isHovered ? palette.textMuted : palette.textDim)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isOpen || isHovered ? palette.hoverBg : Color.clear)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(isOpen ? palette.border : Color.clear, lineWidth: 1)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering in
                if hovering {
                    hoveredBranchButtonID = section.id
                } else if hoveredBranchButtonID == section.id {
                    hoveredBranchButtonID = nil
                }
            }
            .background(WincBranchAnchorView { view in
                branchTriggerAnchors[section.id] = view
            })

            Spacer(minLength: 4)

            syncPill(for: section, compact: false)
        }
        .background(WincBranchAnchorView { view in
            branchRowAnchors[section.id] = view
        })
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
    }

    private var multiRepoSummaryBar: some View {
        let totalAdd = model.projectScans.reduce(0) { $0 + $1.totalAdditions }
        let totalDel = model.projectScans.reduce(0) { $0 + $1.totalDeletions }
        let dirtyRepos = model.projectScans.count(where: { !$0.files.isEmpty })
        return HStack(spacing: 6) {
            Image(systemName: "square.stack.3d.up")
                .font(.system(size: 10.5))
                .foregroundStyle(palette.textMuted)
            Text(String(
                format: String(localized: "%lld of %lld repos changed"),
                dirtyRepos,
                model.projectScans.count
            ))
            .font(.system(size: 11.5))
            .foregroundStyle(palette.textMuted)
            .lineLimit(1)
            Spacer(minLength: 4)
            if totalAdd > 0 || totalDel > 0 {
                HStack(spacing: 4) {
                    if totalAdd > 0 {
                        Text("+\(totalAdd)").foregroundStyle(palette.gitAdded)
                    }
                    if totalDel > 0 {
                        Text("-\(totalDel)").foregroundStyle(palette.gitDeleted)
                    }
                }
                .font(.system(size: 11, weight: .medium, design: .monospaced))
            }
            Text("\(model.totalChangedFiles)")
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(palette.textDim)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 5)
    }

    @ViewBuilder
    private func syncPill(for section: ProjectChangesScan, compact: Bool) -> some View {
        let isSyncing = model.syncingRepoIDs.contains(section.id)
        let didSucceed = model.syncSucceededRepoIDs.contains(section.id)
        let state = section.syncState

        if state != .noRemote || isSyncing || didSucceed {
            let labelText: String = {
                switch state {
                case .pull(let n):
                    return compact ? "↓\(n)" : String(format: String(localized: "↓%lld Pull"), n)
                case .push(let n):
                    return compact ? "↑\(n)" : String(format: String(localized: "↑%lld Push"), n)
                case .both(let a, let b):
                    return compact ? "↓\(b) ↑\(a)" : String(format: String(localized: "↓%lld ↑%lld Sync"), b, a)
                case .publish:
                    return compact ? "↑" : String(localized: "Publish")
                case .inSync, .noRemote:
                    return ""
                }
            }()

            let iconName: String = {
                if didSucceed { return "checkmark" }
                switch state {
                case .pull: return "arrow.down.to.line"
                case .push, .publish: return "arrow.up.to.line"
                case .both, .inSync, .noRemote: return "arrow.triangle.2.circlepath"
                }
            }()

            let isActionable = state != .inSync && state != .noRemote
            let tint: Color = didSucceed ? palette.gitAdded : (isActionable ? palette.accent : palette.textMuted)

            Button {
                model.sync(section: section)
            } label: {
                HStack(spacing: 4) {
                    if !labelText.isEmpty {
                        Text(labelText)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(tint)
                    }
                    if isSyncing {
                        ProgressView()
                            .controlSize(.mini)
                            .scaleEffect(0.75)
                    } else {
                        Image(systemName: iconName)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(tint)
                    }
                }
                .padding(.horizontal, labelText.isEmpty ? 5 : 7)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(isActionable && !compact ? palette.accent.opacity(0.08) : Color.clear)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isSyncing)
            .help(syncTooltip(for: state, upstream: section.upstreamName))
        }
    }

    private func syncTooltip(for state: GitSyncActionState, upstream: String?) -> String {
        let target = upstream ?? "origin"
        switch state {
        case .pull(let n):
            return String(format: String(localized: "Pull %lld commits from %@"), n, target)
        case .push(let n):
            return String(format: String(localized: "Push %lld commits to %@"), n, target)
        case .both(let a, let b):
            return String(format: String(localized: "Sync (%lld behind, %lld ahead) with %@"), b, a, target)
        case .publish:
            return String(localized: "Publish branch to remote")
        case .inSync, .noRemote:
            return String(localized: "Fetch remote updates")
        }
    }

    // MARK: Flat Virtualized Row Model (Zero Nested VStack / Zero AnyView Recursion)

    private enum WincChangesFlatRow: Identifiable {
        case operationBanner(id: String, section: ProjectChangesScan, operation: GitOperationState)
        case truncatedBanner(id: String, section: ProjectChangesScan)
        case repoHeader(
            id: String,
            collapseKey: String,
            section: ProjectChangesScan,
            isExpanded: Bool,
            checkState: WincCheckState,
            additions: Int,
            deletions: Int,
            files: [GitChangedFile]
        )
        case groupHeader(
            id: String,
            collapseKey: String,
            title: String,
            section: ProjectChangesScan,
            isExpanded: Bool,
            checkState: WincCheckState?,
            isStagedGroup: Bool?,
            isConflictGroup: Bool,
            additions: Int,
            deletions: Int,
            files: [GitChangedFile],
            indentPrefix: Int
        )
        case folder(
            id: String,
            collapseKey: String,
            name: String,
            fullPath: String,
            section: ProjectChangesScan,
            depth: Int,
            isExpanded: Bool,
            checkState: WincCheckState?,
            isStagedGroup: Bool?,
            descendantFiles: [GitChangedFile]
        )
        case file(
            id: String,
            file: GitChangedFile,
            section: ProjectChangesScan,
            depth: Int,
            showParentDir: Bool,
            isStagedGroup: Bool?
        )
        case cleanReposHeader(id: String, count: Int, isExpanded: Bool)
        case cleanRepoRow(id: String, scan: ProjectChangesScan)

        var id: String {
            switch self {
            case .operationBanner(let id, _, _),
                 .truncatedBanner(let id, _),
                 .repoHeader(let id, _, _, _, _, _, _, _),
                 .groupHeader(let id, _, _, _, _, _, _, _, _, _, _, _),
                 .folder(let id, _, _, _, _, _, _, _, _, _),
                 .file(let id, _, _, _, _, _),
                 .cleanReposHeader(let id, _, _),
                 .cleanRepoRow(let id, _):
                return id
            }
        }
    }

    private func sortedFiles(_ files: [GitChangedFile]) -> [GitChangedFile] {
        switch sortMode {
        case .path:
            return files.sorted {
                $0.path.localizedStandardCompare($1.path) == .orderedAscending
            }
        case .name:
            return files.sorted {
                let cmp = $0.fileName.localizedStandardCompare($1.fileName)
                if cmp != .orderedSame { return cmp == .orderedAscending }
                return $0.path.localizedStandardCompare($1.path) == .orderedAscending
            }
        case .status:
            return files.sorted {
                let lhsRank = statusSortRank($0)
                let rhsRank = statusSortRank($1)
                if lhsRank != rhsRank { return lhsRank < rhsRank }
                return $0.path.localizedStandardCompare($1.path) == .orderedAscending
            }
        }
    }

    private func statusSortRank(_ file: GitChangedFile) -> Int {
        switch file.diffReviewStatus {
        case .conflict: return 0
        case .added: return 1
        case .modified, .changed: return 2
        case .renamed, .copied: return 3
        case .deleted: return 4
        case .new: return 5
        }
    }

    private func appendFileGroupRows(
        for section: ProjectChangesScan,
        indentPrefix: Int,
        into rows: inout [WincChangesFlatRow]
    ) {
        if let op = section.operation {
            rows.append(.operationBanner(id: "op::\(section.id)", section: section, operation: op))
        }
        if section.isTruncated {
            rows.append(.truncatedBanner(id: "trunc::\(section.id)", section: section))
        }
        let visible = sortedFiles(filteredFiles(in: section))

        func appendGroup(
            title: String,
            groupKey: String,
            files: [GitChangedFile],
            isStagedGroup: Bool?,
            isConflictGroup: Bool = false
        ) {
            guard !files.isEmpty else { return }
            let isExpanded = !collapsedKeys.contains(groupKey)
            let groupCheck: WincCheckState? = (isStagingAreaMode || isConflictGroup) ? nil : checkState(for: files)
            var add = 0
            var del = 0
            for f in files {
                add += f.additions
                del += f.deletions
            }
            rows.append(.groupHeader(
                id: "grp::\(groupKey)",
                collapseKey: groupKey,
                title: title,
                section: section,
                isExpanded: isExpanded,
                checkState: groupCheck,
                isStagedGroup: isStagedGroup,
                isConflictGroup: isConflictGroup,
                additions: add,
                deletions: del,
                files: files,
                indentPrefix: indentPrefix
            ))
            guard isExpanded else { return }
            if isTreeMode {
                let flatTree = WincFileTreeBuilder.flatten(
                    items: files.map { (id: $0.id, path: $0.path, payload: $0) },
                    keyPrefix: groupKey,
                    baseDepth: indentPrefix,
                    collapsedKeys: collapsedKeys
                )
                for node in flatTree {
                    switch node {
                    case .folder(let id, let collapseKey, let name, let fullPath, let depth, let open, let descendants):
                        rows.append(.folder(
                            id: id,
                            collapseKey: collapseKey,
                            name: name,
                            fullPath: fullPath,
                            section: section,
                            depth: depth,
                            isExpanded: open,
                            checkState: (isStagingAreaMode || isConflictGroup) ? nil : checkState(for: descendants),
                            isStagedGroup: isStagedGroup,
                            descendantFiles: descendants
                        ))
                    case .file(let id, let depth, let file):
                        rows.append(.file(
                            id: id,
                            file: file,
                            section: section,
                            depth: depth,
                            showParentDir: false,
                            isStagedGroup: isStagedGroup
                        ))
                    }
                }
            } else {
                for file in files {
                    rows.append(.file(
                        id: "flat::\(groupKey)::\(file.id)",
                        file: file,
                        section: section,
                        depth: indentPrefix,
                        showParentDir: true,
                        isStagedGroup: isStagedGroup
                    ))
                }
            }
        }

        let conflicts = visible.filter(\.isConflict)
        let nonConflicts = visible.filter { !$0.isConflict }
        if !conflicts.isEmpty {
            appendGroup(
                title: String(localized: "Merge Conflicts"),
                groupKey: "\(section.id)::conflicts",
                files: conflicts,
                isStagedGroup: nil,
                isConflictGroup: true
            )
        }

        if isStagingAreaMode {
            let staged = nonConflicts.filter(\.isStaged)
            let unstaged = nonConflicts.filter { $0.hasUnstaged || $0.isUntracked || !$0.isStaged }
            appendGroup(
                title: String(localized: "Staged Changes"),
                groupKey: "\(section.id)::staged",
                files: staged,
                isStagedGroup: true
            )
            appendGroup(
                title: String(localized: "Changes"),
                groupKey: "\(section.id)::unstaged",
                files: unstaged,
                isStagedGroup: false
            )
        } else {
            let tracked = nonConflicts.filter { !$0.isUntracked }
            let untracked = nonConflicts.filter(\.isUntracked)
            appendGroup(
                title: String(localized: "Changes"),
                groupKey: "\(section.id)::changes",
                files: tracked,
                isStagedGroup: nil
            )
            appendGroup(
                title: String(localized: "Untracked Files"),
                groupKey: "\(section.id)::untracked",
                files: untracked,
                isStagedGroup: nil
            )
        }
    }

    private func buildSingleRepoRows(for section: ProjectChangesScan) -> [WincChangesFlatRow] {
        var rows: [WincChangesFlatRow] = []
        appendFileGroupRows(for: section, indentPrefix: 0, into: &rows)
        return rows
    }

    private func buildMultiRepoRows(
        dirtyScans: [ProjectChangesScan],
        quietScans: [ProjectChangesScan]
    ) -> [WincChangesFlatRow] {
        var rows: [WincChangesFlatRow] = []
        for section in dirtyScans {
            let key = "repo::\(section.id)"
            let isExpanded = !collapsedKeys.contains(key)
            let files = filteredFiles(in: section)
            let repoCheck = checkState(for: files)
            var add = 0
            var del = 0
            for f in files {
                add += f.additions
                del += f.deletions
            }
            rows.append(.repoHeader(
                id: key,
                collapseKey: key,
                section: section,
                isExpanded: isExpanded,
                checkState: repoCheck,
                additions: add,
                deletions: del,
                files: files
            ))
            if isExpanded {
                appendFileGroupRows(for: section, indentPrefix: 1, into: &rows)
            }
        }
        if !quietScans.isEmpty {
            rows.append(.cleanReposHeader(
                id: "clean-repos-header",
                count: quietScans.count,
                isExpanded: isCleanReposExpanded
            ))
            if isCleanReposExpanded {
                for scan in quietScans {
                    rows.append(.cleanRepoRow(id: "clean-repo::\(scan.id)", scan: scan))
                }
            }
        }
        return rows
    }

    // MARK: Main Changes List Body

    @ViewBuilder
    private var mainChangesBody: some View {
        if !model.didScan {
            emptyState(
                title: String(localized: "Reading changes"),
                detail: nil,
                systemImage: "arrow.triangle.branch",
                progress: true
            )
        } else if let single = singleDisplayScan {
            if !single.project.exists {
                emptyState(
                    title: String(localized: "Directory missing"),
                    detail: single.project.path,
                    systemImage: "exclamationmark.triangle"
                )
            } else if !single.isRepo {
                nonRepoEmptyState(for: single)
            } else if filteredFiles(in: single).isEmpty && single.operation == nil && !single.isTruncated {
                cleanRepoEmptyState(for: single)
            } else {
                let rows = buildSingleRepoRows(for: single)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(rows) { row in
                            renderFlatRow(row)
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                }
            }
        } else {
            // Multi-subrepo All Repositories stacked Winc view (single virtualized LazyVStack).
            let dirtyScans = model.projectScans.filter {
                $0.isRepo && (!filteredFiles(in: $0).isEmpty || $0.operation != nil || $0.isTruncated)
            }
            let quietScans = model.projectScans.filter {
                !$0.isRepo || (filteredFiles(in: $0).isEmpty && $0.operation == nil && !$0.isTruncated)
            }

            if dirtyScans.isEmpty && quietScans.allSatisfy({ !$0.isRepo }) {
                emptyState(
                    title: String(localized: "Not a Git repository"),
                    detail: model.displayPath,
                    systemImage: "folder"
                )
            } else {
                let rows = buildMultiRepoRows(dirtyScans: dirtyScans, quietScans: quietScans)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(rows) { row in
                            renderFlatRow(row)
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                }
            }
        }
    }

    @ViewBuilder
    private func renderFlatRow(_ row: WincChangesFlatRow) -> some View {
        switch row {
        case .operationBanner(_, let section, let op):
            operationBannerView(section: section, operation: op)

        case .truncatedBanner(_, _):
            truncatedBannerView

        case .repoHeader(_, let collapseKey, let section, let isExpanded, let repoCheckState, let add, let del, let files):
            multiSubrepoHeaderRow(
                collapseKey: collapseKey,
                section: section,
                isExpanded: isExpanded,
                repoCheckState: repoCheckState,
                add: add,
                del: del,
                files: files
            )
            .padding(.top, 3)

        case .groupHeader(_, let collapseKey, let title, let section, let isExpanded, let groupCheckState, let isStagedGroup, let isConflictGroup, let add, let del, let files, let indentPrefix):
            WincGroupHeaderRow(
                title: title,
                isExpanded: isExpanded,
                checkState: groupCheckState,
                additions: add,
                deletions: del,
                count: files.count,
                palette: palette,
                isConflictGroup: isConflictGroup,
                stageActionIsUnstage: isStagedGroup == true,
                onStageAction: isStagedGroup.map { staged in
                    { model.setStaged(!staged, files: files, in: section) }
                },
                onResolveAll: isConflictGroup ? {
                    model.openConflictResolver(in: section, over: hostingWindow)
                } : nil,
                onToggleExpand: { toggleCollapse(collapseKey) },
                onToggleCheck: groupCheckState.map { state in
                    {
                        let shouldStage = state != .checked
                        model.setStaged(shouldStage, files: files, in: section)
                    }
                },
                onRevertGroup: (isStagedGroup == true || isConflictGroup) ? nil : {
                    model.revertFiles(files, in: section)
                }
            )
            .padding(.leading, CGFloat(indentPrefix) * 8)

        case .folder(_, let collapseKey, let name, let fullPath, let section, let depth, let isOpen, let dirCheck, let isStagedGroup, let descendantFiles):
            let folderDragURL = URL(
                fileURLWithPath: section.worktreeRoot ?? section.project.path,
                isDirectory: true
            ).appendingPathComponent(fullPath, isDirectory: true).standardizedFileURL
            WincTreeFolderRow(
                name: name,
                depth: depth,
                isExpanded: isOpen,
                checkState: dirCheck,
                palette: palette,
                dragURL: folderDragURL,
                stageActionIsUnstage: isStagedGroup == true,
                onStageAction: isStagedGroup.map { staged in
                    { model.setStaged(!staged, files: descendantFiles, in: section) }
                },
                onRevert: isStagedGroup == true ? nil : {
                    model.revertFiles(descendantFiles, in: section)
                },
                onToggleExpand: { toggleCollapse(collapseKey) },
                onToggleCheck: dirCheck.map { state in
                    {
                        let shouldStage = state != .checked
                        model.setStaged(shouldStage, files: descendantFiles, in: section)
                    }
                }
            )
            .help(fullPath)

        case .file(_, let file, let section, let depth, let showParentDir, let isStagedGroup):
            liveFileRow(file, in: section, depth: depth, showParentDir: showParentDir, isStagedGroup: isStagedGroup)

        case .cleanReposHeader(_, let count, let isExpanded):
            Button {
                withAnimation(.easeOut(duration: 0.12)) {
                    isCleanReposExpanded.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(palette.textDim)
                        .frame(width: 12)
                    Text(String(localized: "Clean Repositories"))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(palette.textMuted)
                    Spacer()
                    Text("\(count)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.textDim)
                }
                .padding(.horizontal, 8)
                .frame(height: 26)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.top, 4)

        case .cleanRepoRow(_, let scan):
            Button {
                if scan.isRepo {
                    model.focusedProjectID = scan.id
                }
            } label: {
                HStack(spacing: 6) {
                    Text(scan.project.name)
                        .font(.system(size: 12))
                        .foregroundStyle(palette.textMuted)
                        .lineLimit(1)
                    if let branch = scan.branch {
                        Text(branch)
                            .font(.system(size: 10.5))
                            .foregroundStyle(palette.textDim)
                            .lineLimit(1)
                    }
                    Spacer()
                    if !scan.project.exists {
                        Text(String(localized: "Missing"))
                            .font(.system(size: 10))
                            .foregroundStyle(Color.orange)
                    } else if !scan.isRepo {
                        Text(String(localized: "Not Git"))
                            .font(.system(size: 10))
                            .foregroundStyle(palette.textDim)
                    } else {
                        syncPill(for: scan, compact: true)
                    }
                }
                .padding(.leading, 22)
                .padding(.trailing, 8)
                .frame(height: 24)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .lazyAppKitContextMenu {
                makeProjectContextMenu(for: scan)
            }
            .help(scan.project.path)
        }
    }

    // MARK: Winc Operation & Truncation Banners

    private func operationBannerView(
        section: ProjectChangesScan,
        operation: GitOperationState
    ) -> some View {
        let unresolvedCount = section.unresolvedConflictPaths.count
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(palette.gitConflict)
                Text(operation.label)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(palette.text)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if unresolvedCount > 0 {
                    Text(String(format: String(localized: "%lld unresolved"), unresolvedCount))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(palette.gitDeleted)
                }
            }

            HStack(spacing: 5) {
                if unresolvedCount > 0 {
                    Button {
                        model.openConflictResolver(in: section, over: hostingWindow)
                    } label: {
                        HStack(spacing: 3.5) {
                            Image(systemName: "arrow.triangle.merge")
                                .font(.system(size: 9.5, weight: .semibold))
                            Text(String(localized: "Resolve Conflicts…"))
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                                .fill(palette.accentFill)
                        )
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    model.continueOperation(in: section)
                } label: {
                    Text(String(localized: "Continue"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                                .fill(unresolvedCount > 0 ? palette.textDim.opacity(0.45) : palette.accentFill)
                        )
                }
                .buttonStyle(.plain)
                .disabled(unresolvedCount > 0)

                if operation.canSkip {
                    Button {
                        model.skipOperation(in: section)
                    } label: {
                        Text(String(localized: "Skip"))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.text)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(
                                RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                                    .fill(palette.hoverBg)
                            )
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    model.abortOperation(in: section)
                } label: {
                    Text(String(localized: "Abort"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.gitDeleted)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                                .fill(palette.gitDeleted.opacity(0.12))
                        )
                }
                .buttonStyle(.plain)

                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(palette.gitConflict.opacity(palette.isDark ? 0.12 : 0.08))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(palette.gitConflict.opacity(0.28), lineWidth: 0.75)
                )
        )
        .padding(.vertical, 2)
    }

    private var truncatedBannerView: some View {
        HStack(spacing: 6) {
            Image(systemName: "info.circle.fill")
                .font(.system(size: 10.5))
                .foregroundStyle(Color.orange)
            Text(String(format: String(localized: "Showing first %lld changes"), ChangesSidebarModel.statusLimit))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.textMuted)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.orange.opacity(palette.isDark ? 0.12 : 0.08))
        )
        .padding(.vertical, 2)
    }

    // MARK: Multi-Subrepo Header Row

    private func multiSubrepoHeaderRow(
        collapseKey: String,
        section: ProjectChangesScan,
        isExpanded: Bool,
        repoCheckState: WincCheckState,
        add: Int,
        del: Int,
        files: [GitChangedFile]
    ) -> some View {
        HStack(spacing: 6) {
            Button {
                toggleCollapse(collapseKey)
            } label: {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(palette.textDim)
                    .frame(width: 12, height: 18)
            }
            .buttonStyle(.plain)

            WincTriStateCheckbox(state: repoCheckState, palette: palette) {
                let shouldStage = repoCheckState != .checked
                model.setStaged(shouldStage, files: files, in: section)
            }

            Button {
                toggleCollapse(collapseKey)
            } label: {
                Text(section.project.name)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(palette.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .buttonStyle(.plain)

            if let branch = section.branch, !branch.isEmpty {
                let isPickerOpen = branchPicker.activeSectionID == section.id
                Button {
                    openBranchPicker(for: section)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.system(size: 8.5))
                        Text(branch)
                            .font(.system(size: 10.5))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .foregroundStyle(isPickerOpen ? palette.text : palette.textMuted)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1.5)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(isPickerOpen ? palette.selectedBg : palette.hoverBg)
                    )
                }
                .buttonStyle(.plain)
                .background(WincBranchAnchorView { view in
                    branchTriggerAnchors[section.id] = view
                })
            }

            Spacer(minLength: 4)

            syncPill(for: section, compact: true)

            if add > 0 || del > 0 {
                HStack(spacing: 3) {
                    if add > 0 {
                        Text("+\(add)").foregroundStyle(palette.gitAdded.opacity(0.9))
                    }
                    if del > 0 {
                        Text("-\(del)").foregroundStyle(palette.gitDeleted.opacity(0.9))
                    }
                }
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .fixedSize()
            }

            Text("\(files.count)")
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(palette.textDim)
                .frame(minWidth: 14, alignment: .trailing)
        }
        .padding(.horizontal, 6)
        .frame(height: 28)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(section.project.isPrimary ? palette.accent.opacity(0.07) : palette.cardBg)
        )
        .background(WincBranchAnchorView { view in
            branchRowAnchors[section.id] = view
        })
        .contentShape(Rectangle())
        .help(section.project.path)
        .lazyAppKitContextMenu {
            makeProjectContextMenu(for: section)
        }
    }

    @MainActor
    private func makeProjectContextMenu(for scan: ProjectChangesScan) -> NSMenu {
        if model.remoteEndpoint == nil {
            return WorkspaceProjectAppKitMenuBuilder.makeProjectMenu(
                target: projectMenuTarget(for: scan)
            )
        }
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
            title: String(localized: "Copy Repository Path"),
            symbol: "doc.on.doc"
        ) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(scan.project.path, forType: .string)
        })
        menu.addItem(WorkspaceProjectAppKitMenuBuilder.makeActionItem(
            title: String(localized: "Refresh"),
            symbol: "arrow.clockwise"
        ) {
            model.refresh()
        })
        return menu
    }

    private func liveFileRow(
        _ file: GitChangedFile,
        in section: ProjectChangesScan,
        depth: Int,
        showParentDir: Bool,
        isStagedGroup: Bool?
    ) -> some View {
        let entryID = model.entryID(for: file, in: section)
        let rowCheckState: WincCheckState? = {
            if isStagingAreaMode || file.isConflict { return nil }
            if file.isStaged && file.hasUnstaged { return .mixed }
            return file.isStaged ? .checked : .unchecked
        }()

        let isSelected: Bool
        let isDirty: Bool
        let isLoading: Bool
        let searchPattern: AgentSessionSearchPattern?
        let matchCount: Int
        let sizeLabel: String?
        let sizeIsLarge: Bool

        switch mode {
        case .sidebar:
            isSelected = model.selectedEntryID == entryID
            isDirty = false
            isLoading = false
            searchPattern = nil
            matchCount = 0
            sizeLabel = nil
            sizeIsLarge = false
        case .diffReview(
            let selectedID,
            let dirtyEntryID,
            let loadingIDs,
            let pattern,
            let matchCounts,
            _,
            let fileSizesByID,
            _
        ):
            isSelected = selectedID == entryID
            isDirty = dirtyEntryID == entryID
            isLoading = loadingIDs.contains(entryID)
            searchPattern = pattern
            matchCount = matchCounts[entryID] ?? 0
            if let bytes = fileSizesByID[entryID], bytes > 0 {
                sizeLabel = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
                sizeIsLarge = bytes > 16 * 1024 * 1024
            } else {
                sizeLabel = nil
                sizeIsLarge = false
            }
        }

        let dragURL = URL(
            fileURLWithPath: section.worktreeRoot ?? section.project.path,
            isDirectory: true
        ).appendingPathComponent(file.repoRelativePath).standardizedFileURL

        let ext = (file.fileName as NSString).pathExtension
        let parentDirRaw = (file.repoRelativePath as NSString).deletingLastPathComponent
        let parentDirForIgnore = (!parentDirRaw.isEmpty && parentDirRaw != ".") ? parentDirRaw : nil

        let stageAction: (() -> Void)? = isStagedGroup.map { staged in
            { model.setStaged(!staged, files: [file], in: section) }
        }
        let allowRevert = !file.isConflict && isStagedGroup != true

        return WincGitFileRowView(
            fileName: file.fileName,
            compactParentDir: showParentDir ? file.compactParentDirectory : nil,
            fullPathTooltip: file.path,
            statusLetter: file.wincStatusLetter,
            statusColor: palette.statusColor(for: file.diffReviewStatus),
            isDeleted: file.diffReviewStatus == .deleted,
            additions: file.additions,
            deletions: file.deletions,
            fileSizeLabel: sizeLabel,
            fileSizeIsLarge: sizeIsLarge,
            checkState: rowCheckState,
            isSelected: isSelected,
            isDirty: isDirty,
            isLoading: isLoading,
            searchMatchCount: matchCount,
            searchPattern: searchPattern,
            indentDepth: depth,
            palette: palette,
            dragURL: dragURL,
            stageActionIsUnstage: isStagedGroup == true,
            onStageAction: stageAction,
            onStashFile: {
                promptStashFiles([file], in: section)
            },
            onAddToGitIgnore: { kind in
                model.addToGitIgnore(file: file, kind: kind, in: section)
            },
            gitIgnoreExtension: ext.isEmpty ? nil : ext,
            gitIgnoreParentDir: parentDirForIgnore,
            onCopyAbsolutePath: {
                copyToPasteboard(dragURL.path)
            },
            onResolveConflicts: file.isConflict ? {
                model.openConflictResolver(for: file, in: section, over: hostingWindow)
            } : nil,
            onAcceptOurs: file.isConflict ? {
                model.acceptConflictOurs(file: file, in: section)
            } : nil,
            onAcceptTheirs: file.isConflict ? {
                model.acceptConflictTheirs(file: file, in: section)
            } : nil,
            onMarkResolved: file.isConflict ? {
                model.markConflictResolved(file: file, in: section)
            } : nil,
            onViewDiff: file.isConflict ? {
                model.selectedEntryID = entryID
                switch mode {
                case .sidebar(let openDiff):
                    openDiff(file, section)
                case .diffReview(_, _, _, _, _, _, _, let onSelectEntryID):
                    onSelectEntryID(entryID)
                }
            } : nil,
            onSelect: {
                model.selectedEntryID = entryID
                switch mode {
                case .sidebar(let openDiff):
                    if file.isConflict {
                        model.openConflictResolver(for: file, in: section, over: hostingWindow)
                    } else {
                        openDiff(file, section)
                    }
                case .diffReview(_, _, _, _, _, _, _, let onSelectEntryID):
                    onSelectEntryID(entryID)
                }
            },
            onToggleCheck: rowCheckState == nil ? nil : {
                model.toggleStage(file: file, in: section)
            },
            onOpenFile: {
                model.openFileInPreview(file, in: section, over: hostingWindow)
            },
            onRevert: allowRevert ? {
                model.revertFiles([file], in: section)
            } : nil,
            onRevealInFinder: {
                model.revealInFinder(file, in: section)
            },
            onCopyPath: {
                copyToPasteboard(file.path)
            }
        )
    }

    // MARK: Undo Last Commit Bar (Winc Unpushed Commit Banner)

    private func undoLastCommitBar(for section: ProjectChangesScan, commit: GitLastCommitInfo) -> some View {
        VStack(spacing: 0) {
            Rectangle().fill(palette.border).frame(height: 1)
            HStack(spacing: 6) {
                Image(systemName: "arrow.uturn.backward.circle")
                    .font(.system(size: 11))
                    .foregroundStyle(palette.textMuted)
                Text(commit.subject)
                    .font(.system(size: 11))
                    .foregroundStyle(palette.textMuted)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

                WincRowMiniActionButton(
                    systemName: "pencil",
                    help: String(localized: "Edit Last Commit Message..."),
                    palette: palette
                ) {
                    promptEditLastCommitMessage(in: section)
                }

                Button {
                    Task {
                        if let msg = await model.undoLastCommit(in: section) {
                            commitMessage = msg
                            withAnimation(.easeOut(duration: 0.14)) {
                                isCommitComposerOpen = true
                            }
                        }
                    }
                } label: {
                    Text(String(localized: "Undo"))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.accent)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(palette.accent.opacity(0.12))
                        )
                }
                .buttonStyle(.plain)
                .help(String(localized: "Undo Last Commit"))
            }
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(palette.cardBg)
        }
    }

    // MARK: Commit History Footer Drawer

    private var historyFooterDrawer: some View {
        let items = aggregatedRecentCommits
        return VStack(alignment: .leading, spacing: 0) {
            Rectangle().fill(palette.border).frame(height: 1)

            Button {
                withAnimation(.easeOut(duration: 0.14)) {
                    isHistoryExpanded.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isHistoryExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(palette.textDim)
                        .frame(width: 12)
                    Text(String(localized: "Recent Commits"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.textMuted)
                    Spacer()
                    Text("\(items.count)")
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(palette.textDim)
                }
                .padding(.horizontal, 12)
                .frame(height: 30)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isHistoryExpanded {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(items, id: \.commit.id) { pair in
                            WincCommitHistoryRowView(
                                commit: pair.commit,
                                palette: palette,
                                onInspect: {
                                    model.openCommitDiff(pair.commit, in: pair.section, over: hostingWindow)
                                },
                                onCopyHash: {
                                    copyToPasteboard(pair.commit.oid)
                                }
                            )
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.bottom, 6)
                }
                .frame(maxHeight: 165)
            }
        }
        .background(palette.sidebarBg)
    }

    // MARK: Worktrees Footer Drawer

    private var worktreesFooterDrawer: some View {
        let items = aggregatedWorktrees
        let distinctSectionCount = Set(items.map(\.section.id)).count
        let showRepoBadge = isShowingAllSubrepos && distinctSectionCount > 1
        let isRemote = model.remoteEndpoint != nil
        let gitRepoScans = model.projectScans.filter(\.isRepo)

        return VStack(alignment: .leading, spacing: 0) {
            Rectangle().fill(palette.border).frame(height: 1)

            HStack(spacing: 0) {
                Button {
                    withAnimation(.easeOut(duration: 0.14)) {
                        isWorktreesExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isWorktreesExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(palette.textDim)
                            .frame(width: 12)
                        Text(String(localized: "Worktrees"))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(palette.textMuted)
                        Spacer()
                        Text("\(items.count)")
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(palette.textDim)
                    }
                    .padding(.leading, 12)
                    .padding(.trailing, 6)
                    .frame(height: 30)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if let target = singleDisplayScan, target.isRepo {
                    WincRowMiniActionButton(
                        systemName: "plus",
                        help: String(localized: "New Worktree..."),
                        palette: palette
                    ) {
                        promptNewWorktree(in: target)
                    }
                    .padding(.trailing, 8)
                } else if isShowingAllSubrepos, !gitRepoScans.isEmpty {
                    Menu {
                        ForEach(gitRepoScans) { repoScan in
                            Button(repoScan.project.name) {
                                promptNewWorktree(in: repoScan)
                            }
                        }
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(palette.textMuted)
                            .frame(width: 20, height: 20)
                            .contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help(String(localized: "New Worktree..."))
                    .padding(.trailing, 8)
                }
            }

            if isWorktreesExpanded {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(items, id: \.worktree.id) { pair in
                            let openTabs = pair.worktree.isCurrent || pair.worktree.isMissing
                                ? []
                                : WincWorktreeTabLocator.openTabs(
                                    matching: pair.worktree.path,
                                    remoteEndpoint: model.remoteEndpoint
                                )
                            let isOpenElsewhere = !openTabs.isEmpty
                            WincWorktreeRowView(
                                worktree: pair.worktree,
                                repoBadgeName: showRepoBadge ? pair.section.project.name : nil,
                                isOpenElsewhere: isOpenElsewhere,
                                isRemote: isRemote,
                                palette: palette,
                                onPrimaryTap: {
                                    guard !pair.worktree.isCurrent else { return }
                                    openWorktree(
                                        pair.worktree,
                                        in: pair.section,
                                        action: .newTab,
                                        forceNew: false
                                    )
                                },
                                onSwitchToTab: isOpenElsewhere ? {
                                    openWorktree(
                                        pair.worktree,
                                        in: pair.section,
                                        action: .newTab,
                                        forceNew: false
                                    )
                                } : nil,
                                onOpenInAction: { action in
                                    openWorktree(
                                        pair.worktree,
                                        in: pair.section,
                                        action: action,
                                        forceNew: true
                                    )
                                },
                                onLaunchAgent: isRemote ? nil : { agent in
                                    openWorktree(
                                        pair.worktree,
                                        in: pair.section,
                                        action: .newTab,
                                        forceNew: true,
                                        launchOption: .agent(agent)
                                    )
                                },
                                onReveal: isRemote ? nil : {
                                    NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: pair.worktree.path)
                                },
                                onCopyPath: {
                                    copyToPasteboard(pair.worktree.path)
                                },
                                onRemove: (pair.worktree.isCurrent || pair.worktree.isMain) ? nil : {
                                    model.removeWorktree(pair.worktree, force: false, in: pair.section)
                                }
                            )
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.bottom, 6)
                }
                .frame(maxHeight: 160)
            }
        }
        .background(palette.sidebarBg)
    }

    // MARK: Stashes Footer Drawer (`> Stashes   7`)

    private var stashesFooterDrawer: some View {
        let items = aggregatedStashes
        return VStack(alignment: .leading, spacing: 0) {
            Rectangle()
                .fill(palette.border)
                .frame(height: 1)

            HStack(spacing: 0) {
                Button {
                    withAnimation(.easeOut(duration: 0.14)) {
                        isStashesExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isStashesExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(palette.textDim)
                            .frame(width: 12)
                        Text(String(localized: "Stashes"))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(palette.textMuted)
                        Spacer()
                        Text("\(items.count)")
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(palette.textDim)
                    }
                    .padding(.leading, 12)
                    .padding(.trailing, 6)
                    .frame(height: 30)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if let target = activeTargetScan, target.isRepo, !target.files.isEmpty {
                    WincRowMiniActionButton(
                        systemName: "plus",
                        help: String(localized: "Stash Changes..."),
                        palette: palette
                    ) {
                        promptStashChanges(in: target)
                    }
                    .padding(.trailing, 8)
                }
            }

            if isStashesExpanded {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(items, id: \.stash.id) { pair in
                            WincStashRowView(
                                stash: pair.stash,
                                repoBadgeName: isShowingAllSubrepos ? pair.section.project.name : nil,
                                palette: palette,
                                onInspect: {
                                    model.openStashDiff(pair.stash, in: pair.section, over: hostingWindow)
                                },
                                onApply: {
                                    model.applyStash(pair.stash, in: pair.section, pop: false)
                                },
                                onPop: {
                                    model.applyStash(pair.stash, in: pair.section, pop: true)
                                },
                                onDrop: {
                                    model.dropStash(pair.stash, in: pair.section)
                                }
                            )
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.bottom, 6)
                }
                .frame(maxHeight: 170)
            }
        }
        .background(palette.sidebarBg)
    }

    // MARK: Winc Split Commit Composer (`Commit | v`)

    private func commitComposerCard(for section: ProjectChangesScan) -> some View {
        let canCommit = !commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isCommitting
        let firstLineLength = commitMessage.split(separator: "\n", omittingEmptySubsequences: false).first?.count ?? 0
        return VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .bottomTrailing) {
                TextField(
                    String(localized: "Commit message..."),
                    text: $commitMessage,
                    axis: .vertical
                )
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .foregroundStyle(palette.text)
                .lineLimit(2...6)
                .padding(7)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(palette.popupBg)
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .stroke(palette.border, lineWidth: 1)
                        )
                )

                if firstLineLength > 50 {
                    Text("\(firstLineLength)/72")
                        .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(firstLineLength > 72 ? Color.orange : palette.textDim)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .padding(4)
                }
            }

            HStack(spacing: 6) {
                Button {
                    toggleAmend(for: section)
                } label: {
                    HStack(spacing: 4) {
                        WincTriStateCheckbox(
                            state: commitAmend ? .checked : .unchecked,
                            palette: palette,
                            action: { toggleAmend(for: section) }
                        )
                        Text(String(localized: "Amend"))
                            .font(.system(size: 11))
                            .foregroundStyle(palette.textMuted)
                    }
                }
                .buttonStyle(.plain)

                if commitSignOff {
                    Text(verbatim: "-s")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(palette.accent)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(RoundedRectangle(cornerRadius: 3).fill(palette.accent.opacity(0.14)))
                }
                if commitNoVerify {
                    Text(verbatim: "--no-verify")
                        .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(Color.orange)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(RoundedRectangle(cornerRadius: 3).fill(Color.orange.opacity(0.14)))
                }

                Spacer(minLength: 4)

                // Winc Split Commit Button (`Commit | v`)
                HStack(spacing: 0) {
                    Button {
                        performCommit(push: false, syncAfter: false, in: section)
                    } label: {
                        Text(isCommitting
                             ? String(localized: "Committing...")
                             : (commitAmend ? String(localized: "Amend") : String(localized: "Commit")))
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(canCommit ? Color.white : palette.accent.opacity(0.6))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!canCommit)
                    .keyboardShortcut(.return, modifiers: .command)
                    .help(
                        ShortcutTooltipFormatter.tooltip(
                            commitAmend ? String(localized: "Amend") : String(localized: "Commit"),
                            shortcut: "⌘⏎"
                        )
                    )
                    .commandShortcutOverlayBadge(
                        "⌘⏎",
                        style: .overlay,
                        alignment: .topTrailing,
                        compact: true,
                        offset: CGSize(width: 4, height: -8),
                        isEnabled: canCommit
                    )

                    Rectangle()
                        .fill(Color.white.opacity(canCommit ? 0.22 : 0.08))
                        .frame(width: 1, height: 14)

                    Menu {
                        Button(String(localized: "Commit")) {
                            performCommit(push: false, syncAfter: false, in: section)
                        }
                        .disabled(!canCommit)

                        Button(String(localized: "Commit & Push")) {
                            performCommit(push: true, syncAfter: false, in: section)
                        }
                        .disabled(!canCommit || !section.hasRemote)

                        Button(String(localized: "Commit & Sync")) {
                            performCommit(push: false, syncAfter: true, in: section)
                        }
                        .disabled(!canCommit || !section.hasRemote)

                        Divider()

                        Button {
                            toggleAmend(for: section)
                        } label: {
                            HStack {
                                Text(String(localized: "Amend Last Commit"))
                                if commitAmend { Image(systemName: "checkmark") }
                            }
                        }

                        Button {
                            commitSignOff.toggle()
                        } label: {
                            HStack {
                                Text(String(localized: "Sign Off (-s)"))
                                if commitSignOff { Image(systemName: "checkmark") }
                            }
                        }

                        Button {
                            commitNoVerify.toggle()
                        } label: {
                            HStack {
                                Text(String(localized: "Skip Hooks (--no-verify)"))
                                if commitNoVerify { Image(systemName: "checkmark") }
                            }
                        }
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(canCommit ? Color.white : palette.accent.opacity(0.6))
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .frame(width: 22, height: 22)
                }
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(canCommit ? palette.accentFill : palette.accent.opacity(0.14))
                )
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    // MARK: Empty States & Helpers

    private func nonRepoEmptyState(for section: ProjectChangesScan) -> some View {
        VStack(spacing: 10) {
            Spacer()
            Image(systemName: "folder")
                .font(.system(size: 24))
                .foregroundStyle(palette.textDim)
            Text(String(localized: "Not a Git repository"))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(palette.text)
            Text(section.relativeDisplayPath)
                .font(.system(size: 11))
                .foregroundStyle(palette.textMuted)
                .multilineTextAlignment(.center)
                .padding(.horizontal)

            VStack(spacing: 6) {
                Button {
                    model.initRepository(at: section.project.path)
                } label: {
                    Text(String(localized: "Initialize Repository"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color.white)
                        .frame(maxWidth: 180)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(palette.accentFill)
                        )
                }
                .buttonStyle(.plain)

                Button {
                    promptCloneRepository(defaultParent: section.project.path)
                } label: {
                    Text(String(localized: "Clone Repository..."))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.text)
                        .frame(maxWidth: 180)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(palette.hoverBg)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .strokeBorder(palette.border, lineWidth: 1)
                                )
                        )
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 4)

            Spacer()
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func cleanRepoEmptyState(for section: ProjectChangesScan) -> some View {
        VStack(spacing: 8) {
            Spacer()
            Image(systemName: "checkmark.seal")
                .font(.system(size: 24))
                .foregroundStyle(palette.textDim)
            Text(String(localized: "Workspace clean"))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(palette.text)
            if let upstream = section.upstreamName {
                Text(upstream)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(palette.textDim)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if section.syncState != .inSync && section.syncState != .noRemote {
                Button {
                    model.sync(section: section)
                } label: {
                    let label: String = switch section.syncState {
                    case .pull(let n): String(format: String(localized: "Pull %lld commits"), n)
                    case .push(let n): String(format: String(localized: "Push %lld commits"), n)
                    case .both: String(localized: "Sync with remote")
                    case .publish: String(localized: "Publish Branch")
                    default: String(localized: "Sync")
                    }
                    Text(label)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(palette.accentFill)
                        )
                }
                .buttonStyle(.plain)
                .padding(.top, 4)
            }
            Spacer()
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func emptyState(
        title: String,
        detail: String?,
        systemImage: String,
        progress: Bool = false
    ) -> some View {
        VStack(spacing: 8) {
            Spacer()
            if progress {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: systemImage)
                    .font(.system(size: 24))
                    .foregroundStyle(palette.textDim)
            }
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(palette.text)
            if let detail {
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(palette.textMuted)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func toastBanner(message: String, isError: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .font(.system(size: 10.5))
                .foregroundStyle(isError ? palette.gitDeleted : palette.gitAdded)
            Text(message)
                .font(.system(size: 11))
                .foregroundStyle(palette.text)
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background((isError ? palette.gitDeleted : palette.gitAdded).opacity(0.12))
    }

    private func filteredFiles(in section: ProjectChangesScan) -> [GitChangedFile] {
        guard case .diffReview(_, _, _, _, _, let visibleEntryIDs, _, _) = mode,
              let visibleEntryIDs else {
            return section.files
        }
        return section.files.filter { file in
            visibleEntryIDs.contains(model.entryID(for: file, in: section))
        }
    }

    private func checkState(for files: [GitChangedFile]) -> WincCheckState {
        guard !files.isEmpty else { return .unchecked }
        let fullyStagedCount = files.count(where: { $0.isStaged && !$0.hasUnstaged })
        let anyStaged = files.contains(where: \.isStaged)
        if fullyStagedCount == files.count { return .checked }
        if anyStaged { return .mixed }
        return .unchecked
    }

    private func toggleCollapse(_ key: String) {
        withAnimation(.easeOut(duration: 0.12)) {
            if collapsedKeys.contains(key) {
                collapsedKeys.remove(key)
            } else {
                collapsedKeys.insert(key)
            }
        }
    }

    private func openBranchPicker(for section: ProjectChangesScan) {
        branchPicker.toggle(
            for: section,
            model: model,
            rowAnchorView: branchRowAnchors[section.id],
            triggerAnchorView: branchTriggerAnchors[section.id],
            parentWindow: hostingWindow
        )
    }

    private var allGitLogRepos: [GitLogRepository] {
        model.projectScans.filter(\.isRepo).map { scan in
            let root = scan.worktreeRoot ?? scan.project.path
            return GitLogRepository(id: scan.id, name: scan.project.name, path: root)
        }
    }

    private func projectMenuTarget(for section: ProjectChangesScan) -> WorkspaceProjectMenuTarget {
        let primaryRootURL = model.projectScans.first(where: { $0.project.isPrimary })?.project.url
        let subProjectAdd: WorkspaceSubProjectAddContext? = {
            guard section.project.isPrimary, let rootURL = primaryRootURL else { return nil }
            return WorkspaceSubProjectAddContext(
                workspaceRootURL: rootURL,
                onAdded: { _ in model.refresh() }
            )
        }()
        let subProjectRename: WorkspaceSubProjectRenameContext? = {
            guard !section.project.isPrimary, let rootURL = primaryRootURL else { return nil }
            return WorkspaceSubProjectRenameContext(
                project: section.project,
                workspaceRootURL: rootURL,
                onRenamed: { model.refresh() }
            )
        }()
        let subProjectRemove: WorkspaceSubProjectRemoveContext? = {
            guard !section.project.isPrimary, let rootURL = primaryRootURL else { return nil }
            return WorkspaceSubProjectRemoveContext(
                project: section.project,
                workspaceRootURL: rootURL,
                onRemoved: { model.refresh() }
            )
        }()
        return WorkspaceProjectMenuTarget(
            project: section.project,
            gitContext: .init(
                isRepoOverride: section.isRepo,
                repos: allGitLogRepos
            ),
            anchorWindow: hostingWindow,
            subProjectAdd: subProjectAdd,
            subProjectRename: subProjectRename,
            subProjectRemove: subProjectRemove
        )
    }

    private func openGitLogWindow() {
        let repoScans = model.projectScans.filter { $0.isRepo }
        guard let target = (singleDisplayScan?.isRepo == true ? singleDisplayScan : nil) ?? repoScans.first else {
            return
        }
        let allRepos: [GitLogRepository] = repoScans.map { scan in
            let root = scan.worktreeRoot ?? scan.project.path
            return GitLogRepository(id: scan.id, name: scan.project.name, path: root)
        }
        let activeRoot = target.worktreeRoot ?? target.project.path
        let activeRepo = GitLogRepository(id: target.id, name: target.project.name, path: activeRoot)
        GitLogWindowController.shared.present(
            activeRepo: activeRepo,
            allRepos: allRepos,
            over: hostingWindow
        )
    }

    private func performCommit(push: Bool, syncAfter: Bool = false, in section: ProjectChangesScan) {
        guard !isCommitting else { return }
        isCommitting = true
        let msg = commitMessage
        let amend = commitAmend
        let signOff = commitSignOff
        let noVerify = commitNoVerify
        Task {
            let ok = await model.commit(
                message: msg,
                amend: amend,
                push: push,
                syncAfter: syncAfter,
                signOff: signOff,
                noVerify: noVerify,
                in: section
            )
            isCommitting = false
            if ok {
                commitMessage = ""
                commitAmend = false
                withAnimation(.easeOut(duration: 0.14)) {
                    isCommitComposerOpen = false
                }
            }
        }
    }

    private func triggerCommitFromMenu(push: Bool, syncAfter: Bool, in section: ProjectChangesScan) {
        let trimmed = commitMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            withAnimation(.easeOut(duration: 0.14)) {
                isCommitComposerOpen = true
            }
            return
        }
        performCommit(push: push, syncAfter: syncAfter, in: section)
    }

    private func toggleAmend(for section: ProjectChangesScan) {
        commitAmend.toggle()
        if commitAmend {
            if commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               let lastMsg = section.lastCommit?.fullMessage, !lastMsg.isEmpty {
                commitMessage = lastMsg
            }
            withAnimation(.easeOut(duration: 0.14)) {
                isCommitComposerOpen = true
            }
        }
    }

    private func collapseAllSections() {
        var keys = collapsedKeys
        let scans: [ProjectChangesScan] = singleDisplayScan.map { [$0] } ?? model.projectScans
        for scan in scans {
            if isStagingAreaMode {
                keys.insert("\(scan.id)::staged")
                keys.insert("\(scan.id)::unstaged")
            } else {
                keys.insert("\(scan.id)::changes")
                keys.insert("\(scan.id)::untracked")
            }
            if isShowingAllSubrepos {
                keys.insert("repo::\(scan.id)")
            }
        }
        withAnimation(.easeOut(duration: 0.12)) {
            collapsedKeys = keys
        }
    }

    private func copyToPasteboard(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        model.flashToast(String(localized: "Copied"))
    }

    // MARK: Native Git Action Dialogs

    private func promptStashChanges(in section: ProjectChangesScan) {
        guard let result = WincGitDialogs.promptStash(
            title: String(localized: "Stash Changes"),
            defaultMessage: nil
        ) else { return }
        model.stashFiles([], message: result.message, includeUntracked: result.includeUntracked, in: section)
    }

    private func promptStashFiles(_ files: [GitChangedFile], in section: ProjectChangesScan) {
        let title = files.count == 1
            ? String(format: String(localized: "Stash \"%@\""), files[0].fileName)
            : String(localized: "Stash Selected Files")
        guard let result = WincGitDialogs.promptStash(title: title, defaultMessage: nil) else { return }
        model.stashFiles(files, message: result.message, includeUntracked: result.includeUntracked, in: section)
    }

    private func promptAddRemote(in section: ProjectChangesScan) {
        guard let res = WincGitDialogs.promptTwoFields(
            title: String(localized: "Add Remote"),
            firstLabel: String(localized: "Remote name"),
            firstPlaceholder: "origin",
            firstDefault: section.remotes.isEmpty ? "origin" : "",
            secondLabel: String(localized: "Remote URL"),
            secondPlaceholder: "git@github.com:user/repo.git",
            secondDefault: "",
            confirmTitle: String(localized: "Add")
        ) else { return }
        model.addRemote(name: res.first, url: res.second, in: section)
    }

    private func promptEditRemote(_ remote: GitRemoteItem, in section: ProjectChangesScan) {
        guard let newURL = WincGitDialogs.promptSingleField(
            title: String(format: String(localized: "Change URL for \"%@\""), remote.name),
            message: String(localized: "Enter the new remote URL."),
            placeholder: "git@github.com:user/repo.git",
            defaultValue: remote.url,
            confirmTitle: String(localized: "Save")
        ) else { return }
        model.editRemote(name: remote.name, url: newURL, in: section)
    }

    private func promptPullFrom(in section: ProjectChangesScan) {
        guard let res = WincGitDialogs.promptPullFrom(
            remotes: section.remotes.map(\.name),
            defaultBranch: section.branch ?? "main"
        ) else { return }
        model.pullFrom(remote: res.remote, branch: res.branch, rebase: res.rebase, in: section)
    }

    private func promptPushTo(in section: ProjectChangesScan) {
        guard let res = WincGitDialogs.promptPushTo(
            remotes: section.remotes.map(\.name),
            defaultBranch: section.branch ?? "main"
        ) else { return }
        model.pushTo(
            remote: res.remote,
            branch: res.branch,
            forceWithLease: res.forceWithLease,
            pushTags: res.pushTags,
            in: section
        )
    }

    private func promptEditLastCommitMessage(in section: ProjectChangesScan) {
        guard let last = section.lastCommit else { return }
        guard let newMsg = WincGitDialogs.promptMultilineText(
            title: String(localized: "Edit Last Commit Message"),
            defaultValue: last.fullMessage,
            confirmTitle: String(localized: "Update")
        ) else { return }
        model.editLastCommitMessage(newMsg, in: section)
    }

    private func promptNewBranch(in section: ProjectChangesScan) {
        guard let name = WincGitDialogs.promptSingleField(
            title: String(localized: "New Branch"),
            message: String(format: String(localized: "Create a new branch from %@."), section.branch ?? "HEAD"),
            placeholder: "feature/my-branch",
            defaultValue: "",
            confirmTitle: String(localized: "Create")
        ) else { return }
        model.createBranch(name, from: nil, in: section)
    }

    private func promptRenameBranch(_ oldName: String, in section: ProjectChangesScan) {
        guard let newName = WincGitDialogs.promptSingleField(
            title: String(format: String(localized: "Rename Branch \"%@\""), oldName),
            message: String(localized: "Enter the new branch name."),
            placeholder: oldName,
            defaultValue: oldName,
            confirmTitle: String(localized: "Rename")
        ) else { return }
        model.renameBranch(oldName, to: newName, in: section)
    }

    private func promptNewTag(in section: ProjectChangesScan) {
        guard let res = WincGitDialogs.promptTwoFields(
            title: String(localized: "New Tag"),
            firstLabel: String(localized: "Tag name"),
            firstPlaceholder: "v1.0.0",
            firstDefault: "",
            secondLabel: String(localized: "Annotation message (optional)"),
            secondPlaceholder: String(localized: "Leave empty for lightweight tag"),
            secondDefault: "",
            confirmTitle: String(localized: "Create")
        ) else { return }
        model.createTag(name: res.first, message: res.second.isEmpty ? nil : res.second, in: section)
    }

    private func openWorktree(
        _ worktree: GitWorktreeItem,
        in section: ProjectChangesScan,
        action: FileTreeTerminalAction,
        forceNew: Bool,
        launchOption: WincWorktreeLaunchOption = .shell,
        runSetupScript: Bool = false
    ) {
        let root = section.worktreeRoot ?? section.project.path
        let outcome = WincWorktreeTabLocator.openWorktree(
            path: worktree.path,
            repoRoot: root,
            branchName: worktree.branch,
            remoteEndpoint: model.remoteEndpoint,
            action: action,
            forceNew: forceNew,
            launchOption: launchOption,
            runSetupScript: runSetupScript,
            anchorWindow: hostingWindow
        )
        switch outcome {
        case .switchedToExisting, .openedNewTab:
            break
        case .copiedRemoteFallback:
            model.flashToast(String(localized: "Copied remote cd command to clipboard"))
        case .failed(let message):
            model.flashToast(message, isError: true)
        }
    }

    private func promptNewWorktree(in section: ProjectChangesScan) {
        let root = section.worktreeRoot ?? section.project.path
        let isRemote = model.remoteEndpoint != nil
        let workspaceRoot = model.primaryScan?.project.path
        let hasSubProjectsConfig = model.isMultiProject && section.project.isPrimary
        guard let request = WincWorktreeDialogs.promptNewWorktree(
            repoRoot: root,
            repoName: section.project.name,
            baseRef: section.branch,
            workspaceRoot: workspaceRoot,
            isPrimaryProject: section.project.isPrimary,
            hasSubProjectsConfig: hasSubProjectsConfig,
            isRemote: isRemote
        ) else { return }

        let anchor = hostingWindow
        let remote = model.remoteEndpoint
        let sidebarModel = model
        let onCreated: (@MainActor (String) -> Void)?
        if request.openAfterCreate {
            onCreated = { [weak sidebarModel] createdPath in
                let outcome = WincWorktreeTabLocator.openWorktree(
                    path: createdPath,
                    repoRoot: root,
                    branchName: request.branchName,
                    remoteEndpoint: remote,
                    action: .newTab,
                    forceNew: true,
                    launchOption: request.launchOption,
                    runSetupScript: request.runSetupScript,
                    anchorWindow: anchor
                )
                switch outcome {
                case .copiedRemoteFallback:
                    sidebarModel?.flashToast(String(localized: "Copied remote cd command to clipboard"))
                case .failed(let message):
                    sidebarModel?.flashToast(message, isError: true)
                case .switchedToExisting, .openedNewTab:
                    break
                }
            }
        } else {
            onCreated = nil
        }
        model.createWorktree(
            branchName: request.branchName,
            from: section.branch,
            directoryPath: request.directoryPath,
            in: section,
            onCreated: onCreated
        )
    }

    private func promptCloneRepository(defaultParent: String?) {
        let fallbackDir = defaultParent ?? FileManager.default.homeDirectoryForCurrentUser.path
        let isRemote = RemoteGitExecutionContext.activeEndpoint(forCwd: fallbackDir) != nil
        guard let res = WincGitDialogs.promptTwoFields(
            title: String(localized: "Clone Repository"),
            firstLabel: String(localized: "Repository URL"),
            firstPlaceholder: "https://github.com/user/repo.git",
            firstDefault: "",
            secondLabel: String(localized: "Destination folder"),
            secondPlaceholder: fallbackDir,
            secondDefault: fallbackDir,
            confirmTitle: String(localized: "Clone"),
            secondFieldDirectoryPicker: isRemote
                ? nil
                : .init(
                    mode: .directory,
                    initialParentDirectory: fallbackDir,
                    panelMessage: String(localized: "Choose a destination folder for the cloned repository.")
                )
        ) else { return }
        model.cloneRepository(url: res.first, destinationParent: res.second)
    }
}

// MARK: - Supporting Subviews for WincGitChangesPanelView

struct WincHeaderIconButton: View {
    let systemName: String
    let active: Bool
    let spinning: Bool
    let help: String
    let palette: WincGitPalette
    let action: () -> Void

    @State private var isHovered = false
    @State private var spinStartedAt: Date = Date()

    static let spinCycleSeconds: TimeInterval = 0.8

    static func spinAngleDegrees(elapsed: TimeInterval) -> Double {
        let clamped = max(0, elapsed)
        let phase = (clamped / spinCycleSeconds).truncatingRemainder(dividingBy: 1.0)
        return phase * 360.0
    }

    private var iconColor: Color {
        active ? palette.accent : (isHovered ? palette.text : palette.textMuted)
    }

    var body: some View {
        Button(action: action) {
            // Drive rotation via a TimelineView mounted only while `spinning` is
            // true instead of `.animation(.repeatForever, value: spinning)`.
            // An implicit repeatForever modifier on an HStack child leaks onto
            // layout position changes (e.g. sibling buttons appearing/hiding),
            // causing the refresh icon to jump horizontally onto neighboring icons.
            Group {
                if spinning {
                    TimelineView(.animation) { context in
                        let degrees = Self.spinAngleDegrees(
                            elapsed: context.date.timeIntervalSince(spinStartedAt)
                        )
                        iconImage
                            .rotationEffect(.degrees(degrees), anchor: .center)
                    }
                    .onAppear {
                        spinStartedAt = Date()
                    }
                } else {
                    iconImage
                }
            }
            .frame(width: 24, height: 24)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(active ? palette.accent.opacity(0.14) : (isHovered ? palette.hoverBg : Color.clear))
            )
            .contentShape(Rectangle())
            .transaction { $0.animation = nil }
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(help)
    }

    private var iconImage: some View {
        Image(systemName: systemName)
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(iconColor)
            .frame(width: 24, height: 24)
    }
}

private struct WincGroupHeaderRow: View {
    let title: String
    let isExpanded: Bool
    let checkState: WincCheckState?
    let additions: Int
    let deletions: Int
    let count: Int
    let palette: WincGitPalette
    var isConflictGroup: Bool = false
    var stageActionIsUnstage: Bool = false
    var onStageAction: (() -> Void)? = nil
    var onResolveAll: (() -> Void)? = nil
    let onToggleExpand: () -> Void
    let onToggleCheck: (() -> Void)?
    let onRevertGroup: (() -> Void)?

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                .font(.system(size: 8.5, weight: .semibold))
                .foregroundStyle(palette.textDim)
                .frame(width: 12)

            if let checkState, let onToggleCheck {
                WincTriStateCheckbox(state: checkState, palette: palette, action: onToggleCheck)
            }

            Text(title)
                .font(.system(size: 12, weight: isConflictGroup ? .semibold : .medium))
                .foregroundStyle(isConflictGroup ? palette.gitConflict : palette.textMuted)
                .lineLimit(1)

            Spacer(minLength: 4)

            if let onResolveAll {
                Button(action: onResolveAll) {
                    Text(String(localized: "Resolve…"))
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(palette.gitConflict)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(palette.gitConflict.opacity(palette.isDark ? 0.16 : 0.12))
                        )
                }
                .buttonStyle(.plain)
                .help(String(localized: "Open 3-Way Merge Resolver"))
            } else if isHovered && (onRevertGroup != nil || onStageAction != nil) {
                HStack(spacing: 2) {
                    if let onRevertGroup {
                        WincRowMiniActionButton(
                            systemName: "arrow.uturn.backward",
                            help: String(localized: "Discard Changes"),
                            palette: palette,
                            action: onRevertGroup
                        )
                    }
                    if let onStageAction {
                        WincRowMiniActionButton(
                            systemName: stageActionIsUnstage ? "minus" : "plus",
                            help: stageActionIsUnstage ? String(localized: "Unstage All Changes") : String(localized: "Stage All Changes"),
                            palette: palette,
                            action: onStageAction
                        )
                    }
                }
                .fixedSize()
            } else if additions > 0 || deletions > 0 {
                HStack(spacing: 4) {
                    if additions > 0 {
                        Text("+\(additions)")
                            .foregroundStyle(palette.gitAdded.opacity(0.9))
                    }
                    if deletions > 0 {
                        Text("-\(deletions)")
                            .foregroundStyle(palette.gitDeleted.opacity(0.9))
                    }
                }
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .fixedSize()
            }

            Text("\(count)")
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(palette.textDim)
                .frame(minWidth: 14, alignment: .trailing)
        }
        .padding(.horizontal, 6)
        .frame(height: 26)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isHovered ? palette.hoverBg : Color.clear)
        )
        .contentShape(Rectangle())
        .onTapGesture(perform: onToggleExpand)
        .onHover { isHovered = $0 }
    }
}

struct WincTreeFolderRow: View {
    let name: String
    let depth: Int
    let isExpanded: Bool
    let checkState: WincCheckState?
    let palette: WincGitPalette
    var dragURL: URL? = nil
    var stageActionIsUnstage: Bool = false
    var onStageAction: (() -> Void)? = nil
    var onRevert: (() -> Void)? = nil
    let onToggleExpand: () -> Void
    let onToggleCheck: (() -> Void)?

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 0) {
            if depth > 0 {
                HStack(spacing: 0) {
                    ForEach(0..<depth, id: \.self) { _ in
                        ZStack(alignment: .leading) {
                            Color.clear.frame(width: 14)
                            Rectangle()
                                .fill(palette.indentGuide)
                                .frame(width: 1)
                                .padding(.leading, 5)
                        }
                    }
                }
            }

            HStack(spacing: 5) {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(palette.textDim)
                    .frame(width: 12)

                if let checkState, let onToggleCheck {
                    WincTriStateCheckbox(state: checkState, palette: palette, action: onToggleCheck)
                }

                Image(systemName: isExpanded ? "folder.fill" : "folder")
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.textMuted)
                    .frame(width: 15)

                Text(name)
                    .font(.system(size: 12))
                    .foregroundStyle(palette.text)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    .clipped()
                    .mask(
                        HStack(spacing: 0) {
                            Color.black
                            LinearGradient(
                                colors: [.black, .clear],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                            .frame(width: 16)
                        }
                    )

                if isHovered && (onRevert != nil || onStageAction != nil) {
                    HStack(spacing: 2) {
                        if let onRevert {
                            WincRowMiniActionButton(
                                systemName: "arrow.uturn.backward",
                                help: String(localized: "Discard Changes"),
                                palette: palette,
                                action: onRevert
                            )
                        }
                        if let onStageAction {
                            WincRowMiniActionButton(
                                systemName: stageActionIsUnstage ? "minus" : "plus",
                                help: stageActionIsUnstage ? String(localized: "Unstage") : String(localized: "Stage"),
                                palette: palette,
                                action: onStageAction
                            )
                        }
                    }
                    .fixedSize()
                }
            }
            .padding(.leading, 8)
            .padding(.trailing, 8)
        }
        .frame(height: 25)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isHovered ? palette.hoverBg : Color.clear)
        )
        .contentShape(Rectangle())
        .onTapGesture(perform: onToggleExpand)
        .onHover { isHovered = $0 }
        .contextMenu {
            Button(action: onToggleExpand) {
                Label(
                    isExpanded ? String(localized: "Collapse Folder") : String(localized: "Expand Folder"),
                    systemImage: isExpanded ? "chevron.up" : "chevron.down"
                )
            }
            if let onStageAction {
                Divider()
                Button(action: onStageAction) {
                    Label(
                        stageActionIsUnstage ? String(localized: "Unstage") : String(localized: "Stage"),
                        systemImage: stageActionIsUnstage ? "minus.circle" : "plus.circle"
                    )
                }
            }
            if let onRevert {
                Button(role: .destructive, action: onRevert) {
                    Label(String(localized: "Discard Changes"), systemImage: "arrow.uturn.backward")
                }
            }
            Divider()
            if let dragURL {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(dragURL.path(percentEncoded: false), forType: .string)
                } label: {
                    Label(String(localized: "Copy Path"), systemImage: "doc.on.doc")
                }
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([dragURL])
                } label: {
                    Label(String(localized: "Reveal in Finder"), systemImage: "folder")
                }
            } else {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(name, forType: .string)
                } label: {
                    Label(String(localized: "Copy Path"), systemImage: "doc.on.doc")
                }
            }
        }
        .modifier(WincOptionalFileDragModifier(url: dragURL, name: name, isDirectory: true))
    }
}

private struct WincCommitHistoryRowView: View {
    let commit: GitCommitLogItem
    let palette: WincGitPalette
    let onInspect: () -> Void
    let onCopyHash: () -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 6) {
            Text(commit.shortOid)
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .foregroundStyle(palette.accent)
                .fixedSize()

            Text(commit.subject)
                .font(.system(size: 11.5))
                .foregroundStyle(palette.text)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            Text(commit.relativeTime)
                .font(.system(size: 10))
                .foregroundStyle(palette.textDim)
                .lineLimit(1)
                .fixedSize()
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .frame(height: 25)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isHovered ? palette.hoverBg : Color.clear)
        )
        .contentShape(Rectangle())
        .onTapGesture(perform: onInspect)
        .onHover { isHovered = $0 }
        .help("\(commit.shortOid) · \(commit.author)\n\(commit.subject)")
        .contextMenu {
            Button(String(localized: "View Diff")) { onInspect() }
            Button(String(localized: "Copy Commit Hash")) { onCopyHash() }
        }
    }
}

private struct WincStashRowView: View {
    let stash: GitStashItem
    let repoBadgeName: String?
    let palette: WincGitPalette
    let onInspect: () -> Void
    let onApply: () -> Void
    let onPop: () -> Void
    let onDrop: () -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 6) {
            if let repoBadgeName {
                Text(repoBadgeName)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(palette.textMuted)
                    .lineLimit(1)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(palette.hoverBg)
                    )
            }

            Text(stash.message)
                .font(.system(size: 12))
                .foregroundStyle(palette.text)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            if isHovered {
                HStack(spacing: 4) {
                    Button(action: onApply) {
                        Text(String(localized: "Apply"))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.accent)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .fill(palette.accent.opacity(0.12))
                            )
                    }
                    .buttonStyle(.plain)

                    Menu {
                        Button(String(localized: "View Diff")) { onInspect() }
                        Button(String(localized: "Apply Stash")) { onApply() }
                        Button(String(localized: "Pop Stash")) { onPop() }
                        Divider()
                        Button(String(localized: "Drop Stash..."), role: .destructive) { onDrop() }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.textMuted)
                            .frame(width: 20, height: 20)
                            .contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .frame(width: 20, height: 20)
                }
                .fixedSize()
            } else {
                let meta = stash.branch.map { "\($0) · \(stash.relativeTime)" } ?? stash.relativeTime
                Text(meta)
                    .font(.system(size: 10.5))
                    .foregroundStyle(palette.textDim)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 120, alignment: .trailing)
            }
        }
        .padding(.leading, 18)
        .padding(.trailing, 8)
        .frame(height: 26)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isHovered ? palette.hoverBg : Color.clear)
        )
        .contentShape(Rectangle())
        .onTapGesture(perform: onInspect)
        .onHover { isHovered = $0 }
        .help("\(stash.ref): \(stash.message)")
        .contextMenu {
            Button(action: onInspect) {
                Label(String(localized: "View Diff"), systemImage: "doc.text.magnifyingglass")
            }
            Divider()
            Button(action: onApply) {
                Label(String(localized: "Apply Stash"), systemImage: "arrow.down.doc")
            }
            Button(action: onPop) {
                Label(String(localized: "Pop Stash"), systemImage: "arrow.uturn.up")
            }
            Divider()
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(stash.ref, forType: .string)
            } label: {
                Label(String(localized: "Copy Stash Ref"), systemImage: "doc.on.doc")
            }
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(stash.message, forType: .string)
            } label: {
                Label(String(localized: "Copy Stash Message"), systemImage: "doc.plaintext")
            }
            Divider()
            Button(role: .destructive, action: onDrop) {
                Label(String(localized: "Drop Stash..."), systemImage: "trash")
            }
        }
    }
}

// MARK: - Winc Static Diff Sidebar (for Read-Only Agent Session / Historical Commit Diffs)

/// Winc-styled sidebar for `DiffReviewWindow` when inspecting historical diffs
/// (Agent Session turns, commits, stashes) without a live `ChangesSidebarModel`.
struct WincStaticDiffSidebarView: View {
    let sourceTitle: String
    let visibleEntries: [DiffReviewEntry]
    let summary: DiffReviewSummary
    let selectedID: String?
    let dirtyEntryID: String?
    let loadingIDs: Set<String>
    let statsForID: (String) -> DiffReviewEntryStats?
    let fileSizeForID: (String) -> Int64?
    let searchPattern: AgentSessionSearchPattern?
    let searchMatchCounts: [String: Int]
    let onSelectEntryID: (String) -> Void
    let onOpenFile: ((DiffReviewEntry) -> Void)?

    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("wincGitChanges.treeMode") private var isTreeMode = false
    @State private var collapsedKeys: Set<String> = []
    @ObservedObject private var terminalTheme = AdeckTerminalTheme.shared

    private var palette: WincGitPalette {
        WincGitPalette.forScheme(colorScheme)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Winc header matching live Git Changes panel.
            HStack(spacing: 7) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(String(localized: "Code Changes"))
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(palette.text)
                    Text(sourceTitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(palette.textMuted)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 4)

                Menu {
                    Button { isTreeMode = false } label: {
                        HStack {
                            Text(String(localized: "Flat List"))
                            if !isTreeMode { Image(systemName: "checkmark") }
                        }
                    }
                    Button { isTreeMode = true } label: {
                        HStack {
                            Text(String(localized: "Directory Tree"))
                            if isTreeMode { Image(systemName: "checkmark") }
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(palette.textMuted)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .frame(width: 24, height: 24)
            }
            .padding(.horizontal, 10)
            .padding(.top, 9)
            .padding(.bottom, 6)

            // Summary bar (`11 Files   +42 -12`).
            HStack(spacing: 6) {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: 10.5))
                    .foregroundStyle(palette.textMuted)
                Text(String(format: String(localized: "%lld Files"), summary.files))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(palette.textMuted)
                Spacer()
                if !summary.isComplete {
                    ProgressView().controlSize(.mini).scaleEffect(0.75)
                }
                if summary.additions > 0 || summary.deletions > 0 {
                    HStack(spacing: 4) {
                        if summary.additions > 0 {
                            Text("+\(summary.additions)").foregroundStyle(palette.gitAdded)
                        }
                        if summary.deletions > 0 {
                            Text("-\(summary.deletions)").foregroundStyle(palette.gitDeleted)
                        }
                    }
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 7)

            Rectangle().fill(palette.border).frame(height: 1)

            ScrollView {
                let rows = buildStaticFlatRows()
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(rows) { row in
                        renderStaticFlatRow(row)
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 5)
            }
        }
        .background(palette.sidebarBg)
    }

    private enum WincStaticFlatRow: Identifiable {
        case sectionHeader(
            id: String,
            collapseKey: String,
            section: DiffReviewEntrySection,
            isExpanded: Bool,
            additions: Int,
            deletions: Int
        )
        case groupHeader(
            id: String,
            collapseKey: String,
            title: String,
            isExpanded: Bool,
            additions: Int,
            deletions: Int,
            count: Int,
            indentPrefix: Int
        )
        case folder(
            id: String,
            collapseKey: String,
            name: String,
            fullPath: String,
            depth: Int,
            isExpanded: Bool
        )
        case file(
            id: String,
            entry: DiffReviewEntry,
            depth: Int,
            showParentDir: Bool
        )

        var id: String {
            switch self {
            case .sectionHeader(let id, _, _, _, _, _),
                 .groupHeader(let id, _, _, _, _, _, _, _),
                 .folder(let id, _, _, _, _, _),
                 .file(let id, _, _, _):
                return id
            }
        }
    }

    private func buildStaticFlatRows() -> [WincStaticFlatRow] {
        var rows: [WincStaticFlatRow] = []

        func appendEntryGroups(entries: [DiffReviewEntry], prefixKey: String, indentPrefix: Int) {
            let tracked = entries.filter { $0.status != .new }
            let untracked = entries.filter { $0.status == .new }

            func appendGroup(title: String, groupKey: String, list: [DiffReviewEntry]) {
                guard !list.isEmpty else { return }
                let isExpanded = searchPattern != nil || !collapsedKeys.contains(groupKey)
                var add = 0
                var del = 0
                for entry in list {
                    if let s = statsForID(entry.id) {
                        add += s.additions
                        del += s.deletions
                    }
                }
                rows.append(.groupHeader(
                    id: "sgrp::\(groupKey)",
                    collapseKey: groupKey,
                    title: title,
                    isExpanded: isExpanded,
                    additions: add,
                    deletions: del,
                    count: list.count,
                    indentPrefix: indentPrefix
                ))
                guard isExpanded else { return }
                if isTreeMode {
                    let flatTree = WincFileTreeBuilder.flatten(
                        items: list.map { (id: $0.id, path: $0.path, payload: $0) },
                        keyPrefix: groupKey,
                        baseDepth: indentPrefix,
                        collapsedKeys: collapsedKeys,
                        expandAll: searchPattern != nil
                    )
                    for node in flatTree {
                        switch node {
                        case .folder(let id, let collapseKey, let name, let fullPath, let depth, let open, _):
                            rows.append(.folder(
                                id: id,
                                collapseKey: collapseKey,
                                name: name,
                                fullPath: fullPath,
                                depth: depth,
                                isExpanded: open
                            ))
                        case .file(let id, let depth, let entry):
                            rows.append(.file(
                                id: id,
                                entry: entry,
                                depth: depth,
                                showParentDir: false
                            ))
                        }
                    }
                } else {
                    for entry in list {
                        rows.append(.file(
                            id: "sflat::\(groupKey)::\(entry.id)",
                            entry: entry,
                            depth: indentPrefix,
                            showParentDir: true
                        ))
                    }
                }
            }

            appendGroup(title: String(localized: "Changes"), groupKey: "\(prefixKey)::changes", list: tracked)
            appendGroup(title: String(localized: "Untracked Files"), groupKey: "\(prefixKey)::untracked", list: untracked)
        }

        if let sections = DiffReviewEntryGrouping.sections(from: visibleEntries) {
            for section in sections {
                let key = "sec::\(section.id)"
                let isExpanded = searchPattern != nil || !collapsedKeys.contains(key)
                var add = 0
                var del = 0
                for entry in section.entries {
                    if let s = statsForID(entry.id) {
                        add += s.additions
                        del += s.deletions
                    }
                }
                rows.append(.sectionHeader(
                    id: key,
                    collapseKey: key,
                    section: section,
                    isExpanded: isExpanded,
                    additions: add,
                    deletions: del
                ))
                if isExpanded {
                    appendEntryGroups(entries: section.entries, prefixKey: key, indentPrefix: 1)
                }
            }
        } else {
            appendEntryGroups(entries: visibleEntries, prefixKey: "root", indentPrefix: 0)
        }

        return rows
    }

    @ViewBuilder
    private func renderStaticFlatRow(_ row: WincStaticFlatRow) -> some View {
        switch row {
        case .sectionHeader(_, let collapseKey, let section, let isExpanded, let add, let del):
            Button {
                toggleCollapse(collapseKey)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(palette.textDim)
                        .frame(width: 12)
                    Text(section.title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(palette.text)
                        .lineLimit(1)
                    if let subtitle = section.subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 10.5))
                            .foregroundStyle(palette.textDim)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    if add > 0 || del > 0 {
                        HStack(spacing: 3) {
                            if add > 0 {
                                Text("+\(add)").foregroundStyle(palette.gitAdded)
                            }
                            if del > 0 {
                                Text("-\(del)").foregroundStyle(palette.gitDeleted)
                            }
                        }
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    }
                    Text("\(section.entries.count)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.textDim)
                }
                .padding(.horizontal, 6)
                .frame(height: 27)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(palette.cardBg)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.top, 3)

        case .groupHeader(_, let collapseKey, let title, let isExpanded, let add, let del, let count, let indentPrefix):
            WincGroupHeaderRow(
                title: title,
                isExpanded: isExpanded,
                checkState: nil,
                additions: add,
                deletions: del,
                count: count,
                palette: palette,
                onToggleExpand: { toggleCollapse(collapseKey) },
                onToggleCheck: nil,
                onRevertGroup: nil
            )
            .padding(.leading, CGFloat(indentPrefix) * 8)

        case .folder(_, let collapseKey, let name, let fullPath, let depth, let isOpen):
            WincTreeFolderRow(
                name: name,
                depth: depth,
                isExpanded: isOpen,
                checkState: nil,
                palette: palette,
                onToggleExpand: { toggleCollapse(collapseKey) },
                onToggleCheck: nil
            )
            .help(fullPath)

        case .file(_, let entry, let depth, let showParentDir):
            staticFileRow(entry, depth: depth, showParentDir: showParentDir)
        }
    }

    private func staticFileRow(
        _ entry: DiffReviewEntry,
        depth: Int,
        showParentDir: Bool
    ) -> some View {
        let fileName = (entry.path as NSString).lastPathComponent
        let parentDir: String? = {
            guard showParentDir else { return nil }
            let raw = (entry.path as NSString).deletingLastPathComponent
            guard !raw.isEmpty && raw != "." else { return nil }
            let comps = raw.split(separator: "/")
            if comps.count <= 2 { return raw }
            let tail = comps.suffix(3).joined(separator: "/")
            if tail.count > 26 && comps.count > 1 {
                return ".../" + comps.suffix(2).joined(separator: "/")
            }
            return ".../" + tail
        }()
        let stats = statsForID(entry.id)
        let bytes = fileSizeForID(entry.id)
        let sizeLabel = bytes.flatMap { $0 > 0 ? ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) : nil }
        let letter: String = entry.status == .new ? "U" : entry.status.symbol

        let resolvedLocalURL: URL? = {
            if let loc = entry.sourceLocation, loc.remoteEndpoint == nil {
                return URL(fileURLWithPath: loc.diffRoot)
                    .appendingPathComponent(loc.repoRelativePath)
                    .standardizedFileURL
            }
            if let ref = entry.commitDiffRef {
                return URL(fileURLWithPath: ref.repoRoot)
                    .appendingPathComponent(ref.newPath)
                    .standardizedFileURL
            }
            if entry.path.hasPrefix("/") {
                return URL(fileURLWithPath: entry.path).standardizedFileURL
            }
            return nil
        }()
        let localFileExists = resolvedLocalURL.map {
            FileManager.default.fileExists(atPath: $0.path)
        } ?? false

        return WincGitFileRowView(
            fileName: fileName,
            compactParentDir: parentDir,
            fullPathTooltip: resolvedLocalURL?.path(percentEncoded: false) ?? entry.path,
            statusLetter: letter,
            statusColor: palette.statusColor(for: entry.status),
            isDeleted: entry.status == .deleted,
            additions: stats?.additions ?? 0,
            deletions: stats?.deletions ?? 0,
            fileSizeLabel: sizeLabel,
            fileSizeIsLarge: (bytes ?? 0) > 16 * 1024 * 1024,
            checkState: nil,
            isSelected: selectedID == entry.id,
            isDirty: dirtyEntryID == entry.id,
            isLoading: loadingIDs.contains(entry.id),
            searchMatchCount: searchMatchCounts[entry.id] ?? 0,
            searchPattern: searchPattern,
            indentDepth: depth,
            palette: palette,
            dragURL: resolvedLocalURL,
            onCopyAbsolutePath: resolvedLocalURL.map { url in
                {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(url.path(percentEncoded: false), forType: .string)
                }
            },
            onSelect: { onSelectEntryID(entry.id) },
            onToggleCheck: nil,
            onOpenFile: onOpenFile.map { cb in { cb(entry) } },
            onRevert: nil,
            onRevealInFinder: localFileExists ? resolvedLocalURL.map { url in
                { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            } : nil,
            onCopyPath: {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(entry.path, forType: .string)
            }
        )
    }

    private func toggleCollapse(_ key: String) {
        withAnimation(.easeOut(duration: 0.12)) {
            if collapsedKeys.contains(key) {
                collapsedKeys.remove(key)
            } else {
                collapsedKeys.insert(key)
            }
        }
    }
}

// MARK: - Native Winc Git Action Dialogs

@MainActor
enum WincGitDialogs {
    struct StashPromptResult {
        let message: String?
        let includeUntracked: Bool
    }

    struct TwoFieldResult {
        let first: String
        let second: String
    }

    struct PullFromResult {
        let remote: String
        let branch: String
        let rebase: Bool
    }

    struct PushToResult {
        let remote: String
        let branch: String
        let forceWithLease: Bool
        let pushTags: Bool
    }

    static func promptSingleField(
        title: String,
        message: String,
        placeholder: String,
        defaultValue: String,
        confirmTitle: String
    ) -> String? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: confirmTitle)
        alert.addButton(withTitle: String(localized: "Cancel"))

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.placeholderString = placeholder
        field.stringValue = defaultValue
        alert.accessoryView = field
        alert.window.initialFirstResponder = field

        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let value = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    static func promptMultilineText(
        title: String,
        defaultValue: String,
        confirmTitle: String
    ) -> String? {
        let alert = NSAlert()
        alert.messageText = title
        alert.addButton(withTitle: confirmTitle)
        alert.addButton(withTitle: String(localized: "Cancel"))

        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 360, height: 110))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 344, height: 110))
        textView.font = .systemFont(ofSize: 12.5)
        textView.string = defaultValue
        textView.isEditable = true
        textView.isRichText = false
        scroll.documentView = textView
        alert.accessoryView = scroll
        alert.window.initialFirstResponder = textView

        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let value = textView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    struct WorktreePromptResult {
        let branchName: String
        let directoryPath: String
    }

    enum DirectoryPickerMode {
        /// Assigns the selected folder directly to the path field.
        case directory
        /// Uses an empty selected folder directly, or treats a non-empty folder as the
        /// parent directory and appends a sanitized worktree directory name.
        case worktreeTarget(repoName: String, defaultLeafName: String)
    }

    struct DirectoryPickerConfig {
        let mode: DirectoryPickerMode
        let initialParentDirectory: String
        let panelMessage: String
    }

    struct WorktreeDirectoryPickContext {
        let currentPath: String
        let branchName: String
        let repoName: String
        let defaultLeafName: String
        let didManuallyEditPath: Bool
    }

    struct ResolvedPickedWorktreePath: Equatable {
        let path: String
        let baseParentDirectory: String?
        let markPathCustomized: Bool
    }

    private final class TwoFieldAccessoryView: NSView, NSTextFieldDelegate {
        let field1: NSTextField
        let field2: NSTextField
        let chooseButton: NSButton?

        private let pickerConfig: DirectoryPickerConfig?
        private var baseParentDirectory: String
        private var didManuallyEditPath = false
        private var isProgrammaticPathUpdate = false

        init(
            firstLabel: String,
            firstPlaceholder: String,
            firstDefault: String,
            secondLabel: String,
            secondPlaceholder: String,
            secondDefault: String,
            pickerConfig: DirectoryPickerConfig?
        ) {
            self.pickerConfig = pickerConfig
            self.baseParentDirectory = pickerConfig?.initialParentDirectory
                ?? (secondDefault as NSString).deletingLastPathComponent

            let width: CGFloat = pickerConfig != nil ? 380 : 340
            let height: CGFloat = pickerConfig != nil ? 106 : 102

            let f1 = NSTextField(frame: NSRect(x: 0, y: pickerConfig != nil ? 60 : 56, width: width, height: 24))
            f1.placeholderString = firstPlaceholder
            f1.stringValue = firstDefault
            f1.usesSingleLineMode = true
            f1.cell?.isScrollable = true
            self.field1 = f1

            let f2 = NSTextField(frame: NSRect(x: 0, y: pickerConfig != nil ? 3 : 2, width: width, height: 24))
            f2.placeholderString = secondPlaceholder
            f2.stringValue = secondDefault
            f2.usesSingleLineMode = true
            f2.cell?.isScrollable = true
            self.field2 = f2

            let button: NSButton?
            if pickerConfig != nil {
                let btn = NSButton(title: String(localized: "Choose…"), target: nil, action: nil)
                btn.bezelStyle = .rounded
                btn.controlSize = .regular
                btn.keyEquivalent = ""
                btn.toolTip = String(localized: "Choose Folder…")
                btn.setAccessibilityLabel(String(localized: "Choose Folder…"))
                btn.sizeToFit()
                let buttonWidth = max(ceil(btn.fittingSize.width), 70)
                let buttonHeight = ceil(btn.fittingSize.height)
                let gap: CGFloat = 8
                f2.frame = NSRect(x: 0, y: 3, width: width - buttonWidth - gap, height: 24)
                let buttonY = round(f2.frame.midY - buttonHeight / 2)
                btn.frame = NSRect(x: width - buttonWidth, y: buttonY, width: buttonWidth, height: buttonHeight)
                button = btn
            } else {
                button = nil
            }
            self.chooseButton = button

            super.init(frame: NSRect(x: 0, y: 0, width: width, height: height))

            let label1 = NSTextField(labelWithString: firstLabel)
            label1.frame = NSRect(x: 0, y: pickerConfig != nil ? 88 : 84, width: width, height: 16)
            label1.font = .systemFont(ofSize: 11.5, weight: .medium)
            addSubview(label1)
            addSubview(field1)

            let label2 = NSTextField(labelWithString: secondLabel)
            label2.frame = NSRect(x: 0, y: pickerConfig != nil ? 34 : 30, width: width, height: 16)
            label2.font = .systemFont(ofSize: 11.5, weight: .medium)
            addSubview(label2)
            addSubview(field2)

            if let chooseButton {
                chooseButton.target = self
                chooseButton.action = #selector(chooseDirectory(_:))
                addSubview(chooseButton)
                field1.nextKeyView = field2
                field2.nextKeyView = chooseButton
                chooseButton.nextKeyView = field1
            } else {
                field1.nextKeyView = field2
                field2.nextKeyView = field1
            }

            if case .worktreeTarget = pickerConfig?.mode {
                field1.delegate = self
                field2.delegate = self
            }
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        func controlTextDidChange(_ obj: Notification) {
            guard case let .worktreeTarget(repoName, defaultLeafName) = pickerConfig?.mode else { return }
            if (obj.object as AnyObject?) === field2 {
                if !isProgrammaticPathUpdate {
                    didManuallyEditPath = true
                }
                return
            }
            if (obj.object as AnyObject?) === field1, !didManuallyEditPath {
                let leaf = WincGitDialogs.worktreeLeafName(
                    repoName: repoName,
                    branchName: field1.stringValue,
                    fallbackLeaf: defaultLeafName
                )
                let nextPath = (baseParentDirectory as NSString).appendingPathComponent(leaf)
                updatePathField(nextPath)
            }
        }

        private func updatePathField(_ newPath: String) {
            isProgrammaticPathUpdate = true
            field2.stringValue = newPath
            isProgrammaticPathUpdate = false
        }

        @objc private func chooseDirectory(_ sender: Any?) {
            guard let pickerConfig else { return }
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.allowsMultipleSelection = false
            panel.canCreateDirectories = true
            panel.prompt = String(localized: "Choose")
            panel.message = pickerConfig.panelMessage
            panel.directoryURL = WincGitDialogs.initialBrowseDirectoryURL(
                for: field2.stringValue,
                fallbackParent: baseParentDirectory
            )

            let response = panel.runModal()
            window?.makeKeyAndOrderFront(nil)
            guard response == .OK, let url = panel.url else { return }

            switch pickerConfig.mode {
            case .directory:
                updatePathField(url.path)
            case let .worktreeTarget(repoName, defaultLeafName):
                let isEmpty = (try? FileManager.default.contentsOfDirectory(atPath: url.path))?.isEmpty ?? false
                let resolved = WincGitDialogs.resolvePickedWorktreePath(
                    selectedDirectoryPath: url.path,
                    isDirectoryEmpty: isEmpty,
                    context: WorktreeDirectoryPickContext(
                        currentPath: field2.stringValue,
                        branchName: field1.stringValue,
                        repoName: repoName,
                        defaultLeafName: defaultLeafName,
                        didManuallyEditPath: didManuallyEditPath
                    )
                )
                if let nextParent = resolved.baseParentDirectory {
                    baseParentDirectory = nextParent
                }
                didManuallyEditPath = resolved.markPathCustomized
                updatePathField(resolved.path)
            }

            if field1.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                window?.makeFirstResponder(field1)
            } else {
                window?.makeFirstResponder(field2)
            }
        }
    }

    static func worktreeLeafName(
        repoName: String,
        branchName: String,
        fallbackLeaf: String
    ) -> String {
        let trimmed = branchName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return fallbackLeaf }

        let invalidChars = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.whitespacesAndNewlines)
        var sanitized = ""
        var previousWasDash = false
        for scalar in trimmed.unicodeScalars {
            if invalidChars.contains(scalar) {
                if !previousWasDash {
                    sanitized.append("-")
                    previousWasDash = true
                }
            } else {
                sanitized.unicodeScalars.append(scalar)
                previousWasDash = (scalar == "-")
            }
        }
        sanitized = sanitized.trimmingCharacters(in: CharacterSet(charactersIn: "-."))
        guard !sanitized.isEmpty else { return fallbackLeaf }
        return "\(repoName)-\(sanitized)"
    }

    static func uniqueChildPath(
        parentDirectory: String,
        preferredLeaf: String,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> String {
        let initial = (parentDirectory as NSString).appendingPathComponent(preferredLeaf)
        if !fileExists(initial) {
            return initial
        }
        for suffix in 2...99 {
            let candidate = (parentDirectory as NSString).appendingPathComponent("\(preferredLeaf)-\(suffix)")
            if !fileExists(candidate) {
                return candidate
            }
        }
        return initial
    }

    static func initialBrowseDirectoryURL(
        for pathText: String,
        fallbackParent: String,
        fileManager: FileManager = .default
    ) -> URL {
        let trimmed = pathText.trimmingCharacters(in: .whitespacesAndNewlines)
        var candidate = trimmed.isEmpty
            ? (fallbackParent as NSString).expandingTildeInPath
            : (trimmed as NSString).expandingTildeInPath

        var isDir: ObjCBool = false
        while !candidate.isEmpty {
            if fileManager.fileExists(atPath: candidate, isDirectory: &isDir), isDir.boolValue {
                return URL(fileURLWithPath: candidate, isDirectory: true)
            }
            let parent = (candidate as NSString).deletingLastPathComponent
            if parent == candidate { break }
            candidate = parent
        }

        let expandedFallback = (fallbackParent as NSString).expandingTildeInPath
        if !expandedFallback.isEmpty,
           fileManager.fileExists(atPath: expandedFallback, isDirectory: &isDir),
           isDir.boolValue {
            return URL(fileURLWithPath: expandedFallback, isDirectory: true)
        }
        return fileManager.homeDirectoryForCurrentUser
    }

    static func resolvePickedWorktreePath(
        selectedDirectoryPath: String,
        isDirectoryEmpty: Bool,
        context: WorktreeDirectoryPickContext,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }
    ) -> ResolvedPickedWorktreePath {
        let normalizedSelected: String
        if selectedDirectoryPath.count > 1 && selectedDirectoryPath.hasSuffix("/") {
            normalizedSelected = String(selectedDirectoryPath.dropLast())
        } else {
            normalizedSelected = selectedDirectoryPath
        }

        if isDirectoryEmpty {
            return ResolvedPickedWorktreePath(
                path: normalizedSelected,
                baseParentDirectory: nil,
                markPathCustomized: true
            )
        }

        let leaf: String
        if context.didManuallyEditPath {
            let expandedCurrent = (context.currentPath.trimmingCharacters(in: .whitespacesAndNewlines) as NSString)
                .expandingTildeInPath
            let existingLeaf = (expandedCurrent as NSString).lastPathComponent
            if !existingLeaf.isEmpty,
               existingLeaf != "/",
               existingLeaf != ".",
               existingLeaf != "..",
               expandedCurrent != normalizedSelected {
                leaf = existingLeaf
            } else {
                leaf = worktreeLeafName(
                    repoName: context.repoName,
                    branchName: context.branchName,
                    fallbackLeaf: context.defaultLeafName
                )
            }
        } else {
            leaf = worktreeLeafName(
                repoName: context.repoName,
                branchName: context.branchName,
                fallbackLeaf: context.defaultLeafName
            )
        }

        let resolvedPath = uniqueChildPath(
            parentDirectory: normalizedSelected,
            preferredLeaf: leaf,
            fileExists: fileExists
        )
        return ResolvedPickedWorktreePath(
            path: resolvedPath,
            baseParentDirectory: normalizedSelected,
            markPathCustomized: context.didManuallyEditPath
        )
    }

    static func promptNewWorktree(
        repoRoot: String,
        repoName: String,
        initialBranch: String = "",
        informativeText: String? = nil,
        confirmTitle: String = String(localized: "Create")
    ) -> WorktreePromptResult? {
        let isRemote = RemoteGitExecutionContext.activeEndpoint(forCwd: repoRoot) != nil
        let parentDir = (repoRoot as NSString).deletingLastPathComponent
        let defaultLeaf = "\(repoName)-wt"
        let initialLeaf = worktreeLeafName(
            repoName: repoName,
            branchName: initialBranch,
            fallbackLeaf: defaultLeaf
        )
        let defaultPath = isRemote
            ? (parentDir as NSString).appendingPathComponent(initialLeaf)
            : uniqueChildPath(parentDirectory: parentDir, preferredLeaf: initialLeaf)

        guard let res = promptTwoFields(
            title: String(localized: "New Worktree"),
            informativeText: informativeText,
            firstLabel: String(localized: "Branch name"),
            firstPlaceholder: "feature/worktree",
            firstDefault: initialBranch,
            secondLabel: String(localized: "Worktree path"),
            secondPlaceholder: defaultPath,
            secondDefault: defaultPath,
            confirmTitle: confirmTitle,
            secondFieldDirectoryPicker: isRemote
                ? nil
                : DirectoryPickerConfig(
                    mode: .worktreeTarget(repoName: repoName, defaultLeafName: defaultLeaf),
                    initialParentDirectory: parentDir,
                    panelMessage: String(localized: "Choose a folder for the new Git worktree.")
                )
        ) else { return nil }

        let sanitizedBranch = WincBranchPickerBuilder.sanitizeBranchName(res.first)
        let directoryPath = res.second.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sanitizedBranch.isEmpty, !directoryPath.isEmpty else { return nil }
        return WorktreePromptResult(branchName: sanitizedBranch, directoryPath: directoryPath)
    }

    static func promptTwoFields(
        title: String,
        informativeText: String? = nil,
        firstLabel: String,
        firstPlaceholder: String,
        firstDefault: String,
        secondLabel: String,
        secondPlaceholder: String,
        secondDefault: String,
        confirmTitle: String,
        secondFieldDirectoryPicker: DirectoryPickerConfig? = nil
    ) -> TwoFieldResult? {
        let alert = NSAlert()
        alert.messageText = title
        if let informativeText, !informativeText.isEmpty {
            alert.informativeText = informativeText
        }
        alert.addButton(withTitle: confirmTitle)
        alert.addButton(withTitle: String(localized: "Cancel"))

        let container = TwoFieldAccessoryView(
            firstLabel: firstLabel,
            firstPlaceholder: firstPlaceholder,
            firstDefault: firstDefault,
            secondLabel: secondLabel,
            secondPlaceholder: secondPlaceholder,
            secondDefault: secondDefault,
            pickerConfig: secondFieldDirectoryPicker
        )

        alert.accessoryView = container
        alert.window.initialFirstResponder = container.field1

        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let first = container.field1.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let second = container.field2.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !first.isEmpty else { return nil }
        return TwoFieldResult(first: first, second: second)
    }

    static func promptStash(title: String, defaultMessage: String?) -> StashPromptResult? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = String(localized: "Save local modifications to a stash entry.")
        alert.addButton(withTitle: String(localized: "Stash"))
        alert.addButton(withTitle: String(localized: "Cancel"))

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 54))
        let field = NSTextField(frame: NSRect(x: 0, y: 28, width: 320, height: 24))
        field.placeholderString = String(localized: "Optional stash message...")
        field.stringValue = defaultMessage ?? ""
        container.addSubview(field)

        let checkbox = NSButton(
            checkboxWithTitle: String(localized: "Include untracked files"),
            target: nil,
            action: nil
        )
        checkbox.frame = NSRect(x: 0, y: 2, width: 320, height: 20)
        checkbox.state = .on
        container.addSubview(checkbox)

        alert.accessoryView = container
        alert.window.initialFirstResponder = field

        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let msg = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return StashPromptResult(
            message: msg.isEmpty ? nil : msg,
            includeUntracked: checkbox.state == .on
        )
    }

    static func promptPullFrom(remotes: [String], defaultBranch: String) -> PullFromResult? {
        guard !remotes.isEmpty else { return nil }
        let alert = NSAlert()
        alert.messageText = String(localized: "Pull From")
        alert.addButton(withTitle: String(localized: "Pull"))
        alert.addButton(withTitle: String(localized: "Cancel"))

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 112))

        let remoteLabel = NSTextField(labelWithString: String(localized: "Remote"))
        remoteLabel.frame = NSRect(x: 0, y: 94, width: 320, height: 16)
        remoteLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        container.addSubview(remoteLabel)

        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 66, width: 320, height: 24), pullsDown: false)
        popup.addItems(withTitles: remotes)
        container.addSubview(popup)

        let branchLabel = NSTextField(labelWithString: String(localized: "Branch"))
        branchLabel.frame = NSRect(x: 0, y: 44, width: 320, height: 16)
        branchLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        container.addSubview(branchLabel)

        let branchField = NSTextField(frame: NSRect(x: 0, y: 18, width: 320, height: 24))
        branchField.stringValue = defaultBranch
        container.addSubview(branchField)

        let rebaseCheck = NSButton(
            checkboxWithTitle: String(localized: "Rebase instead of merge"),
            target: nil,
            action: nil
        )
        rebaseCheck.frame = NSRect(x: 0, y: -4, width: 320, height: 20)
        rebaseCheck.state = .off
        container.addSubview(rebaseCheck)

        alert.accessoryView = container
        alert.window.initialFirstResponder = branchField

        guard alert.runModal() == .alertFirstButtonReturn,
              let remote = popup.selectedItem?.title else { return nil }
        return PullFromResult(
            remote: remote,
            branch: branchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
            rebase: rebaseCheck.state == .on
        )
    }

    static func promptPushTo(remotes: [String], defaultBranch: String) -> PushToResult? {
        guard !remotes.isEmpty else { return nil }
        let alert = NSAlert()
        alert.messageText = String(localized: "Push To")
        alert.addButton(withTitle: String(localized: "Push"))
        alert.addButton(withTitle: String(localized: "Cancel"))

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 136))

        let remoteLabel = NSTextField(labelWithString: String(localized: "Remote"))
        remoteLabel.frame = NSRect(x: 0, y: 118, width: 320, height: 16)
        remoteLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        container.addSubview(remoteLabel)

        let popup = NSPopUpButton(frame: NSRect(x: 0, y: 90, width: 320, height: 24), pullsDown: false)
        popup.addItems(withTitles: remotes)
        container.addSubview(popup)

        let branchLabel = NSTextField(labelWithString: String(localized: "Remote branch"))
        branchLabel.frame = NSRect(x: 0, y: 68, width: 320, height: 16)
        branchLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        container.addSubview(branchLabel)

        let branchField = NSTextField(frame: NSRect(x: 0, y: 42, width: 320, height: 24))
        branchField.stringValue = defaultBranch
        container.addSubview(branchField)

        let forceCheck = NSButton(
            checkboxWithTitle: String(localized: "Force push (--force-with-lease)"),
            target: nil,
            action: nil
        )
        forceCheck.frame = NSRect(x: 0, y: 20, width: 320, height: 20)
        container.addSubview(forceCheck)

        let tagsCheck = NSButton(
            checkboxWithTitle: String(localized: "Push tags (--tags)"),
            target: nil,
            action: nil
        )
        tagsCheck.frame = NSRect(x: 0, y: 0, width: 320, height: 20)
        container.addSubview(tagsCheck)

        alert.accessoryView = container
        alert.window.initialFirstResponder = branchField

        guard alert.runModal() == .alertFirstButtonReturn,
              let remote = popup.selectedItem?.title else { return nil }
        return PushToResult(
            remote: remote,
            branch: branchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
            forceWithLease: forceCheck.state == .on,
            pushTags: tagsCheck.state == .on
        )
    }
}

// MARK: - Winc Git Output Console Window

@MainActor
final class WincGitOutputWindowController: NSObject, NSWindowDelegate {
    static let shared = WincGitOutputWindowController()
    private var window: NSWindow?

    func present(over parent: NSWindow?) {
        if let existing = window {
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let hosting = NSHostingController(rootView: WincGitOutputView())
        let win = EscapeClosableWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 420),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        win.contentViewController = hosting
        win.title = String(localized: "Git Output")
        win.setContentSize(NSSize(width: 700, height: 420))
        win.minSize = NSSize(width: 460, height: 260)
        win.isReleasedWhenClosed = false
        win.delegate = self

        if let parent {
            let pf = parent.frame
            let x = pf.midX - 350
            let y = pf.midY - 210
            win.setFrameOrigin(NSPoint(x: x, y: y))
        } else {
            win.center()
        }

        window = win
        win.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
    }
}

private struct WincGitOutputView: View {
    @ObservedObject private var log = WincGitOutputLog.shared
    @Environment(\.colorScheme) private var colorScheme
    @State private var searchQuery = ""
    @State private var searchFocusTrigger = 0
    @FocusState private var isSearchFocused: Bool
    @ObservedObject private var terminalTheme = AdeckTerminalTheme.shared

    private var palette: WincGitPalette {
        WincGitPalette.forScheme(colorScheme)
    }

    private var filteredEntries: [WincGitOutputEntry] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return log.entries }
        return log.entries.filter { entry in
            entry.command.localizedCaseInsensitiveContains(q)
                || entry.repoName.localizedCaseInsensitiveContains(q)
                || entry.stdout.localizedCaseInsensitiveContains(q)
                || entry.stderr.localizedCaseInsensitiveContains(q)
        }
    }

    private func formattedEntry(_ entry: WincGitOutputEntry) -> String {
        var lines = ["[\(Self.timeFormatter.string(from: entry.timestamp))] [\(entry.repoName)] $ \(entry.command) (exit \(entry.exitCode))"]
        if !entry.stdout.isEmpty { lines.append(entry.stdout) }
        if !entry.stderr.isEmpty { lines.append(entry.stderr) }
        return lines.joined(separator: "\n")
    }

    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        return df
    }()

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "terminal")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.textMuted)
                Text(String(localized: "Git Output"))
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(palette.text)
                Text("(\(log.entries.count))")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(palette.textDim)
                Spacer()

                HStack(spacing: 4) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 10))
                        .foregroundStyle(palette.textDim)
                    TextField(String(localized: "Filter output…"), text: $searchQuery)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11))
                        .frame(width: 150)
                        .focused($isSearchFocused)
                        .autoFocusOnAppear($isSearchFocused, trigger: searchFocusTrigger)
                    if !searchQuery.isEmpty {
                        Button {
                            searchQuery = ""
                            searchFocusTrigger &+= 1
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(palette.textDim)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(palette.cardBg)
                        .overlay(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .strokeBorder(
                                    isSearchFocused ? palette.accent.opacity(0.65) : palette.border,
                                    lineWidth: 0.75
                                )
                        )
                )
                .background {
                    Button("") {
                        searchFocusTrigger &+= 1
                    }
                    .keyboardShortcut("f", modifiers: .command)
                    .frame(width: 0, height: 0)
                    .opacity(0)
                    .accessibilityHidden(true)
                }

                Button(String(localized: "Copy All")) {
                    let combined = filteredEntries.map(formattedEntry).joined(separator: "\n\n")
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(combined, forType: .string)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(filteredEntries.isEmpty)

                Button(String(localized: "Clear")) {
                    log.clear()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(log.entries.isEmpty)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(palette.headerBg)

            Rectangle().fill(palette.border).frame(height: 1)

            if log.entries.isEmpty {
                VStack(spacing: 6) {
                    Spacer()
                    Image(systemName: "terminal")
                        .font(.system(size: 24))
                        .foregroundStyle(palette.textDim)
                    Text(String(localized: "No Git commands recorded yet"))
                        .font(.system(size: 12.5))
                        .foregroundStyle(palette.textMuted)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        // Eager VStack avoids macOS 26 LazyVStack + SelectionOverlay hangs.
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(filteredEntries) { entry in
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text(Self.timeFormatter.string(from: entry.timestamp))
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .foregroundStyle(palette.textDim)
                                        Text(entry.repoName)
                                            .font(.system(size: 10.5, weight: .medium))
                                            .foregroundStyle(palette.textMuted)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(RoundedRectangle(cornerRadius: 3).fill(palette.hoverBg))
                                        Text("$ \(entry.command)")
                                            .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                                            .foregroundStyle(palette.text)
                                            .textSelection(.enabled)
                                        Spacer()
                                        Text("exit \(entry.exitCode)")
                                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(entry.exitCode == 0 ? palette.gitAdded : palette.gitDeleted)
                                    }
                                    if !entry.stdout.isEmpty {
                                        Text(entry.stdout)
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(palette.textMuted)
                                            .textSelection(.enabled)
                                    }
                                    if !entry.stderr.isEmpty {
                                        Text(entry.stderr)
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(entry.exitCode == 0 ? palette.textMuted : palette.gitDeleted)
                                            .textSelection(.enabled)
                                    }
                                }
                                .padding(8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(palette.cardBg)
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                                .strokeBorder(palette.border, lineWidth: 0.75)
                                        )
                                )
                                .id(entry.id)
                                .contextMenu {
                                    Button {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(entry.command, forType: .string)
                                    } label: {
                                        Label(String(localized: "Copy Command"), systemImage: "terminal")
                                    }
                                    let output = [entry.stdout, entry.stderr]
                                        .filter { !$0.isEmpty }
                                        .joined(separator: "\n")
                                    if !output.isEmpty {
                                        Button {
                                            NSPasteboard.general.clearContents()
                                            NSPasteboard.general.setString(output, forType: .string)
                                        } label: {
                                            Label(String(localized: "Copy Output"), systemImage: "doc.plaintext")
                                        }
                                    }
                                    Button {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(formattedEntry(entry), forType: .string)
                                    } label: {
                                        Label(String(localized: "Copy Full Entry"), systemImage: "doc.on.doc")
                                    }
                                }
                            }
                        }
                        .padding(10)
                    }
                    .onChange(of: log.entries.last?.id) { _, lastID in
                        if let lastID {
                            proxy.scrollTo(lastID, anchor: .bottom)
                        }
                    }
                }
            }
        }
        .background(palette.sidebarBg)
    }
}
