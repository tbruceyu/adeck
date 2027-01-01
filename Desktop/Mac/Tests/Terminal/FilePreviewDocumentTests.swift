import AppKit
import AVFoundation
import AdeckHUD
import Foundation
import Testing
import UniformTypeIdentifiers
@testable import Adeck

@Suite
struct FileTreeRefreshTests {
    @Test
    func shellDirectoryOverridesStalePromptReportAndIgnoresChildScripts() throws {
        // Root terminal shell cwd overrides stale OSC 7 prompt reports.
        #expect(
            SidebarDirectoryResolver.directory(
                reported: "/old",
                foreground: "/new",
                executable: "/bin/zsh",
                terminalShell: "/new"
            ) == "/new"
        )
        // A child script running `bash deploy.sh` or subshell `(cd /script-dir && ...)`
        // must not hijack the sidebar even if it also emits OSC 7 for `/script-dir`.
        #expect(
            SidebarDirectoryResolver.directory(
                reported: "/script-dir",
                foreground: "/script-dir",
                executable: "/bin/bash",
                terminalShell: "/project"
            ) == "/project"
        )
        // Without a verified terminal root shell, a foreground shell binary (e.g. a
        // standalone script invocation) must not override `reported`.
        #expect(
            SidebarDirectoryResolver.directory(
                reported: "/project",
                foreground: "/script-dir",
                executable: "/bin/bash"
            ) == "/project"
        )
        // SSH and non-shell fallbacks keep `reported` (or `foreground` when nil).
        #expect(
            SidebarDirectoryResolver.directory(
                reported: "/remote",
                foreground: "/local",
                executable: "/usr/bin/ssh",
                terminalShell: "/local"
            ) == "/remote"
        )
        #expect(
            SidebarDirectoryResolver.directory(
                reported: "/project",
                foreground: "/child",
                executable: "/usr/bin/git",
                terminalShell: "/project"
            ) == "/project"
        )
        #expect(
            SidebarDirectoryResolver.directory(
                reported: nil,
                foreground: "/project",
                executable: nil
            ) == "/project"
        )

        // Symlinked logical paths stay stable when they resolve to the same real directory
        // as `terminalShell`, even if a script temporarily pollutes `reported` via OSC 7.
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-symlink-dir-\(UUID().uuidString)", isDirectory: true)
        let realDir = base.appendingPathComponent("real-project", isDirectory: true)
        let linkDir = base.appendingPathComponent("link-project", isDirectory: false)
        try FileManager.default.createDirectory(at: realDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createSymbolicLink(at: linkDir, withDestinationURL: realDir)

        let physicalPath = realDir.resolvingSymlinksInPath().path
        let logicalPath = linkDir.path
        #expect(
            SidebarDirectoryResolver.directory(
                reported: logicalPath,
                foreground: physicalPath,
                executable: "/bin/zsh",
                terminalShell: physicalPath
            ) == logicalPath
        )
        #expect(
            SidebarDirectoryResolver.directory(
                reported: "/tmp/script-temp",
                foreground: "/tmp/script-temp",
                executable: "/bin/bash",
                terminalShell: physicalPath,
                preferredLogical: logicalPath
            ) == logicalPath
        )
    }

    @Test
    func interactiveShellInvocationDistinguishesShellsFromScripts() {
        #expect(SidebarDirectoryResolver.isInteractiveShellInvocation(executable: "/bin/zsh", arguments: ["-/bin/zsh"]))
        #expect(SidebarDirectoryResolver.isInteractiveShellInvocation(executable: "/bin/zsh", arguments: ["/bin/zsh", "-l"]))
        #expect(SidebarDirectoryResolver.isInteractiveShellInvocation(
            executable: "/bin/bash",
            arguments: ["/bin/bash", "--rcfile", "/tmp/ghostty.bash", "-i"]
        ))
        #expect(SidebarDirectoryResolver.isInteractiveShellInvocation(
            executable: "/opt/homebrew/bin/fish",
            arguments: ["/opt/homebrew/bin/fish", "-C", "source /tmp/init.fish"]
        ))
        #expect(!SidebarDirectoryResolver.isInteractiveShellInvocation(
            executable: "/bin/bash",
            arguments: ["/bin/bash", "./scripts/deploy.sh"]
        ))
        #expect(!SidebarDirectoryResolver.isInteractiveShellInvocation(
            executable: "/bin/sh",
            arguments: ["/bin/sh", "-c", "cd /tmp && make"]
        ))
        #expect(!SidebarDirectoryResolver.isInteractiveShellInvocation(
            executable: "/bin/zsh",
            arguments: ["/bin/zsh", "-lc", "cd /tmp && make"]
        ))
        #expect(!SidebarDirectoryResolver.isInteractiveShellInvocation(
            executable: "/bin/bash",
            arguments: ["/bin/bash", "-euo", "pipefail", "./build.sh"]
        ))
        #expect(!SidebarDirectoryResolver.isInteractiveShellInvocation(
            executable: "/usr/bin/python3",
            arguments: ["/usr/bin/python3", "run.py"]
        ))
    }

    @Test
    func terminalShellPIDWalksUpPastChildScriptsAndSubshells() {
        let appPID: pid_t = 500
        let tty: UInt32 = 0x1000_0004
        let otherTTY: UInt32 = 0x1000_0009

        // 1. adeck -> login -> -/bin/zsh -> bash ./deploy.sh -> python3
        let scriptTree: [pid_t: Ghostty.Surface.TTYProcessSnapshot] = [
            999: .init(pid: 999, ppid: appPID, ttyDev: tty, executablePath: "/usr/bin/login", arguments: ["login"]),
            1000: .init(pid: 1000, ppid: 999, ttyDev: tty, executablePath: "/bin/zsh", arguments: ["-/bin/zsh"]),
            2000: .init(pid: 2000, ppid: 1000, ttyDev: tty, executablePath: "/bin/bash", arguments: ["/bin/bash", "./deploy.sh"]),
            2001: .init(pid: 2001, ppid: 2000, ttyDev: tty, executablePath: "/usr/bin/python3", arguments: ["python3", "step.py"]),
        ]
        #expect(
            Ghostty.Surface.resolveTerminalShellPID(
                startingFrom: 2001,
                ttyDev: tty,
                appPID: appPID,
                lookup: { scriptTree[$0] }
            ) == 1000
        )
        #expect(
            Ghostty.Surface.resolveTerminalShellPID(
                startingFrom: 2000,
                ttyDev: tty,
                appPID: appPID,
                lookup: { scriptTree[$0] }
            ) == 1000
        )
        #expect(
            Ghostty.Surface.resolveTerminalShellPID(
                startingFrom: 1000,
                ttyDev: tty,
                appPID: appPID,
                lookup: { scriptTree[$0] }
            ) == 1000
        )

        // 2. Zsh subshell `(cd subdir && make)` shares parent's `-zsh` argv; walk must still land on root shell 1000.
        let subshellTree: [pid_t: Ghostty.Surface.TTYProcessSnapshot] = [
            1000: .init(pid: 1000, ppid: 999, ttyDev: tty, executablePath: "/bin/zsh", arguments: ["-/bin/zsh"]),
            3000: .init(pid: 3000, ppid: 1000, ttyDev: tty, executablePath: "/bin/zsh", arguments: ["-/bin/zsh"]),
        ]
        #expect(
            Ghostty.Surface.resolveTerminalShellPID(
                startingFrom: 3000,
                ttyDev: tty,
                appPID: appPID,
                lookup: { subshellTree[$0] }
            ) == 1000
        )

        // 3. Direct non-shell command (`claude`) spawning `bash -c`: must NOT pick child `bash -c` as terminal shell.
        let directAgentTree: [pid_t: Ghostty.Surface.TTYProcessSnapshot] = [
            1000: .init(pid: 1000, ppid: appPID, ttyDev: tty, executablePath: "/opt/homebrew/bin/claude", arguments: ["claude"]),
            2000: .init(pid: 2000, ppid: 1000, ttyDev: tty, executablePath: "/bin/bash", arguments: ["/bin/bash", "-c", "cd /tmp && ls"]),
        ]
        #expect(
            Ghostty.Surface.resolveTerminalShellPID(
                startingFrom: 2000,
                ttyDev: tty,
                appPID: appPID,
                lookup: { directAgentTree[$0] }
            ) == nil
        )

        // 4. Direct script tab (`login -> bash ./run.sh`): must return nil because root is a script, not an interactive shell.
        let directScriptTree: [pid_t: Ghostty.Surface.TTYProcessSnapshot] = [
            1000: .init(pid: 1000, ppid: 999, ttyDev: tty, executablePath: "/bin/bash", arguments: ["/bin/bash", "./run.sh"]),
        ]
        #expect(
            Ghostty.Surface.resolveTerminalShellPID(
                startingFrom: 1000,
                ttyDev: tty,
                appPID: appPID,
                lookup: { directScriptTree[$0] }
            ) == nil
        )

        // 5. Stops at TTY boundary so unrelated processes on another TTY are never selected.
        let crossTTYTree: [pid_t: Ghostty.Surface.TTYProcessSnapshot] = [
            1000: .init(pid: 1000, ppid: appPID, ttyDev: otherTTY, executablePath: "/bin/zsh", arguments: ["-/bin/zsh"]),
            2000: .init(pid: 2000, ppid: 1000, ttyDev: tty, executablePath: "/usr/bin/python3", arguments: ["python3"]),
        ]
        #expect(
            Ghostty.Surface.resolveTerminalShellPID(
                startingFrom: 2000,
                ttyDev: tty,
                appPID: appPID,
                lookup: { crossTTYTree[$0] }
            ) == nil
        )
    }

    @MainActor
    @Test
    func directoryEventsPreserveExpandedNodesAndSelection() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = FileTreeSidebarModel()
        model.setRoot(root)
        model.setActive(true)
        defer { model.setActive(false) }
        try await waitUntil { model.children.count == 1 && !model.isLoading }
        let node = try #require(model.children.first)
        model.toggleExpanded(node)
        node.loadChildrenIfNeeded()
        model.select(node)
        try await waitUntil { !node.isLoading }

        let newFile = folder.appendingPathComponent("new.txt")
        try "one".write(to: newFile, atomically: true, encoding: .utf8)
        try "root".write(to: root.appendingPathComponent("root.txt"), atomically: true, encoding: .utf8)
        try await waitUntil { node.children.count == 1 && model.children.count == 2 }
        #expect(model.children.first === node)
        #expect(model.isExpanded(node))
        #expect(model.selectedNodeID == node.id)

        let renamed = folder.appendingPathComponent("renamed.txt")
        try FileManager.default.moveItem(at: newFile, to: renamed)
        try await waitUntil { node.children.first?.name == "renamed.txt" }
        try FileManager.default.removeItem(at: renamed)
        try await waitUntil { node.children.isEmpty }

        model.setActive(false)
        try "offline".write(to: folder.appendingPathComponent("offline.txt"), atomically: true, encoding: .utf8)
        model.setActive(true)
        try await waitUntil { node.children.first?.name == "offline.txt" }
        #expect(model.children.first === node)
        #expect(model.isExpanded(node))
        #expect(model.selectedNodeID == node.id)
    }

    @MainActor
    @Test
    func switchingRootsRefreshesCachedDirectories() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let first = root.appendingPathComponent("first")
        let second = root.appendingPathComponent("second")
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = FileTreeSidebarModel()
        model.setRoot(first)
        model.setActive(true)
        defer { model.setActive(false) }
        try await waitUntil { !model.isLoading }
        model.setRoot(second)
        try await waitUntil { !model.isLoading }
        try "cached".write(to: first.appendingPathComponent("cached.txt"), atomically: true, encoding: .utf8)
        model.setRoot(first)
        try await waitUntil { model.children.first?.name == "cached.txt" }
    }

    @Test
    func tapDetectorRequiresDoubleTapOnSameItemWithinInterval() {
        var detector = FileTreeTapDetector()
        let t0 = Date(timeIntervalSinceReferenceDate: 1000)

        let tap1 = detector.registerTap(id: "/a.txt", at: t0, doubleClickInterval: 0.5)
        let tap2 = detector.registerTap(id: "/a.txt", at: t0.addingTimeInterval(0.2), doubleClickInterval: 0.5)
        let tap3 = detector.registerTap(id: "/a.txt", at: t0.addingTimeInterval(0.3), doubleClickInterval: 0.5)
        #expect(!tap1)
        #expect(tap2)
        // A rapid third tap starts a fresh click sequence instead of reopening.
        #expect(!tap3)

        // Tapping another item resets the sequence.
        let tap4 = detector.registerTap(id: "/b.txt", at: t0.addingTimeInterval(0.35), doubleClickInterval: 0.5)
        let tap5 = detector.registerTap(id: "/b.txt", at: t0.addingTimeInterval(0.6), doubleClickInterval: 0.5)
        #expect(!tap4)
        #expect(tap5)

        // Tapping after the interval expires only selects.
        let tap6 = detector.registerTap(id: "/c.txt", at: t0.addingTimeInterval(1.0), doubleClickInterval: 0.5)
        let tap7 = detector.registerTap(id: "/c.txt", at: t0.addingTimeInterval(1.6), doubleClickInterval: 0.5)
        #expect(!tap6)
        #expect(!tap7)

        detector.reset()
        let tap8 = detector.registerTap(id: "/c.txt", at: t0.addingTimeInterval(1.7), doubleClickInterval: 0.5)
        #expect(!tap8)
    }

    @Test
    func dragItemProviderProducesEscapedOriginalPathWithoutFileURLStaging() async throws {
        let url = URL(fileURLWithPath: "/tmp/my folder/../my folder/notes 中文.md")
        let provider = FileTreeDragItemProvider.make(for: url)
        #expect(provider.hasItemConformingToTypeIdentifier(UTType.utf8PlainText.identifier))
        #expect(!provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier))

        let data: Data = try await withCheckedThrowingContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: UTType.utf8PlainText.identifier) { data, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let data {
                    continuation.resume(returning: data)
                } else {
                    continuation.resume(throwing: CocoaError(.fileReadUnknown))
                }
            }
        }

        let pasteboard = NSPasteboard.withUniqueName()
        let item = NSPasteboardItem()
        item.setData(data, forType: .string)
        pasteboard.writeObjects([item])

        #expect(pasteboard.getOpinionatedStringContents() == Ghostty.Shell.escape(url.standardizedFileURL.path))

        let directory = URL(fileURLWithPath: "/tmp/my folder/sub dir", isDirectory: true)
        #expect(FileTreeDragItemProvider.escapedPath(for: directory) == #"/tmp/my\ folder/sub\ dir"#)
    }

    @Test
    func itemOperationsResolveCreationDirectoryForFilesAndFolders() {
        let folder = URL(fileURLWithPath: "/tmp/workspace/src", isDirectory: true)
        let file = folder.appendingPathComponent("main.swift")

        #expect(
            FileTreeItemOperations.creationDirectory(for: folder, isDirectory: true).path
                == folder.standardizedFileURL.path
        )
        #expect(
            FileTreeItemOperations.creationDirectory(for: file, isDirectory: false).path
                == folder.standardizedFileURL.path
        )
    }

    @MainActor
    @Test
    func refreshAllReloadsExpandedDirectoriesWhilePreservingSelection() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let model = FileTreeSidebarModel()
        model.setRoot(root)
        try await waitUntil { model.children.count == 1 && !model.isLoading }

        let node = try #require(model.children.first)
        model.toggleExpanded(node)
        node.loadChildrenIfNeeded()
        model.select(node)
        try await waitUntil { !node.isLoading }

        // Model is inactive so FSEvents are not running; explicit refreshAll must pick up changes.
        try "hello".write(to: folder.appendingPathComponent("added.txt"), atomically: true, encoding: .utf8)
        model.refreshAll()
        try await waitUntil { node.children.first?.name == "added.txt" }
        #expect(model.isExpanded(node))
        #expect(model.selectedNodeID == node.id)
    }

    @MainActor
    private func waitUntil(sourceLocation: SourceLocation = #_sourceLocation, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(6))
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(condition(), sourceLocation: sourceLocation)
    }
}

