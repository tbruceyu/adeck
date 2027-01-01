import AdeckHUD
import SwiftUI

/// A sleek titlebar pill displaying update status, shortcut hints (`⌘U`), and
/// an optional quick-dismiss segment (`Dismiss ⌥⇧U`) modeled after Otty's
/// unobtrusive update banner.
struct UpdatePill: View {
    /// The update view model that provides the current state and information.
    @ObservedObject var model: UpdateViewModel

    @Environment(\.colorScheme) private var colorScheme

    /// Task for auto-dismissing the up-to-date state.
    @State private var resetTask: Task<Void, Never>?
    @State private var isPrimaryHovered = false
    @State private var isDismissHovered = false

    /// The font used for the pill primary text.
    private let textFont = NSFont.systemFont(ofSize: 11.5, weight: .medium)

    var body: some View {
        if !model.state.isHidden {
            pillContainer
                .transition(.opacity.combined(with: .scale(scale: 0.95)))
                .onChange(of: model.state) { newState in
                    resetTask?.cancel()
                    if case .notFound(let notFound) = newState {
                        resetTask = Task { [weak model] in
                            try? await Task.sleep(for: .seconds(8))
                            guard !Task.isCancelled, case .notFound? = model?.state else { return }
                            model?.state = .idle
                            notFound.acknowledgement()
                        }
                    } else {
                        resetTask = nil
                    }
                }
        }
    }

    private var pillFill: Color {
        if case .error = model.state {
            return Color.orange.opacity(colorScheme == .dark ? 0.16 : 0.12)
        }
        return colorScheme == .dark
            ? Color.white.opacity(0.085)
            : Color.black.opacity(0.055)
    }

