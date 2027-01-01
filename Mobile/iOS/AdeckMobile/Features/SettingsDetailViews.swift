import SwiftUI

struct TerminalSettingsView: View {
    @ObservedObject var store: MobileStore

    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                terminalPreviewCard
                displaySection
                inputLayoutSection
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 32)
        }
        .background(Theme.groupedBg.ignoresSafeArea())
        .navigationTitle("Terminal")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
    }

    // MARK: - Live Terminal Preview

    private var terminalPreviewCard: some View {
        let fontSize = max(9.5, min(20, 12.5 * store.terminalFontScale))
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Text("~/adeck")
                    .foregroundStyle(Color(hex: 0x7AE0F5))
                Text("$")
                    .foregroundStyle(Color(hex: 0x7D8590))
                Text("git status")
                    .foregroundStyle(Color(hex: 0xE6EDF3))
            }
            Text("On branch main · nothing to commit")
                .foregroundStyle(Color(hex: 0x3FB950))
        }
        .font(previewFont(size: fontSize))
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 16)
        .background(Color(hex: 0x141A21))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.75)
        )
    }

    private func previewFont(size: CGFloat) -> Font {
        switch store.terminalFontChoice {
        case .menlo:
            return .custom("Menlo", size: size)
        case .courierNew:
            return .custom("CourierNewPSMT", size: size)
        default:
            return .system(size: size, weight: .regular, design: .monospaced)
        }
    }

    // MARK: - Display

    private var displaySection: some View {
        VStack(alignment: .leading, spacing: 7) {
            SettingsSectionHeader(title: "Display")

            SettingsCard {
                VStack(spacing: 0) {
                    HStack(spacing: 12) {
                        Text("Text size")
                            .font(.system(size: 15.5))
                            .foregroundStyle(Theme.textPrimary)

                        Spacer()

                        let atMinScale = store.terminalFontScale <= (TerminalFontScale.presets.first ?? 0.5) + 0.001
                        let atMaxScale = store.terminalFontScale >= (TerminalFontScale.presets.last ?? 2.0) - 0.001

                        HStack(spacing: 8) {
                            Button {
                                stepFontScale(delta: -1)
                                MobileHaptics.selection()
                            } label: {
                                Image(systemName: "minus")
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .frame(width: 30, height: 30)
                                    .background(Theme.surfaceDeep)
                                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .disabled(atMinScale)
                            .opacity(atMinScale ? 0.35 : 1.0)

                            Text("\(Int(round(store.terminalFontScale * 100)))%")
                                .font(.system(size: 13.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(Theme.textPrimary)
                                .frame(minWidth: 46)

                            Button {
                                stepFontScale(delta: 1)
                                MobileHaptics.selection()
                            } label: {
                                Image(systemName: "plus")
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .frame(width: 30, height: 30)
                                    .background(Theme.surfaceDeep)
                                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .disabled(atMaxScale)
                            .opacity(atMaxScale ? 0.35 : 1.0)
                        }
                        .foregroundStyle(Theme.textPrimary)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 11)

                    SettingsHairline(leadingInset: 16)

                    HStack(spacing: 12) {
                        Text("Terminal font")
                            .font(.system(size: 15.5))
                            .foregroundStyle(Theme.textPrimary)
                        Spacer(minLength: 8)
                        Menu {
                            ForEach(TerminalFontChoice.allCases) { choice in
                                Button {
                                    store.terminalFontChoice = choice
                                    MobileHaptics.selection()
                                } label: {
                                    if store.terminalFontChoice == choice {
                                        Label(choice.displayName, systemImage: "checkmark")
                                    } else {
                                        Text(choice.displayName)
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Text(store.terminalFontChoice.displayName)
                                    .font(.system(size: 14.5, weight: .medium))
                                    .lineLimit(1)
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.system(size: 11, weight: .semibold))
                            }
                            .foregroundStyle(Theme.accentForeground)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 13)
                }
            }

            SettingsSectionFooter(
                text: "Pinch in the terminal to zoom (50%–200%)."
            )
        }
    }

    // MARK: - Input & Layout

    private var inputLayoutSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            SettingsSectionHeader(title: "Input & Layout")

            SettingsCard {
                VStack(alignment: .leading, spacing: 0) {
                    VStack(alignment: .leading, spacing: 9) {
                        Text("Default input mode")
                            .font(.system(size: 15.5))
                            .foregroundStyle(Theme.textPrimary)
                        SettingsSegmentedControl(
                            options: [TerminalInputMode.live, TerminalInputMode.commandBar],
                            selection: $store.terminalInputMode,
                            title: { $0 == .live ? LocalizedStringKey("Live") : LocalizedStringKey("Command Bar") }
                        )
                        Text(
                            store.terminalInputMode == .live
                                ? "Send each keystroke directly to the active terminal."
                                : "Edit commands in a bar above the keyboard before sending."
                        )
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.textTertiary)
                    }
                    .padding(16)

                    SettingsHairline(leadingInset: 16)

                    Toggle(isOn: $store.terminalCommandBarAutocorrect) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Command Bar autocorrect")
                                .font(.system(size: 15.5))
                                .foregroundStyle(Theme.textPrimary)
                            Text("Off by default so iOS does not rewrite commands, flags, or paths.")
                                .font(.system(size: 12))
                                .foregroundStyle(Theme.textTertiary)
                        }
                    }
                    .tint(Theme.accent)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 13)

                    SettingsHairline(leadingInset: 16)

                    VStack(alignment: .leading, spacing: 9) {
                        Text("Desktop terminal size")
                            .font(.system(size: 15.5))
                            .foregroundStyle(Theme.textPrimary)
                        SettingsSegmentedControl(
                            options: [TerminalResizePolicy.preserveDesktop, TerminalResizePolicy.fitMobile],
                            selection: $store.terminalResizePolicy,
                            title: {
                                $0 == .preserveDesktop
                                    ? LocalizedStringKey("Keep desktop layout")
                                    : LocalizedStringKey("Fit phone")
                            }
                        )
                        Text(
                            store.terminalResizePolicy == .preserveDesktop
                                ? "Keep your remote terminal dimensions intact without resizing host splits."
                                : "Resize the remote terminal to match your phone screen width."
                        )
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.textTertiary)
                    }
                    .padding(16)
                }
            }
        }
    }

    private func stepFontScale(delta: Int) {
        let presets = TerminalFontScale.presets
        let current = TerminalFontScale.snapped(store.terminalFontScale)
        let currentIndex = presets.firstIndex(where: { abs($0 - current) < 0.001 }) ?? 3
        let nextIndex = max(0, min(presets.count - 1, currentIndex + delta))
        store.terminalFontScale = presets[nextIndex]
    }
}