@Suite
@MainActor
struct FilePreviewRoutingTests {
    @Test
    func previewTypesDefaultOnAndDisableIndependently() throws {
        let suite = "FilePreviewRoutingTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(FilePreviewController.routingDecision(
            kind: .markdown,
            fallbackToSystemOpen: true,
            defaults: defaults
        ) == .preview)
        defaults.set(false, forKey: "FilePreview.markdownEnabled")
        #expect(FilePreviewController.routingDecision(
            kind: .markdown,
            fallbackToSystemOpen: true,
            defaults: defaults
        ) == .systemOpen)
        #expect(FilePreviewController.routingDecision(
            kind: .markdown,
            fallbackToSystemOpen: false,
            defaults: defaults
        ) == .none)
        #expect(FilePreviewController.routingDecision(
            kind: .image,
            fallbackToSystemOpen: true,
            defaults: defaults
        ) == .preview)
    }

    @Test
    func fileExtensionsCanBeDisabledIndependently() throws {
        let suite = "FilePreviewRoutingTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let markdown = URL(fileURLWithPath: "/tmp/readme.md")
        let longMarkdown = URL(fileURLWithPath: "/tmp/readme.markdown")

        FilePreviewSettings.setEnabled(false, forFormat: "md", defaults: defaults)
        #expect(FilePreviewController.routingDecision(
            url: markdown,
            kind: .markdown,
            fallbackToSystemOpen: true,
            defaults: defaults
        ) == .systemOpen)
        #expect(FilePreviewController.routingDecision(
            url: longMarkdown,
            kind: .markdown,
            fallbackToSystemOpen: true,
            defaults: defaults
        ) == .preview)
    }

    @Test
    func unsupportedFilesRespectFallbackPolicy() throws {
        let suite = "FilePreviewRoutingTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(FilePreviewController.routingDecision(
            kind: nil,
            fallbackToSystemOpen: true,
            defaults: defaults
        ) == .systemOpen)
        #expect(FilePreviewController.routingDecision(
            kind: nil,
            fallbackToSystemOpen: false,
            defaults: defaults
        ) == .none)
    }
}

