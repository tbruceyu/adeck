#if os(macOS)
import AdeckHUD
import AppKit
import SwiftUI

/// Unified native floating guidance capsule shared across raw terminal hints
/// (`@` Bot mention, `^P` resume recall), main workspace onboarding bubbles,
/// and secondary preview page on-demand bubbles.
///
/// Enforces the standardized 3-action contract:
/// 1. Click primary region -> directly trigger entry action
/// 2. "Don't show again" -> permanently suppress this bubble
/// 3. Compact `×` -> temporarily dismiss this presentation without muting permanently
struct FloatingBubbleCapsuleView: View {
    let icon: String
    var iconTint: Color? = nil
    var prefixText: String? = nil
    var shortcutBadge: String? = nil
    let bodyText: String
    let primaryHelp: String
    let accessibilityLabel: String
    var maxContentWidth: CGFloat = 480
    let onTriggerEntry: () -> Void
    let onDismiss: () -> Void
    let onNeverShowAgain: () -> Void
    var onMuteAll: (() -> Void)? = nil
    var onHoverChanged: ((Bool) -> Void)? = nil

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isPrimaryHovered = false
    @State private var isNeverShowHovered = false
    @State private var isDismissHovered = false

    private var resolvedIconTint: Color {
        iconTint ?? AdeckHighlight.accent(for: colorScheme)
    }

    private var hasShortcutBadge: Bool {
        guard let shortcutBadge else { return false }
        return !shortcutBadge.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        HStack(spacing: 6) {
            Button(action: onTriggerEntry) {
                HStack(spacing: 5) {
                    Image(systemName: icon)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(resolvedIconTint)

                    if let prefixText, !prefixText.isEmpty, hasShortcutBadge {
                        Text(prefixText)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: true, vertical: false)
                    }

                    if let shortcutBadge, hasShortcutBadge {
                        Text(verbatim: shortcutBadge)
                            .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                            .foregroundStyle(AdeckHighlight.foreground(for: colorScheme))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .fill(AdeckHighlight.softFill(for: colorScheme))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .strokeBorder(
                                        AdeckHighlight.softBorder(for: colorScheme),
                                        lineWidth: 0.6
                                    )
                            )
                            .fixedSize(horizontal: true, vertical: false)
                    }

                    Text(bodyText)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .padding(.vertical, 2)
                .padding(.horizontal, 3)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isPrimaryHovered ? Color.primary.opacity(0.065) : Color.clear)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isPrimaryHovered = $0 }
            .help(primaryHelp)
            .accessibilityIdentifier("onboarding-bubble-primary-action")

            Rectangle()
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.16 : 0.12))
                .frame(width: 1, height: 12)

            Button(action: onNeverShowAgain) {
                Text(String(localized: "Don't show again"))
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(isNeverShowHovered ? .primary : .secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(isNeverShowHovered ? Color.primary.opacity(0.07) : Color.clear)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isNeverShowHovered = $0 }
            .help(String(localized: "Never show this tip again"))
            .accessibilityIdentifier("onboarding-bubble-never-show")

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(isDismissHovered ? .primary : .secondary)
                    .frame(width: 18, height: 18)
                    .background(
                        Circle()
                            .fill(isDismissHovered ? Color.primary.opacity(0.09) : Color.clear)
                    )
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .onHover { isDismissHovered = $0 }
            .help(String(localized: "Dismiss"))
            .accessibilityLabel(String(localized: "Dismiss"))
            .accessibilityIdentifier("onboarding-bubble-dismiss")
        }
        .padding(.leading, 10)
        .padding(.trailing, 7)
        .padding(.vertical, 5)
        .frame(maxWidth: max(220, maxContentWidth), alignment: .leading)
        .fixedSize(horizontal: true, vertical: true)
        .background(
            Capsule()
                .fill(.regularMaterial)
        )
        .overlay(
            Capsule()
                .strokeBorder(
                    AdeckHighlight.softBorder(for: colorScheme),
                    lineWidth: 0.8
                )
        )
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.28 : 0.14), radius: 8, y: 2)
        .onHover { hovering in
            onHoverChanged?(hovering)
        }
        .contextMenu {
            Button(action: onTriggerEntry) {
                Label(primaryHelp, systemImage: icon)
            }
            Divider()
            Button(action: onDismiss) {
                Label(String(localized: "Dismiss"), systemImage: "xmark")
            }
            Button(action: onNeverShowAgain) {
                Label(String(localized: "Don't show again"), systemImage: "eye.slash")
            }
            if let onMuteAll {
                Divider()
                Button(action: onMuteAll) {
                    Label(String(localized: "Disable All Guidance Bubbles"), systemImage: "bell.slash")
                }
            }
        }
        .transition(
            reduceMotion
                ? .opacity
                : .opacity.combined(with: .move(edge: .bottom))
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityIdentifier("onboarding-floating-bubble")
    }
}

