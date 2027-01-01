import SwiftUI

extension View {
    func innerShadow<S: Shape, ST: ShapeStyle>(
        using shape: S = Rectangle(),
        stroke: ST = Color.black,
        width: CGFloat = 6,
        blur: CGFloat = 6
    ) -> some View {
        return self
            .overlay(
                shape
                    .stroke(stroke, lineWidth: width)
                    .blur(radius: blur)
                    .mask(shape)
            )
    }
}

enum AutoFocusAppearPolicy {
    /// Determines whether an `autoFocusOnAppear` modifier should claim keyboard
    /// focus during an `.onAppear` callback.
    ///
    /// Views hosted inside shared chrome that AppKit reparents across tab windows
    /// (such as `TabGroupChromeCoordinator`'s right sidebar, left rail, or warm
    /// AdeckDaemon view) receive repeated `.onDisappear`/`.onAppear` pairs on
    /// every tab switch while preserving SwiftUI `@State`. When
    /// `reassertsOnReappear` is `false`, focus is only claimed on initial appear
    /// or when the explicit focus trigger actually changed.
    static func shouldFocusOnAppear(
        focusOnAppear: Bool,
        reassertsOnReappear: Bool,
        hasHandledInitialAppear: Bool,
        triggerChanged: Bool
    ) -> Bool {
        guard focusOnAppear else { return false }
        if reassertsOnReappear {
            return true
        }
        if !hasHandledInitialAppear {
            return true
        }
        return triggerChanged
    }
}

private struct AdeckAutoFocusReassertsOnReappearKey: EnvironmentKey {
    static let defaultValue: Bool = true
}

extension EnvironmentValues {
    /// Controls whether `.autoFocusOnAppear(...)` inside this subtree reclaims
    /// keyboard focus when SwiftUI re-fires `.onAppear` after AppKit reparents
    /// a shared chrome view into another tab window.
    var adeckAutoFocusReassertsOnReappear: Bool {
        get { self[AdeckAutoFocusReassertsOnReappearKey.self] }
        set { self[AdeckAutoFocusReassertsOnReappearKey.self] = newValue }
    }
}

extension View {
    func pointerStyleFromCursor(_ cursor: NSCursor) -> some View {
        if #available(macOS 15.0, *) {
            return self.pointerStyle(.image(
                Image(nsImage: cursor.image),
                hotSpot: .init(x: cursor.hotSpot.x, y: cursor.hotSpot.y)
            ))
        } else {
            return self
        }
    }

    /// Reliably claims keyboard focus on macOS when a search bar, popover,
    /// panel, or window appears (or when `trigger` increments).
    ///
    /// On macOS, setting `@FocusState` synchronously inside `.onAppear` often
    /// loses the race against AppKit making a popover/panel/window key or
    /// mounting a newly toggled `NSTextField`. Deferring to the next runloop
    /// turn with short bounded retries if focus hasn't landed yet handles
    /// inline overlays, popovers, sheets, and standalone windows alike.
    func autoFocusOnAppear<Trigger: Equatable>(
        _ focus: FocusState<Bool>.Binding,
        enabled: Bool = true,
        reassertOnReappear: Bool? = nil,
        trigger: Trigger
    ) -> some View {
        modifier(AutoFocusOnAppearModifier(
            focus: focus,
            focusOnAppear: enabled,
            reassertOnReappearOverride: reassertOnReappear,
            trigger: trigger
        ))
    }

    func autoFocusOnAppear(
        _ focus: FocusState<Bool>.Binding,
        enabled: Bool = true,
        reassertOnReappear: Bool? = nil
    ) -> some View {
        modifier(AutoFocusOnAppearModifier(
            focus: focus,
            focusOnAppear: enabled,
            reassertOnReappearOverride: reassertOnReappear,
            trigger: 0
        ))
    }
}

private struct AutoFocusOnAppearModifier<Trigger: Equatable>: ViewModifier {
    let focus: FocusState<Bool>.Binding
    let focusOnAppear: Bool
    let reassertOnReappearOverride: Bool?
    let trigger: Trigger

    @Environment(\.adeckAutoFocusReassertsOnReappear) private var environmentReassertsOnReappear
    @State private var isMounted = false
    @State private var hasHandledInitialAppear = false
    @State private var lastHandledTrigger: Trigger?
    @State private var focusTask: Task<Void, Never>?

    private var effectiveReassertsOnReappear: Bool {
        reassertOnReappearOverride ?? environmentReassertsOnReappear
    }

    func body(content: Content) -> some View {
        content
            .onAppear {
                isMounted = true
                let shouldFocus = AutoFocusAppearPolicy.shouldFocusOnAppear(
                    focusOnAppear: focusOnAppear,
                    reassertsOnReappear: effectiveReassertsOnReappear,
                    hasHandledInitialAppear: hasHandledInitialAppear,
                    triggerChanged: lastHandledTrigger != trigger
                )
                hasHandledInitialAppear = true
                if shouldFocus {
                    lastHandledTrigger = trigger
                    scheduleFocus()
                }
            }
            .onDisappear {
                isMounted = false
                focusTask?.cancel()
                focusTask = nil
                if !effectiveReassertsOnReappear {
                    focus.wrappedValue = false
                }
            }
            .onChange(of: trigger) { _, newTrigger in
                guard isMounted, focusOnAppear else { return }
                lastHandledTrigger = newTrigger
                scheduleFocus()
            }
            .onChange(of: focusOnAppear) { _, shouldFocus in
                guard isMounted, shouldFocus else { return }
                if !effectiveReassertsOnReappear, lastHandledTrigger == trigger {
                    return
                }
                lastHandledTrigger = trigger
                scheduleFocus()
            }
    }

    private func scheduleFocus() {
        focusTask?.cancel()
        focusTask = Task { @MainActor in
            await Task.yield()
            guard !Task.isCancelled, isMounted else { return }
            focus.wrappedValue = true

            // Short bounded retries cover NSPopover / sheet / newly presented
            // NSWindow transitions where AppKit makes the window key slightly
            // after SwiftUI runs `.onAppear`. Once focus lands, exit early.
            for delayNs in [60_000_000 as UInt64, 80_000_000 as UInt64] {
                try? await Task.sleep(nanoseconds: delayNs)
                guard !Task.isCancelled, isMounted else { return }
                if focus.wrappedValue { return }
                focus.wrappedValue = true
            }
        }
    }
}