@Suite
@MainActor
struct FilePreviewKeyboardRoutingTests {
    @Test
    func copyShortcutsMatchOnlyUnmodifiedC() throws {
        let commandC = try #require(keyEvent(modifiers: .command))
        let controlC = try #require(keyEvent(modifiers: .control))
        let shiftedCommandC = try #require(keyEvent(modifiers: [.command, .shift]))
        let commandX = try #require(keyEvent(keyCode: 7, modifiers: .command))
        let plainC = try #require(keyEvent(modifiers: []))

        #expect(FilePreviewKeyboardRouting.isCopyShortcut(commandC))
        #expect(FilePreviewKeyboardRouting.isCopyShortcut(controlC))
        #expect(!FilePreviewKeyboardRouting.isCopyShortcut(shiftedCommandC))
        #expect(!FilePreviewKeyboardRouting.isCopyShortcut(commandX))
        #expect(!FilePreviewKeyboardRouting.isCopyShortcut(plainC))
    }

    @Test
    func findShortcutsMatchVSCodeBindings() throws {
        let cmdF = try #require(keyEvent(keyCode: 3, characters: "f", modifiers: .command))
        let cmdG = try #require(keyEvent(keyCode: 5, characters: "g", modifiers: .command))
        let shiftCmdG = try #require(keyEvent(keyCode: 5, characters: "G", modifiers: [.command, .shift]))
        let optCmdC = try #require(keyEvent(keyCode: 8, characters: "ç", modifiers: [.command, .option]))
        let optCmdW = try #require(keyEvent(keyCode: 13, characters: "∑", modifiers: [.command, .option]))
        let optCmdR = try #require(keyEvent(keyCode: 15, characters: "®", modifiers: [.command, .option]))
        let optCmdL = try #require(keyEvent(keyCode: 37, characters: "¬", modifiers: [.command, .option]))
        let plainF = try #require(keyEvent(keyCode: 3, characters: "f", modifiers: []))

        #expect(FilePreviewKeyboardRouting.findAction(for: cmdF) == .open)
        #expect(FilePreviewKeyboardRouting.findAction(for: cmdG) == .nextMatch)
        #expect(FilePreviewKeyboardRouting.findAction(for: shiftCmdG) == .previousMatch)
        #expect(FilePreviewKeyboardRouting.findAction(for: optCmdC) == .toggleMatchCase)
        #expect(FilePreviewKeyboardRouting.findAction(for: optCmdW) == .toggleMatchWholeWord)
        #expect(FilePreviewKeyboardRouting.findAction(for: optCmdR) == .toggleRegularExpression)
        #expect(FilePreviewKeyboardRouting.findAction(for: optCmdL) == .toggleFindInSelection)
        #expect(FilePreviewKeyboardRouting.findAction(for: plainF) == nil)
    }