// MARK: - Secondary Page On-Demand Bubble Host Modifier

/// Lightweight SwiftUI modifier allowing any secondary page (e.g. `WincWorkspaceView`,
/// `DiffReviewWindow`) — whether hosted inside an embedded tool tab or standalone
/// secondary window — to participate in the unified on-demand floating bubble system.
private struct SecondaryPageFloatingBubbleHostModifier: ViewModifier {
    let scope: FloatingBubbleSurfaceScope
    let isEligible: Bool
    let onTriggerEntry: (String) -> Void

    @ObservedObject private var coordinator = FloatingBubbleCoordinator.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hostWindowID: ObjectIdentifier?
    @State private var registrationToken = UUID()

    private var activePresentation: FloatingBubblePresentation? {
        guard isEligible,
              let hostWindowID,
              let presentation = coordinator.activePresentation,
              presentation.surfaceScope == scope,
              presentation.targetWindowID == hostWindowID else {
            return nil
        }
        return presentation
    }

    func body(content: Content) -> some View {
        content
            .background(
                FloatingBubbleWindowProbe { window in
                    let resolvedID = window.map(ObjectIdentifier.init)
                    guard resolvedID != hostWindowID else { return }
                    if let previous = hostWindowID {
                        coordinator.leaveSecondaryPage(
                            token: registrationToken,
                            windowID: previous
                        )
                    }
                    hostWindowID = resolvedID
                    syncRegistration()
                }
                .allowsHitTesting(false)
            )
            .overlay(alignment: .bottomTrailing) {
                if let presentation = activePresentation {
                    FloatingBubbleCapsuleView(
                        icon: presentation.icon,
                        iconTint: presentation.iconTint,
                        prefixText: presentation.prefixText,
                        shortcutBadge: presentation.shortcutBadge,
                        bodyText: presentation.bodyText,
                        primaryHelp: presentation.primaryHelp,
                        accessibilityLabel: presentation.accessibilityLabel,
                        onTriggerEntry: {
                            onTriggerEntry(presentation.bubbleID)
                            coordinator.noteEntryTriggeredFromSecondaryPage(presentation.bubbleID)
                        },
                        onDismiss: {
                            coordinator.dismissActiveTemporarily()
                        },
                        onNeverShowAgain: {
                            coordinator.neverShowActiveAgain()
                        },
                        onMuteAll: {
                            coordinator.muteAllBubbles()
                        },
                        onHoverChanged: { hovering in
                            coordinator.setHovering(hovering)
                        }
                    )
                    .padding(12)
                }
            }
            .animation(
                reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.24, dampingFraction: 0.88),
                value: activePresentation?.bubbleID
            )
            .onAppear {
                syncRegistration()
            }
            .onChange(of: isEligible) { _, _ in
                syncRegistration()
            }
            .onDisappear {
                if let hostWindowID {
                    coordinator.leaveSecondaryPage(
                        token: registrationToken,
                        windowID: hostWindowID
                    )
                }
            }
    }

    private func syncRegistration() {
        guard let hostWindowID else { return }
        if isEligible {
            coordinator.enterSecondaryPage(
                token: registrationToken,
                scope: scope,
                windowID: hostWindowID,
                supportsReviewAnnotations: scope == .codeOrDiffPreview
            )
        } else {
            coordinator.leaveSecondaryPage(
                token: registrationToken,
                windowID: hostWindowID
            )
        }
    }
}

private struct FloatingBubbleWindowProbe: NSViewRepresentable {
    let onWindowChange: (NSWindow?) -> Void

    func makeNSView(context: Context) -> ProbeNSView {
        let view = ProbeNSView()
        view.onWindowChange = onWindowChange
        return view
    }

    func updateNSView(_ nsView: ProbeNSView, context: Context) {
        nsView.onWindowChange = onWindowChange
        if nsView.window != nsView.lastReportedWindow {
            nsView.reportWindow()
        }
    }

    final class ProbeNSView: NSView {
        var onWindowChange: ((NSWindow?) -> Void)?
        weak var lastReportedWindow: NSWindow?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            reportWindow()
        }

        func reportWindow() {
            lastReportedWindow = window
            let currentWindow = window
            DispatchQueue.main.async { [weak self] in
                self?.onWindowChange?(currentWindow)
            }
        }
    }
}

extension View {
    /// Attaches an on-demand floating guidance bubble slot scoped to a secondary page.
    func floatingBubbleHost(
        scope: FloatingBubbleSurfaceScope,
        isEligible: Bool = true,
        onTriggerEntry: @escaping (String) -> Void
    ) -> some View {
        modifier(
            SecondaryPageFloatingBubbleHostModifier(
                scope: scope,
                isEligible: isEligible,
                onTriggerEntry: onTriggerEntry
            )
        )
    }
}
#endif