struct StorageSettingsView: View {
    @ObservedObject var store: MobileStore
    @Binding var imageCacheBytes: Int64
    @Binding var sessionCacheStats: MobileSessionCacheStats

    @State private var isClearingSessionCache = false
    @State private var sessionCacheCleared = false
    @State private var isClearingImageCache = false
    @State private var imageCacheCleared = false

    private var totalBytes: Int64 {
        imageCacheBytes + sessionCacheStats.totalBytes
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                VStack(spacing: 4) {
                    Text(ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file))
                        .font(.system(size: 32, weight: .semibold, design: .rounded).monospacedDigit())
                        .foregroundStyle(Theme.textPrimary)
                    Text("Cached on this iPhone")
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.textSecondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)

                SettingsCard {
                    VStack(spacing: 0) {
                        cacheRow(
                            icon: "bubble.left.and.text.bubble.right",
                            iconColor: Theme.accentForeground,
                            iconFill: Theme.accent.opacity(0.12),
                            title: "Session cache",
                            subtitle: "Saves past threads and Bot conversations per account for instant offline viewing.",
                            sizeText: sessionSizeLine,
                            isClearing: isClearingSessionCache,
                            cleared: sessionCacheCleared,
                            action: clearSessionCache
                        )

                        SettingsHairline(leadingInset: 56)

                        cacheRow(
                            icon: "photo.stack",
                            iconColor: Theme.textSecondary,
                            iconFill: Theme.surfaceDeep,
                            title: "Image cache",
                            subtitle: "Caches remote host and network images on disk for faster viewing.",
                            sizeText: ByteCountFormatter.string(fromByteCount: imageCacheBytes, countStyle: .file),
                            isClearing: isClearingImageCache,
                            cleared: imageCacheCleared,
                            action: clearImageCache
                        )
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 32)
        }
        .background(Theme.groupedBg.ignoresSafeArea())
        .navigationTitle("Storage & Cache")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .task {
            imageCacheBytes = await MobileImagePipeline.shared.diskCacheUsageBytes()
            sessionCacheStats = await store.sessionCacheStats()
        }
    }

    private var sessionSizeLine: String {
        let size = ByteCountFormatter.string(fromByteCount: sessionCacheStats.totalBytes, countStyle: .file)
        if sessionCacheStats.totalCachedConversationCount > 0 {
            let saved = String(
                format: String(localized: "%lld saved"),
                Int64(sessionCacheStats.totalCachedConversationCount)
            )
            return "\(size) · \(saved)"
        }
        return size
    }

    @ViewBuilder
    private func cacheRow(
        icon: String,
        iconColor: Color,
        iconFill: Color,
        title: LocalizedStringKey,
        subtitle: LocalizedStringKey,
        sizeText: String,
        isClearing: Bool,
        cleared: Bool,
        action: @escaping () -> Void
    ) -> some View {
        HStack(alignment: .top, spacing: 12) {
            SettingsIconBadge(systemName: icon, color: iconColor, fill: iconFill)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    Text(title)
                        .font(.system(size: 15.5, weight: .medium))
                        .foregroundStyle(Theme.textPrimary)
                    Spacer(minLength: 8)
                    Text(sizeText)
                        .font(.system(size: 13, weight: .medium).monospacedDigit())
                        .foregroundStyle(Theme.textSecondary)
                }

                Text(subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)

                Button(action: action) {
                    HStack(spacing: 5) {
                        if isClearing {
                            ProgressView()
                                .scaleEffect(0.75)
                        } else if cleared {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 12.5))
                                .foregroundStyle(Theme.success)
                        }
                        Text(cleared ? String(localized: "Cleared") : String(localized: "Clear"))
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(cleared ? Theme.success : Theme.accentForeground)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(cleared ? Theme.success.opacity(0.11) : Theme.accent.opacity(0.11))
                    .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isClearing)
                .padding(.top, 4)
            }
        }
        .padding(16)
    }

    private func clearSessionCache() {
        guard !isClearingSessionCache else { return }
        isClearingSessionCache = true
        Task {
            await store.clearSessionCache()
            sessionCacheStats = await store.sessionCacheStats()
            isClearingSessionCache = false
            sessionCacheCleared = true
            MobileHaptics.success()
            try? await Task.sleep(for: .seconds(1.5))
            sessionCacheCleared = false
        }
    }

    private func clearImageCache() {
        guard !isClearingImageCache else { return }
        isClearingImageCache = true
        Task {
            await MobileImagePipeline.shared.clearAllCaches()
            imageCacheBytes = await MobileImagePipeline.shared.diskCacheUsageBytes()
            isClearingImageCache = false
            imageCacheCleared = true
            MobileHaptics.success()
            try? await Task.sleep(for: .seconds(1.5))
            imageCacheCleared = false
        }
    }
}