    @Test
    func searchControllerLifecycleAndNavigationWrapAround() {
        let controller = FilePreviewSearchController(supportsSearch: true)
        #expect(!controller.isPresented)

        controller.open(seedFromSelection: true)
        #expect(controller.isPresented)
        #expect(controller.seedFromSelectionToken != nil)

        controller.applySeededSelection("line1\r\nline2")
        #expect(controller.query == "line1\nline2")
        #expect(controller.normalizedQuery == "line1\nline2")

        controller.updateResult(PreviewWebSearchResult(count: 3, activeIndex: 0, error: nil))
        controller.selectPreviousMatch()
        #expect(controller.activeMatchIndex == 2)
        controller.selectNextMatch()
        #expect(controller.activeMatchIndex == 0)

        controller.toggleMatchCase()
        controller.toggleMatchWholeWord()
        controller.toggleRegularExpression()
        controller.toggleFindInSelection()
        #expect(controller.options.matchCase)
        #expect(controller.options.matchWholeWord)
        #expect(controller.options.useRegularExpression)
        #expect(controller.findInSelection)

        controller.close()
        #expect(!controller.isPresented)
        #expect(!controller.findInSelection)
        #expect(controller.result == .empty)
    }

    @Test
    func standardEditShortcutMatchingSupportsAllEditingActions() throws {
        let cmdC = try #require(keyEvent(keyCode: 8, characters: "c", modifiers: .command))
        let cmdX = try #require(keyEvent(keyCode: 7, characters: "x", modifiers: .command))
        let cmdV = try #require(keyEvent(keyCode: 9, characters: "v", modifiers: .command))
        let cmdA = try #require(keyEvent(keyCode: 0, characters: "a", modifiers: .command))
        let cmdZ = try #require(keyEvent(keyCode: 6, characters: "z", modifiers: .command))
        let shiftCmdZ = try #require(keyEvent(keyCode: 6, characters: "Z", modifiers: [.command, .shift]))
        let capsLockCmdV = try #require(keyEvent(keyCode: 9, characters: "V", modifiers: [.command, .capsLock]))
        let nonLatinCmdC = try #require(keyEvent(keyCode: 8, characters: "ç", modifiers: .command))
        let shiftCmdC = try #require(keyEvent(keyCode: 8, characters: "C", modifiers: [.command, .shift]))
        let optionCmdV = try #require(keyEvent(keyCode: 9, characters: "v", modifiers: [.command, .option]))
        let plainV = try #require(keyEvent(keyCode: 9, characters: "v", modifiers: []))

        #expect(StandardTextEditingShortcuts.action(for: cmdC) == .copy)
        #expect(StandardTextEditingShortcuts.action(for: cmdX) == .cut)
        #expect(StandardTextEditingShortcuts.action(for: cmdV) == .paste)
        #expect(StandardTextEditingShortcuts.action(for: cmdA) == .selectAll)
        #expect(StandardTextEditingShortcuts.action(for: cmdZ) == .undo)
        #expect(StandardTextEditingShortcuts.action(for: shiftCmdZ) == .redo)
        #expect(StandardTextEditingShortcuts.action(for: capsLockCmdV) == .paste)
        #expect(StandardTextEditingShortcuts.action(for: nonLatinCmdC) == .copy)
        #expect(StandardTextEditingShortcuts.action(for: shiftCmdC) == nil)
        #expect(StandardTextEditingShortcuts.action(for: optionCmdV) == nil)
        #expect(StandardTextEditingShortcuts.action(for: plainV) == nil)
    }

