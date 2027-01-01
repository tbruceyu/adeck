import SwiftUI

struct SessionDrawer: View {
    let device: RemoteDevice
    let terminals: [RemoteTerminal]
    var agents: [RemoteAgent] = []
    let selectedID: String?
    let busy: Bool
    let onClose: () -> Void
    let onSelect: (RemoteTerminal) -> Void
    let onCreate: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            header
            if terminals.isEmpty {
                ContentUnavailableView(
                    "No terminals",
                    systemImage: "terminal",
                    description: Text("Create a new terminal connection to get started.")
                )
                .foregroundStyle(Theme.textSecondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(terminals) { terminal in
                            row(terminal)
                        }
                    }
                }
            }
            footer
        }
        .containerRelativeFrame(.horizontal) { width, _ in
            min(312, max(260, floor(width * 0.84)))
        }
        .frame(maxHeight: .infinity)
        .background(Theme.surface.ignoresSafeArea())
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(Theme.border)
                .frame(width: 1)
                .ignoresSafeArea()
        }
        .overlay(alignment: .leading) {
            LinearGradient(
                colors: [.clear, Color.black.opacity(0.06), Color.black.opacity(0.20)],
                startPoint: .leading,
                endPoint: .trailing
            )
            .frame(width: 14)
            .offset(x: -14)
            .ignoresSafeArea()
            .allowsHitTesting(false)
        }
    }

    private var header: some View {
        ZStack {
            Rectangle()
                .fill(Theme.border.opacity(0.001))
            Rectangle()
                .fill(Theme.border)
                .frame(height: 1)
                .frame(maxHeight: .infinity, alignment: .bottom)
            HStack(spacing: 10) {
                Text(">_")
                    .font(.system(size: 19, weight: .bold, design: .monospaced))
                    .foregroundStyle(Theme.success)
                Text("Terminal Sessions")
                    .font(.system(size: 21, weight: .bold))
                    .foregroundStyle(Theme.textPrimary)
                Spacer()
                Button {
                    onClose()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(Theme.textSecondary)
                        .frame(width: 40, height: 40)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(Text("Close"))
            }
            .padding(.horizontal, 18)
        }
        .frame(height: 82)
    }

    private func row(_ terminal: RemoteTerminal) -> some View {
        let selected = terminal.id == selectedID
        let matchingAgent = agents.first {
            $0.device_id == device.id && $0.terminal_id == terminal.id
        }
        let presentation = terminal.resolvedPresentation(
            matchingAgent: matchingAgent,
            deviceName: device.name
        )
        return Button {
            onSelect(terminal)
        } label: {
            HStack(spacing: 14) {
                IconTile(
                    systemName: presentation.hasLiveAgent ? "sparkles" : "terminal",
                    size: 46,
                    cornerRadius: 13,
                    color: selected ? Theme.accent : (presentation.hasLiveAgent ? Theme.accentForeground : Theme.textTertiary),
                    fill: selected ? Theme.surfaceDeep : Theme.surfaceRaised
                )
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(presentation.title)
                            .font(.system(size: 16, weight: selected ? .semibold : .medium))
                            .foregroundStyle(selected ? Theme.textPrimary : Theme.textSecondary)
                            .lineLimit(1)
                        if terminal.ended {
                            Text("Ended")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(Theme.textTertiary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Theme.surfaceRaised)
                                .clipShape(Capsule())
                        }
                    }
                    Text(presentation.subtitle)
                        .font(.system(size: 12.5))
                        .foregroundStyle(Theme.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 13)
            .background(selected ? Theme.surfaceRaised : Color.clear)
        }
        .buttonStyle(.plain)
        .disabled(terminal.ended)
        .opacity(terminal.ended ? 0.45 : 1)
    }

    private var footer: some View {
        ZStack {
            Rectangle()
                .fill(Theme.border)
                .frame(height: 1)
                .frame(maxHeight: .infinity, alignment: .top)
            Button {
                onCreate()
            } label: {
                HStack(spacing: 10) {
                    if busy {
                        ProgressView()
                            .tint(Theme.textPrimary)
                    } else {
                        Image(systemName: "plus")
                            .font(.system(size: 19, weight: .semibold))
                    }
                    Text("New Connection")
                        .font(.system(size: 16, weight: .medium))
                }
                .foregroundStyle(Theme.textPrimary)
                .frame(maxWidth: .infinity)
                .frame(height: 52)
                .background(Theme.surfaceRaised)
                .clipShape(RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(busy)
            .opacity(busy ? 0.55 : 1)
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 14)
        }
        .frame(height: 80)
    }
}