    private var pillBorder: Color {
        if case .error = model.state {
            return Color.orange.opacity(colorScheme == .dark ? 0.35 : 0.28)
        }
        return Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.12)
    }

    private var segmentHoverFill: Color {
        Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.06)
    }

    private var pillContainer: some View {
        HStack(spacing: 0) {
            primarySegment

            if model.pillAllowsDismiss {
                Rectangle()
                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.16 : 0.14))
                    .frame(width: 1, height: 12)

                dismissSegment
            }
        }
        .background(
            Capsule()
                .fill(pillFill)
        )
        .overlay(
            Capsule()
                .strokeBorder(pillBorder, lineWidth: 0.75)
        )
        .clipShape(Capsule())
        .contextMenu {
            contextMenuItems
        }
    }

    @ViewBuilder
    private var primarySegment: some View {
        Button(action: handlePrimaryAction) {
            HStack(spacing: 5) {
                leadingIcon
                    .frame(width: 14, height: 14)

                primaryLabel

                if model.pillShowsPrimaryShortcut {
                    Text(verbatim: "⌘U")
                        .font(.system(size: 10.5, weight: .regular))
                        .foregroundStyle(Color.secondary.opacity(0.75))
                        .fixedSize()
                }
            }
            .padding(.leading, 7)
            .padding(.trailing, model.pillAllowsDismiss ? 8 : 9)
            .padding(.vertical, 4)
            .background(isPrimaryHovered ? segmentHoverFill : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isPrimaryHovered = hovering
        }
        .help(primaryTooltip)
        .accessibilityLabel(model.pillPrimaryTitle)
    }

    @ViewBuilder
    private var dismissSegment: some View {
        Button(action: handleDismissAction) {
            HStack(spacing: 4) {
                Text("Close")
                    .font(.system(size: 11.5, weight: .regular))
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
                    .fixedSize()

                Text(verbatim: "⌥⇧U")
                    .font(.system(size: 10.5, weight: .regular))
                    .foregroundStyle(Color.secondary.opacity(0.65))
                    .fixedSize()
            }
            .padding(.leading, 8)
            .padding(.trailing, 9)
            .padding(.vertical, 4)
            .background(isDismissHovered ? segmentHoverFill : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isDismissHovered = hovering
        }
        .help(String(localized: "Dismiss Update Banner"))
        .accessibilityLabel(String(localized: "Dismiss Update Banner"))
    }

    @ViewBuilder
    private var leadingIcon: some View {
        switch model.state {
        case .updateAvailable:
            Image(systemName: "arrow.down.circle.fill")
                .font(.system(size: 13.5, weight: .medium))
                .symbolRenderingMode(.palette)
                .foregroundStyle(.white, AdeckHighlight.solidFill)
        case .readyToInstall:
            Image(systemName: "arrow.clockwise.circle.fill")
                .font(.system(size: 13.5, weight: .medium))
                .symbolRenderingMode(.palette)
                .foregroundStyle(.white, AdeckHighlight.solidFill)
        case .error:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color.orange)
        case .notFound:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(Color.green)
        default:
            UpdateBadge(model: model)
                .foregroundStyle(Color.secondary)
        }
    }

    @ViewBuilder
    private var primaryLabel: some View {
        let base = Text(model.pillPrimaryTitle)
            .font(Font(textFont))
            .foregroundStyle(primaryForegroundColor)
            .lineLimit(1)
            .truncationMode(.tail)

        if usesFixedProgressWidth, let width = textWidth {
            base.frame(width: width, alignment: .leading)
        } else {
            base.frame(maxWidth: 180)
                .fixedSize(horizontal: true, vertical: false)
        }
    }

    private var primaryForegroundColor: Color {
        if case .error = model.state {
            return .orange
        }
        return .primary
    }

    private var usesFixedProgressWidth: Bool {
        switch model.state {
        case .downloading, .extracting:
            return true
        default:
            return false
        }
    }

    private var primaryTooltip: String {
        switch model.state {
        case .updateAvailable, .readyToInstall, .permissionRequest, .downloading, .extracting, .error:
            return String(localized: "Open Update Window")
        default:
            return model.text
        }
    }

    /// Calculated width for progress states to prevent resizing as percentages change.
    private var textWidth: CGFloat? {
        let attributes: [NSAttributedString.Key: Any] = [.font: textFont]
        let size = (model.pillPrimaryMaxWidthTitle as NSString).size(withAttributes: attributes)
        return ceil(size.width)
    }

    private func handlePrimaryAction() {
        if case .notFound(let notFound) = model.state {
            model.state = .idle
            notFound.acknowledgement()
            UpdateDialogWindowController.shared.closeDialog()
        } else {
            UpdateDialogWindowController.shared.present(model: model)
        }
    }

    private func handleDismissAction() {
        model.state.dismissBanner()
        UpdateDialogWindowController.shared.closeDialog()
    }

    @ViewBuilder
    private var contextMenuItems: some View {
        Button {
            handlePrimaryAction()
        } label: {
            Text("Open Update Window")
        }

        if case .updateAvailable(let update) = model.state {
            if !update.appcastItem.isInformationOnlyUpdate {
                Button {
                    UpdateDialogWindowController.shared.present(model: model)
                    model.state.confirm()
                } label: {
                    Text(update.stage == .downloaded || update.stage == .installing
                         ? String(localized: "Install and Relaunch")
                         : String(localized: "Download Update"))
                }
            }

            if let notes = update.releaseNotes {
                Button {
                    NSWorkspace.shared.open(notes.url)
                } label: {
                    Text(notes.label)
                }

                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(notes.url.absoluteString, forType: .string)
                } label: {
                    Text("Copy Release Notes URL")
                }
            }

            Divider()

            Button {
                handleDismissAction()
            } label: {
                Text("Remind Me Later")
            }

            Button {
                model.state.skip()
                UpdateDialogWindowController.shared.closeDialog()
            } label: {
                Text("Skip This Version")
            }
        } else if case .readyToInstall = model.state {
            Button {
                model.state.confirm()
            } label: {
                Text("Install and Relaunch")
            }

            Divider()

            Button {
                handleDismissAction()
            } label: {
                Text("Restart Later")
            }
        } else if model.pillAllowsDismiss {
            Divider()

            Button {
                handleDismissAction()
            } label: {
                Text("Close")
            }
        }
    }
}