    @Test
    func standardEditShortcutsRouteCutCopyPasteSelectAllUndoRedoInTextField() throws {
        let pasteboard = NSPasteboard.general
        let savedString = pasteboard.string(forType: .string)
        defer {
            pasteboard.clearContents()
            if let savedString {
                pasteboard.setString(savedString, forType: .string)
            }
        }

        let window = EscapeClosableWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 100),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        let field = NSTextField(frame: NSRect(x: 10, y: 10, width: 260, height: 24))
        window.contentView?.addSubview(field)
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        #expect(window.makeFirstResponder(field))
        let editor = try #require(window.firstResponder as? NSTextView)
        editor.undoManager?.groupsByEvent = false

        // Paste
        pasteboard.clearContents()
        pasteboard.setString("adeck", forType: .string)
        editor.undoManager?.beginUndoGrouping()
        let cmdV = try #require(keyEvent(keyCode: 9, characters: "v", modifiers: .command))
        #expect(StandardTextEditingShortcuts.route(cmdV, in: window))
        editor.undoManager?.endUndoGrouping()
        #expect(field.stringValue == "adeck")

        // Select All + Copy
        let cmdA = try #require(keyEvent(keyCode: 0, characters: "a", modifiers: .command))
        #expect(StandardTextEditingShortcuts.route(cmdA, in: window))
        #expect(editor.selectedRange() == NSRange(location: 0, length: 7))

        pasteboard.clearContents()
        let cmdC = try #require(keyEvent(keyCode: 8, characters: "c", modifiers: .command))
        #expect(StandardTextEditingShortcuts.route(cmdC, in: window))
        #expect(pasteboard.string(forType: .string) == "adeck")

        // Cut
        pasteboard.clearContents()
        editor.undoManager?.beginUndoGrouping()
        let cmdX = try #require(keyEvent(keyCode: 7, characters: "x", modifiers: .command))
        #expect(StandardTextEditingShortcuts.route(cmdX, in: window))
        editor.undoManager?.endUndoGrouping()
        #expect(field.stringValue == "")
        #expect(pasteboard.string(forType: .string) == "adeck")

        // Undo + Redo
        let cmdZ = try #require(keyEvent(keyCode: 6, characters: "z", modifiers: .command))
        #expect(StandardTextEditingShortcuts.route(cmdZ, in: window))
        #expect(field.stringValue == "adeck")

        let shiftCmdZ = try #require(keyEvent(keyCode: 6, characters: "Z", modifiers: [.command, .shift]))
        #expect(StandardTextEditingShortcuts.route(shiftCmdZ, in: window))
        #expect(field.stringValue == "")
    }

    @Test
    func standardEditShortcutsProtectSecureFieldFromCopyAndCutWhileAllowingPaste() throws {
        let pasteboard = NSPasteboard.general
        let savedString = pasteboard.string(forType: .string)
        defer {
            pasteboard.clearContents()
            if let savedString {
                pasteboard.setString(savedString, forType: .string)
            }
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 100),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        let secureField = NSSecureTextField(frame: NSRect(x: 10, y: 10, width: 260, height: 24))
        window.contentView?.addSubview(secureField)
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        #expect(window.makeFirstResponder(secureField))

        pasteboard.clearContents()
        pasteboard.setString("token-123", forType: .string)
        let cmdV = try #require(keyEvent(keyCode: 9, characters: "v", modifiers: .command))
        #expect(StandardTextEditingShortcuts.route(cmdV, in: window))
        #expect(secureField.stringValue == "token-123")

        let cmdA = try #require(keyEvent(keyCode: 0, characters: "a", modifiers: .command))
        #expect(StandardTextEditingShortcuts.route(cmdA, in: window))

        pasteboard.clearContents()
        pasteboard.setString("sentinel", forType: .string)
        let cmdC = try #require(keyEvent(keyCode: 8, characters: "c", modifiers: .command))
        #expect(StandardTextEditingShortcuts.route(cmdC, in: window))
        #expect(pasteboard.string(forType: .string) == "sentinel")

        let cmdX = try #require(keyEvent(keyCode: 7, characters: "x", modifiers: .command))
        #expect(StandardTextEditingShortcuts.route(cmdX, in: window))
        #expect(secureField.stringValue == "token-123")
        #expect(pasteboard.string(forType: .string) == "sentinel")
    }

    private func keyEvent(
        keyCode: UInt16 = 8,
        characters: String = "c",
        modifiers: NSEvent.ModifierFlags
    ) -> NSEvent? {
        NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: keyCode
        )
    }
}

