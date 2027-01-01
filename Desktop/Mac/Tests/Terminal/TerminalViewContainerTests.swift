//
//  TerminalViewContainerTests.swift
//  Ghostty
//
//  Created by Lukas on 26.02.2026.
//

import SwiftUI
import Testing
@testable import Adeck

class MockTerminalViewContainer: TerminalViewContainer {
    var _windowCornerRadius: CGFloat?
    override var windowThemeFrameView: NSView? {
        NSView()
    }

    override var windowCornerRadius: CGFloat? {
        _windowCornerRadius
    }
}

class MockConfig: Ghostty.Config {
    internal init(backgroundBlur: Ghostty.Config.BackgroundBlur, backgroundColor: Color, backgroundOpacity: Double) {
        self._backgroundBlur = backgroundBlur
        self._backgroundColor = backgroundColor
        self._backgroundOpacity = backgroundOpacity
        super.init(config: nil)
    }

    var _backgroundBlur: Ghostty.Config.BackgroundBlur
    var _backgroundColor: Color
    var _backgroundOpacity: Double

    override var backgroundBlur: Ghostty.Config.BackgroundBlur {
        _backgroundBlur
    }

    override var backgroundColor: Color {
        _backgroundColor
    }

    override var backgroundOpacity: Double {
        _backgroundOpacity
    }
}

struct TerminalViewContainerTests {
    @Test func glassAvailability() async throws {
        let view = await MockTerminalViewContainer {
            EmptyView()
        }

        let config = MockConfig(backgroundBlur: .macosGlassRegular, backgroundColor: .clear, backgroundOpacity: 1)
        await view.ghosttyConfigDidChange(config, preferredBackgroundColor: nil)
        try await Task.sleep(nanoseconds: UInt64(1e8)) // wait for the view to be setup if needed
        if #available(macOS 26.0, *) {
            #expect(view.glassEffectView != nil)
        } else {
            #expect(view.glassEffectView == nil)
        }
    }

    @MainActor
    @Test func reclaimAndRestoreWincRenderBuffersWalksNestedViewHierarchy() {
        final class MockWincRenderView: NSView, WincReclaimableRenderView {
            var hasBuffers = true
            var reclaimCount = 0
            var restoreCount = 0

            @discardableResult
            func reclaimOffscreenRenderBuffers() -> Bool {
                reclaimCount += 1
                guard hasBuffers else { return false }
                hasBuffers = false
                return true
            }

            func restoreRenderBuffersIfNeeded() {
                restoreCount += 1
                hasBuffers = true
            }
        }

        let root = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        let container = NSView(frame: root.bounds)
        let editor = MockWincRenderView(frame: NSRect(x: 0, y: 0, width: 400, height: 600))
        let conversation = MockWincRenderView(frame: NSRect(x: 400, y: 0, width: 400, height: 600))
        container.addSubview(editor)
        container.addSubview(conversation)
        root.addSubview(container)

        let firstReclaimed = BaseTerminalController.reclaimWincRenderBuffers(in: root)
        #expect(firstReclaimed == 2)
        #expect(!editor.hasBuffers)
        #expect(!conversation.hasBuffers)

        // Second reclaim while already empty reports 0 newly reclaimed views.
        let secondReclaimed = BaseTerminalController.reclaimWincRenderBuffers(in: root)
        #expect(secondReclaimed == 0)

        BaseTerminalController.restoreWincRenderBuffers(in: root)
        #expect(editor.hasBuffers)
        #expect(conversation.hasBuffers)
        #expect(editor.restoreCount == 1)
        #expect(conversation.restoreCount == 1)
    }
}