@Suite
struct HangWatchdogTests {
    @Test
    func menuTrackingSuspendsAndResetsStallDetection() {
        let start = Date(timeIntervalSinceReferenceDate: 100)
        var state = HangWatchdog.State(lastHeartbeat: start)

        #expect(state.shouldAbort(at: start.addingTimeInterval(3), stallLimit: 3))
        state.menuTrackingDidBegin(at: start.addingTimeInterval(4))
        #expect(!state.shouldAbort(at: start.addingTimeInterval(30), stallLimit: 3))
        state.menuTrackingDidEnd(at: start.addingTimeInterval(30))
        // The selected item's action runs right after tracking ends, so a
        // missing heartbeat is not yet a stall.
        #expect(!state.shouldAbort(at: start.addingTimeInterval(30.5), stallLimit: 3))
        #expect(!state.shouldAbort(
            at: start.addingTimeInterval(30 + HangWatchdog.State.menuSettlingLimit - 0.1),
            stallLimit: 3
        ))
        #expect(state.shouldAbort(
            at: start.addingTimeInterval(30 + HangWatchdog.State.menuSettlingLimit + 3),
            stallLimit: 3
        ))
    }

    @Test
    func menuSettlingWindowExpiresOnceHeartbeatsResume() {
        let start = Date(timeIntervalSinceReferenceDate: 400)
        var state = HangWatchdog.State(lastHeartbeat: start)

        state.menuTrackingDidBegin(at: start)
        state.menuTrackingDidEnd(at: start)
        // Heartbeats resume after the action finishes, which clears staleness.
        state.heartbeat(at: start.addingTimeInterval(1))
        #expect(!state.shouldAbort(at: start.addingTimeInterval(2), stallLimit: 3))
        #expect(state.shouldAbort(at: start.addingTimeInterval(5), stallLimit: 3))
    }

    @Test
    func nestedMenusRemainPausedUntilAllTrackingEnds() {
        let start = Date(timeIntervalSinceReferenceDate: 200)
        var state = HangWatchdog.State(lastHeartbeat: start)

        state.menuTrackingDidBegin(at: start)
        state.menuTrackingDidBegin(at: start)
        state.menuTrackingDidEnd(at: start.addingTimeInterval(10))
        #expect(state.menuTrackingDepth == 1)
        #expect(!state.shouldAbort(at: start.addingTimeInterval(20), stallLimit: 3))
        state.menuTrackingDidEnd(at: start.addingTimeInterval(20))
        #expect(state.menuTrackingDepth == 0)
        // Still inside the post-menu settling window.
        #expect(!state.shouldAbort(
            at: start.addingTimeInterval(20 + HangWatchdog.State.menuSettlingLimit - 0.1),
            stallLimit: 3
        ))
    }
}

@Suite
struct FilePreviewWincTests {
    @Test
    func htmlFileDetectsAsWebPreview() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        for name in ["index.html", "page.htm", "doc.xhtml"] {
            let url = directory.appendingPathComponent(name)
            try "<!doctype html><html><body><h1>Hello</h1></body></html>".write(
                to: url,
                atomically: true,
                encoding: .utf8
            )
            #expect(FilePreviewKind.detect(for: url) == .html)
            #expect(FilePreviewKind.settingsFormat(for: url) == url.pathExtension.lowercased())
            #expect(!FilePreviewKind.usesNativeWinc(url: url, kind: .html))
        }
    }

    @Test
    func allImageFormatsUseNativeWinc() {
        for ext in ["png", "jpg", "webp", "gif", "heic", "tiff", "icns"] {
            let url = URL(fileURLWithPath: "/tmp/sample.\(ext)")
            #expect(FilePreviewKind.usesNativeWinc(url: url, kind: .image))
        }
    }

    @Test
    func webNavigationPolicyAllowsLocalAnchorsAndPagesAndOpensExternalLinks() {
        let dir = URL(fileURLWithPath: "/tmp/site", isDirectory: true)
        let page = dir.appendingPathComponent("index.html")
        let anchor = URL(string: "file:///tmp/site/index.html#section-2")!
        let sibling = dir.appendingPathComponent("about.html")
        let outside = URL(fileURLWithPath: "/tmp/other/secret.html")
        let external = URL(string: "https://example.com")!
        let jsLink = URL(string: "javascript:void(0)")!

        #expect(!PreviewWebNavigationPolicy.shouldOpenExternally(
            destination: anchor,
            currentPageURL: page,
            readAccessRoot: dir,
            isRenderedHTMLPage: true
        ))
        #expect(!PreviewWebNavigationPolicy.shouldOpenExternally(
            destination: sibling,
            currentPageURL: page,
            readAccessRoot: dir,
            isRenderedHTMLPage: true
        ))
        #expect(!PreviewWebNavigationPolicy.shouldOpenExternally(
            destination: jsLink,
            currentPageURL: page,
            readAccessRoot: dir,
            isRenderedHTMLPage: true
        ))
        #expect(PreviewWebNavigationPolicy.shouldOpenExternally(
            destination: outside,
            currentPageURL: page,
            readAccessRoot: dir,
            isRenderedHTMLPage: true
        ))
        #expect(PreviewWebNavigationPolicy.shouldOpenExternally(
            destination: external,
            currentPageURL: page,
            readAccessRoot: dir,
            isRenderedHTMLPage: true
        ))
        #expect(PreviewWebNavigationPolicy.shouldOpenExternally(
            destination: sibling,
            currentPageURL: page,
            readAccessRoot: dir,
            isRenderedHTMLPage: false
        ))
    }

    @Test
    func formattedJSONSortsKeys() throws {
        let formatted = try FilePreviewKind.formattedJSON("{\"z\":1,\"a\":2}")
        #expect(formatted.contains("\"a\" : 2"))
        #expect(formatted.contains("\"z\" : 1"))
    }

    @Test
    func detectOffMainSniffsUnknownTextWithoutBlocking() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let url = directory.appendingPathComponent("notes")
        try "hello preview\n".write(to: url, atomically: true, encoding: .utf8)
        let kind = await FilePreviewKind.detectOffMain(for: url)
        #expect(kind == .code)
    }

    @Test
    func detectAllowsLargeCodeAndMarkdownFilesInWinc() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let largeLogURL = directory.appendingPathComponent("server.log")
        FileManager.default.createFile(atPath: largeLogURL.path, contents: Data("log line\n".utf8))
        let handle = try FileHandle(forWritingTo: largeLogURL)
        try handle.truncate(atOffset: 10 * 1024 * 1024)
        try handle.close()
        #expect(FilePreviewKind.detect(for: largeLogURL) == .code)

        let largeMarkdownURL = directory.appendingPathComponent("huge.md")
        FileManager.default.createFile(atPath: largeMarkdownURL.path, contents: Data("# Big\n".utf8))
        let mdHandle = try FileHandle(forWritingTo: largeMarkdownURL)
        try mdHandle.truncate(atOffset: 10 * 1024 * 1024)
        try mdHandle.close()
        #expect(FilePreviewKind.detect(for: largeMarkdownURL) == .markdown)
    }

    @MainActor
    @Test
    func wincEditorFormatsJSONAndSavesBackToDisk() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let url = directory.appendingPathComponent("sample.json")
        try "{\"b\":2,\"a\":1}".write(to: url, atomically: true, encoding: .utf8)

        let controller = WincEditorController()
        #expect(controller.openFile(path: url.path(percentEncoded: false)))
        #expect(!controller.snapshot.isDirty)

        let original = try #require(controller.copyAllText(maxBytes: FilePreviewKind.maxFormatJSONBytes))
        let formatted = try FilePreviewKind.formattedJSON(original)
        controller.replaceAllText(formatted)

        #expect(controller.snapshot.isDirty)
        #expect(controller.copyAllText(maxBytes: FilePreviewKind.maxFormatJSONBytes) == formatted)
        #expect(controller.save())
        #expect(!controller.snapshot.isDirty)
        #expect(try String(contentsOf: url, encoding: .utf8) == formatted)
    }

    @MainActor
    @Test
    func wincEditorOpensImageBytesAndRGBA() {
        let controller = WincEditorController()
        // 2x2 opaque red RGBA buffer
        let rgba = Data([
            255, 0, 0, 255,  255, 0, 0, 255,
            255, 0, 0, 255,  255, 0, 0, 255,
        ])
        let opened = controller.openImageRGBA(
            width: 2,
            height: 2,
            rgba: rgba,
            transparent: false,
            density: 1.0,
            fileSize: 16,
            displayName: "pixel.tiff"
        )
        #expect(opened)
        #expect(controller.snapshot.previewKind == .image)
        #expect(controller.snapshot.mediaWidth == 2)
        #expect(controller.snapshot.mediaHeight == 2)
    }

    @Test
    func wincTabBarLayoutShowsFullFileNamesAndEnforcesMinimumWidth() {
        let shortURL = URL(fileURLWithPath: "/tmp/a.md")
        let longURL = URL(fileURLWithPath: "/tmp/MobileDevicePresenceObserver.swift")

        let (singleLong, _) = WincTabBarLayout.compute(urls: [longURL], availableWidth: 640)
        #expect(singleLong.widths.count == 1)
        // Must not prematurely truncate around 190pt when the tab bar has room.
        #expect(singleLong.widths[0] > 220)
        #expect(!singleLong.isOverflowing)
        #expect(singleLong.scrollViewportWidth == singleLong.totalWidth)

        let (mixed, folders) = WincTabBarLayout.compute(
            urls: [shortURL, longURL],
            availableWidth: 640
        )
        #expect(mixed.widths.count == 2)
        #expect(mixed.widths[0] >= WincTabBarLayout.tabMinWidth)
        #expect(mixed.widths[1] > 220)
        #expect(!mixed.isOverflowing)
        #expect(folders == [nil, nil])
    }

    @Test
    func wincTabBarLayoutHandlesOverflowAndWidthLockAndDuplicateFolders() {
        let urls = [
            URL(fileURLWithPath: "/repo/Sources/Alpha/ContentView.swift"),
            URL(fileURLWithPath: "/repo/Sources/Beta/ContentView.swift"),
            URL(fileURLWithPath: "/repo/Sources/MobileTerminalListObserver.swift"),
            URL(fileURLWithPath: "/repo/Sources/MobileDevicePresenceObserver.swift"),
        ]

        let (overflowLayout, folders) = WincTabBarLayout.compute(urls: urls, availableWidth: 420)
        #expect(folders == ["Alpha", "Beta", nil, nil])
        #expect(overflowLayout.isOverflowing)
        #expect(
            overflowLayout.scrollViewportWidth
                == 420 - WincTabBarLayout.overflowButtonWidth - WincTabBarLayout.overflowButtonGap
        )

        // Mouse-close width lock preserves the closed tab's width on the shifted tab.
        let lock = WincTabBarLayout.WidthLock(index: 0, width: 240)
        let (lockedLayout, _) = WincTabBarLayout.compute(
            urls: Array(urls.dropFirst()),
            availableWidth: 640,
            widthLock: lock
        )
        #expect(lockedLayout.widths[0] == 240)
    }

    @MainActor
    @Test
    func audioFileDetectionAcceptsValidAudioAndRejectsCorruptFiles() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("audio-preview-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        // Empty and text-masquerading audio files must fail validation.
        let emptyWAV = directory.appendingPathComponent("empty.wav")
        try Data().write(to: emptyWAV)
        #expect(FilePreviewKind.detect(for: emptyWAV) == nil)

        let fakeFLAC = directory.appendingPathComponent("fake.flac")
        try "fLaC-not-real-audio".write(to: fakeFLAC, atomically: true, encoding: .utf8)
        #expect(FilePreviewKind.detect(for: fakeFLAC) == nil)

        // Generate a real short PCM WAV file.
        let validWAV = directory.appendingPathComponent("tone.wav")
        do {
            let format = try #require(AVAudioFormat(
                commonFormat: .pcmFormatInt16,
                sampleRate: 44_100,
                channels: 1,
                interleaved: true
            ))
            let file = try AVAudioFile(
                forWriting: validWAV,
                settings: format.settings,
                commonFormat: .pcmFormatInt16,
                interleaved: true
            )
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_410))
            buffer.frameLength = 4_410
            let channel = try #require(buffer.int16ChannelData?[0])
            for i in 0..<4_410 {
                channel[i] = Int16(sin(Double(i) * 2.0 * .pi * 440.0 / 44_100.0) * 12_000.0)
            }
            try file.write(from: buffer)
        }

        #expect(FilePreviewKind.detect(for: validWAV) == .audio)
        #expect(FilePreviewKind.settingsFormat(for: validWAV) == "wav")
        #expect(!FilePreviewKind.usesNativeWinc(url: validWAV, kind: .audio))

        let suite = "AudioPreviewRoutingTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(FilePreviewController.routingDecision(
            url: validWAV,
            kind: .audio,
            fallbackToSystemOpen: true,
            defaults: defaults
        ) == .preview)

        FilePreviewSettings.setEnabled(false, for: .audio, defaults: defaults)
        #expect(FilePreviewController.routingDecision(
            url: validWAV,
            kind: .audio,
            fallbackToSystemOpen: true,
            defaults: defaults
        ) == .systemOpen)
    }

    @Test
    func audioPreviewFormatterFormatsTimesSpecsAndWaveforms() {
        #expect(AudioPreviewFormatter.formatTime(-5) == "0:00")
        #expect(AudioPreviewFormatter.formatTime(.nan) == "0:00")
        #expect(AudioPreviewFormatter.formatTime(5) == "0:05")
        #expect(AudioPreviewFormatter.formatTime(125.9) == "2:05")
        #expect(AudioPreviewFormatter.formatTime(3665) == "1:01:05")

        #expect(AudioPreviewFormatter.formatSampleRate(44_100) == "44.1 kHz")
        #expect(AudioPreviewFormatter.formatSampleRate(48_000) == "48 kHz")
        #expect(AudioPreviewFormatter.formatBitRate(320_000) == "320 kbps")
        #expect(AudioPreviewFormatter.formatBitRate(1_411_200) == "1.4 Mbps")
        #expect(AudioPreviewFormatter.formatRate(1.0) == "1×")
        #expect(AudioPreviewFormatter.formatRate(1.25) == "1.25×")
        #expect(AudioPreviewFormatter.formatRate(1.5) == "1.5×")

        let normalized = AudioPreviewFormatter.normalizeWaveform([0.0, 0.25, 0.5, 1.0])
        #expect(normalized.count == 4)
        #expect(normalized[0] >= 0.08)
        #expect(normalized[3] == 1.0)
        #expect(normalized[1] < normalized[2])

        let silent = AudioPreviewFormatter.normalizeWaveform([0, 0, 0])
        #expect(silent == [0.12, 0.12, 0.12])
    }

    @MainActor
    @Test
    func wincWorkspaceOpensAudioTabWithoutWincBufferAndCleansUp() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("audio-tab-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let validWAV = directory.appendingPathComponent("clip.wav")
        do {
            let format = try #require(AVAudioFormat(
                commonFormat: .pcmFormatInt16,
                sampleRate: 44_100,
                channels: 1,
                interleaved: true
            ))
            let file = try AVAudioFile(
                forWriting: validWAV,
                settings: format.settings,
                commonFormat: .pcmFormatInt16,
                interleaved: true
            )
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2_205))
            buffer.frameLength = 2_205
            try file.write(from: buffer)
        }

        let workspace = WincWorkspaceController()
        let tab = workspace.openTab(url: validWAV, kind: .audio, systemOpenKind: .auto)
        #expect(tab.kind == .audio)
        #expect(tab.tabIconName == "waveform")
        #expect(!tab.usesNativeWinc)
        #expect(!tab.supportsSearch)
        #expect(!tab.supportsReviewAnnotations)
        #expect(!tab.isDirty)
        #expect(tab.audioController != nil)

        workspace.reset()
        #expect(workspace.tabs.isEmpty)
        #expect(tab.audioController?.isPlaying == false)
    }

    @Test
    func codePreviewViewPreferencesDefaultToWrapStickyMinimapAndInlineBlame() throws {
        let suite = "WincEditorViewPreferencesTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(WincEditorViewPreferences.boolValue(
            forKey: WincEditorViewPreferences.wordWrapKey,
            default: true,
            defaults: defaults
        ))
        #expect(WincEditorViewPreferences.boolValue(
            forKey: WincEditorViewPreferences.stickyScrollKey,
            default: true,
            defaults: defaults
        ))
        #expect(WincEditorViewPreferences.boolValue(
            forKey: WincEditorViewPreferences.minimapKey,
            default: true,
            defaults: defaults
        ))
        #expect(WincEditorViewPreferences.boolValue(
            forKey: WincEditorViewPreferences.inlineBlameKey,
            default: true,
            defaults: defaults
        ))

        let snap = WincEditorSnapshot()
        #expect(snap.wordWrap)
        #expect(snap.stickyScroll)
        #expect(snap.minimap)
        #expect(!snap.blameGutterVisible)
        #expect(snap.inlineBlameVisible)

        // Explicit user override to false is preserved.
        defaults.set(false, forKey: WincEditorViewPreferences.wordWrapKey)
        #expect(!WincEditorViewPreferences.boolValue(
            forKey: WincEditorViewPreferences.wordWrapKey,
            default: true,
            defaults: defaults
        ))
    }
}
