import SwiftUI
import AppKit
import UniformTypeIdentifiers
import AdeckCore

// MARK: - Navigation Model

enum SettingsPage: String, Identifiable, Hashable, CaseIterable {
    // Essentials (most frequently used)
    case account
    case general
    case terminalAppearance
    case adeckDaemon
    case terminalAgent
    // Terminal & Workspace
    case terminalWindowQuick
    case terminalKeybindings
    case terminalInputSafety
    case terminalFilePreview
    // Remote & Productivity
    case quickPalette
    case remoteHosts
    // System
    case performance
    case experimental

    var id: String { rawValue }

    var isTerminalConfigPage: Bool {
        switch self {
        case .terminalAppearance,
             .terminalWindowQuick,
             .terminalKeybindings,
             .terminalInputSafety,
             .terminalAgent:
            return true
        default:
            return false
        }
    }

    var icon: String {
        switch self {
        case .account: return "person.crop.circle.fill"
        case .general: return "gearshape.fill"
        case .terminalAppearance: return "paintpalette.fill"
        case .adeckDaemon: return "point.3.connected.trianglepath.dotted"
        case .terminalAgent: return "sparkles"
        case .terminalWindowQuick: return "macwindow"
        case .terminalKeybindings: return "command"
        case .terminalInputSafety: return "keyboard.badge.ellipsis"
        case .terminalFilePreview: return "doc.text.magnifyingglass"
        case .quickPalette: return "command.square.fill"
        case .remoteHosts: return "server.rack"
        case .performance: return "gauge.with.dots.needle.67percent"
        case .experimental: return "flask.fill"
        }
    }

    var color: Color {
        switch self {
        case .account: return AdeckHighlight.accent
        case .general: return .gray
        case .terminalAppearance: return .teal
        case .adeckDaemon: return .indigo
        case .terminalAgent: return .pink
        case .terminalWindowQuick: return AdeckHighlight.accent
        case .terminalKeybindings: return .indigo
        case .terminalInputSafety: return .orange
        case .terminalFilePreview: return .mint
        case .quickPalette: return .purple
        case .remoteHosts: return .cyan
        case .performance: return .green
        case .experimental: return .purple
        }
    }
}

private struct SidebarGroup: Hashable {
    let id: String
    let title: String
    let pages: [SettingsPage]
}

// MARK: - Main View

struct SettingsView: View {
    @ObservedObject private var l10n = L10n.shared
    @ObservedObject private var experimental = ExperimentalFeaturesSettings.shared
    @ObservedObject var navigation: SettingsNavigation
    @ObservedObject var terminalModel: TerminalSettingsViewModel
    @ObservedObject var remoteAccess: RemoteAccessIntegration
    let adeckDaemonSettingsViewProvider: (() -> AnyView)?
    @State private var searchFocusTrigger = 0
    @FocusState private var isSearchFieldFocused: Bool

    init(
        navigation: SettingsNavigation,
        terminalModel: TerminalSettingsViewModel,
        remoteAccess: RemoteAccessIntegration,
        adeckDaemonSettingsViewProvider: (() -> AnyView)? = nil
    ) {
        self.navigation = navigation
        self.terminalModel = terminalModel
        self.remoteAccess = remoteAccess
        self.adeckDaemonSettingsViewProvider = adeckDaemonSettingsViewProvider
    }

    private var sidebarGroups: [SidebarGroup] {
        var essentialPages: [SettingsPage] = [.account, .general, .terminalAppearance]
        if experimental.adeckDaemonEnabled {
            essentialPages.append(.adeckDaemon)
        }
        essentialPages.append(.terminalAgent)

        return [
            SidebarGroup(
                id: "essentials",
                title: l10n["sidebar_essentials"],
                pages: essentialPages
            ),
            SidebarGroup(
                id: "terminal",
                title: l10n["sidebar_terminal"],
                pages: [.terminalWindowQuick, .terminalKeybindings, .terminalInputSafety, .terminalFilePreview]
            ),
            SidebarGroup(
                id: "remote_tools",
                title: l10n["sidebar_remote_tools"],
                pages: [.quickPalette, .remoteHosts]
            ),
            SidebarGroup(
                id: "system",
                title: l10n["sidebar_system"],
                pages: [.performance, .experimental]
            ),
        ]
    }

    private var searchResults: [SettingsSearchEntry] {
        SettingsSearchCatalog.search(navigation.searchQuery, l10n: l10n)
    }

    private var isSearching: Bool {
        !navigation.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                sidebarSearchField
                    .padding(.horizontal, 10)
                    .padding(.top, 8)
                    .padding(.bottom, 6)

                if isSearching {
                    searchResultsList
                } else {
                    List(selection: $navigation.page) {
                        ForEach(sidebarGroups, id: \.id) { group in
                            Section {
                                ForEach(group.pages) { page in
                                    SidebarRow(page: page)
                                        .tag(page)
                                }
                            } header: {
                                Text(group.title)
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .listStyle(.sidebar)
                }
            }
            .navigationSplitViewColumnWidth(min: 205, ideal: 220, max: 250)
        } detail: {
            Group {
                switch navigation.page {
                case .account:
                    AccountPage(remoteAccess: remoteAccess)
                case .general:
                    GeneralPage(terminalModel: terminalModel)
                case .terminalAppearance:
                    TerminalAppearancePage(model: terminalModel)
                case .adeckDaemon:
                    if !experimental.adeckDaemonEnabled {
                        ExperimentalFeaturesPage(navigation: navigation)
                    } else if let provider = adeckDaemonSettingsViewProvider {
                        provider()
                    } else {
                        AdeckDaemonFallbackPage(remoteAccess: remoteAccess)
                    }
                case .terminalAgent:
                    TerminalAgentPage(model: terminalModel)
                case .terminalWindowQuick:
                    TerminalWindowLayoutPage(model: terminalModel)
                case .terminalKeybindings:
                    TerminalKeybindingsPage(model: terminalModel)
                case .terminalInputSafety:
                    TerminalInputSafetyPage(model: terminalModel)
                case .terminalFilePreview:
                    FilePreviewSettingsPage(navigation: navigation)
                case .quickPalette:
                    QuickPaletteUnifiedPage(navigation: navigation)
                case .remoteHosts:
                    RemoteHostsPage()
                case .performance:
                    PerformancePage()
                case .experimental:
                    ExperimentalFeaturesPage(navigation: navigation)
                }
            }
        }
        .onChange(of: experimental.adeckDaemonEnabled) { _, enabled in
            if !enabled && navigation.page == .adeckDaemon {
                navigation.page = .experimental
            }
        }
        .toolbar(removing: .sidebarToggle)
        .toolbar {
            if navigation.page.isTerminalConfigPage {
                ToolbarItemGroup(placement: .primaryAction) {
                    if terminalModel.isSaving {
                        HStack(spacing: 5) {
                            ProgressView()
                                .controlSize(.small)
                            Text(l10n["settings_saving"])
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else if let status = terminalModel.statusMessage, !status.isEmpty {
                        HStack(spacing: 4) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(.green)
                            Text(status)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if !terminalModel.configPath.isEmpty {
                        Menu {
                            Button {
                                terminalModel.openConfigInDefaultApp()
                            } label: {
                                Label(l10n["settings_config_open"], systemImage: "doc.text")
                            }
                            Button {
                                terminalModel.revealConfigInFinder()
                            } label: {
                                Label(l10n["settings_config_reveal"], systemImage: "folder")
                            }
                            Button {
                                terminalModel.copyConfigPath()
                            } label: {
                                Label(l10n["settings_config_copy_path"], systemImage: "doc.on.doc")
                            }
                            Divider()
                            Button {
                                terminalModel.reload()
                            } label: {
                                Label(l10n["settings_config_reload"], systemImage: "arrow.clockwise")
                            }
                        } label: {
                            Label(l10n["terminal_config_path"], systemImage: "doc.text")
                        }
                        .help(terminalModel.configPath)
                    }
                }
            }
        }
    }

    private var sidebarSearchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
            TextField(l10n["settings_search_placeholder"], text: $navigation.searchQuery)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .focused($isSearchFieldFocused)
                .adeckHUDAutoFocusOnAppear($isSearchFieldFocused, trigger: searchFocusTrigger)
            if !navigation.searchQuery.isEmpty {
                Button {
                    navigation.searchQuery = ""
                    searchFocusTrigger &+= 1
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(l10n["settings_search_clear"])
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.secondary.opacity(0.11))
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
    }

    private var searchResultsList: some View {
        ScrollView {
            if searchResults.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 20))
                        .foregroundStyle(.tertiary)
                    Text(l10n["settings_search_empty"])
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 36)
            } else {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(searchResults) { entry in
                        Button {
                            if entry.id == "adeckDaemon.schedules",
                               let open = SettingsWindowController.shared.openScheduledTasksInSettings {
                                open()
                            } else {
                                navigation.page = entry.page
                                if let tab = entry.qpTab {
                                    navigation.quickPaletteTab = tab
                                }
                            }
                            navigation.searchQuery = ""
                        } label: {
                            HStack(alignment: .top, spacing: 8) {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                                        .fill(entry.page.color.gradient)
                                        .frame(width: 20, height: 20)
                                    Image(systemName: entry.page.icon)
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(.white)
                                }
                                .padding(.top, 1)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(l10n[entry.titleKey])
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text(l10n[entry.page.rawValue])
                                        .font(.system(size: 10))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                            .background(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .fill(Color.secondary.opacity(0.06))
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
            }
        }
    }
}

private struct SidebarRow: View {
    @ObservedObject private var l10n = L10n.shared
    let page: SettingsPage

    var body: some View {
        Label {
            Text(l10n[page.rawValue])
                .font(.system(size: 13))
                .padding(.leading, 2)
        } icon: {
            ZStack {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(page.color.gradient)
                    .frame(width: 22, height: 22)
                if page == .adeckDaemon {
                    AdeckDaemonIcon(size: 13, style: .monochrome)
                        .foregroundStyle(.white)
                } else {
                    Image(systemName: page.icon)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }
        }
    }
}

// MARK: - Terminal Config ViewModel & Status Banner

@MainActor
final class TerminalSettingsViewModel: ObservableObject {
    @Published var values = TerminalSettingsValues() {
        didSet {
            guard !suppressAutoSave, values != savedValues else { return }
            scheduleAutoSave()
        }
    }
    @Published private(set) var savedValues = TerminalSettingsValues()
    @Published private(set) var isSaving = false
    @Published var configPath = ""
    @Published var errorMessage: String?
    @Published var statusMessage: String?
    @Published var hasConflict = false

    private let integration: TerminalSettingsIntegration
    private var store: TerminalConfigStore?
    private var loadedContent = ""
    private var conflictContent = ""
    private var hasLegacyWindowThemeOverride = false
    private var suppressAutoSave = false
    private var autoSaveTask: Task<Void, Never>?
    private var clearStatusTask: Task<Void, Never>?

    var hasUnsavedChanges: Bool {
        values != savedValues
    }

    init(integration: TerminalSettingsIntegration) {
        self.integration = integration
        reload()
    }

    func reloadIfClean() {
        guard !hasUnsavedChanges else { return }
        reload()
    }

    func reload() {
        autoSaveTask?.cancel()
        autoSaveTask = nil
        guard let store = integration.configuredStore() else {
            self.store = nil
            self.configPath = ""
            self.errorMessage = L10n.shared["terminal_config_unavailable"]
            return
        }
        do {
            let loaded = try store.load()
            self.store = store
            self.configPath = store.path
            self.loadedContent = loaded.content
            self.hasLegacyWindowThemeOverride = TerminalConfigStore.hasWindowThemeOverride(loaded.content)
            suppressAutoSave = true
            self.values = loaded.values
            self.savedValues = loaded.values
            suppressAutoSave = false
            self.conflictContent = ""
            self.hasConflict = false
            self.errorMessage = nil
            self.statusMessage = nil
            self.isSaving = false
        } catch {
            self.errorMessage = error.localizedDescription
        }
    }

    func discardChanges() {
        autoSaveTask?.cancel()
        autoSaveTask = nil
        suppressAutoSave = true
        values = savedValues
        suppressAutoSave = false
        isSaving = false
        errorMessage = nil
        statusMessage = nil
    }

    func selectTheme(_ newTheme: String) {
        let trimmed = newTheme.trimmingCharacters(in: .whitespacesAndNewlines)
        if values.theme != trimmed {
            values.theme = trimmed
        } else if hasLegacyWindowThemeOverride {
            save()
        }
    }

    func flushPendingAutoSave() {
        guard autoSaveTask != nil || hasUnsavedChanges else { return }
        autoSaveTask?.cancel()
        autoSaveTask = nil
        save()
    }

    private func scheduleAutoSave() {
        autoSaveTask?.cancel()
        isSaving = true
        autoSaveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 150_000_000)
            guard !Task.isCancelled else { return }
            self?.save()
        }
    }

    func save(overwrite: Bool = false) {
        autoSaveTask?.cancel()
        autoSaveTask = nil
        isSaving = false
        guard let store else {
            errorMessage = L10n.shared["terminal_config_unavailable"]
            return
        }
        do {
            let result = try store.save(
                values: values,
                loadedContent: overwrite ? conflictContent : loadedContent,
                allowOverwrite: overwrite
            )
            switch result {
            case .saved:
                loadedContent = try String(contentsOf: URL(fileURLWithPath: store.path), encoding: .utf8)
                hasLegacyWindowThemeOverride = false
                savedValues = values
                conflictContent = ""
                hasConflict = false
                errorMessage = nil
                showTransientStatus(L10n.shared["terminal_config_saved"])
                integration.reloadConfig?()
            case .conflict(let latestContent):
                conflictContent = latestContent
                hasConflict = true
                statusMessage = nil
                errorMessage = L10n.shared["terminal_config_changed"]
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func loadLatestAfterConflict() {
        guard let store else { return }
        loadedContent = conflictContent
        suppressAutoSave = true
        values = store.values(from: conflictContent)
        savedValues = values
        suppressAutoSave = false
        conflictContent = ""
        hasConflict = false
        errorMessage = nil
        showTransientStatus(L10n.shared["terminal_config_loaded"])
    }

    func openConfigInDefaultApp() {
        guard !configPath.isEmpty else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: configPath))
    }

    func revealConfigInFinder() {
        guard !configPath.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: configPath)])
    }

    func copyConfigPath() {
        guard !configPath.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(configPath, forType: .string)
        showTransientStatus(L10n.shared["settings_copied"])
    }

    private func showTransientStatus(_ message: String) {
        statusMessage = message
        clearStatusTask?.cancel()
        clearStatusTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            guard !Task.isCancelled else { return }
            if self?.statusMessage == message {
                self?.statusMessage = nil
            }
        }
    }
}

private struct TerminalConfigBannerSection: View {
    @ObservedObject private var l10n = L10n.shared
    @ObservedObject var model: TerminalSettingsViewModel

    var body: some View {
        if let error = model.errorMessage {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: model.hasConflict ? "exclamationmark.triangle.fill" : "xmark.circle.fill")
                            .foregroundStyle(model.hasConflict ? .orange : .red)
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(model.hasConflict ? .orange : .red)
                    }
                    if model.hasConflict {
                        HStack {
                            Button(l10n["terminal_load_latest"]) {
                                model.loadLatestAfterConflict()
                            }
                            Button(l10n["terminal_overwrite"]) {
                                model.save(overwrite: true)
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                }
            }
        }
    }
}

// MARK: - 1. General Page

private struct GeneralPage: View {
    @ObservedObject private var l10n = L10n.shared
    @ObservedObject var terminalModel: TerminalSettingsViewModel
    @State private var appLanguage: String
    @State private var showLanguageRestartAlert = false
    @State private var launchAtLogin: Bool
    @State private var launchAtLoginStatus: LaunchAtLoginStatus
    @State private var launchAtLoginError: String?
    @State private var keepAwakeEnabled: Bool
    @State private var keepAwakePreventDisplaySleep: Bool
    @State private var keepAwakeNeverSleep: Bool = false
    @State private var isUpdatingKeepAwakeNeverSleep: Bool = false
    @State private var keepAwakeNeverSleepError: String?
    @State private var onboardingBubblesEnabled: Bool = FloatingBubbleSettings.isEnabled()
    @State private var didResetOnboardingBubbles: Bool = false

    private static let checkForUpdatesNotification =
        Notification.Name("dev.adeck.mac.checkForUpdates")
    private static let upgradeToOfficialEditionNotification =
        Notification.Name("dev.adeck.mac.upgradeToOfficialEdition")

    init(terminalModel: TerminalSettingsViewModel) {
        self.terminalModel = terminalModel
        _appLanguage = State(initialValue: AdeckAppLanguage.loadAndMigrate().rawValue)
        let status = SettingsManager.shared.launchAtLoginStatus
        _launchAtLogin = State(initialValue: status.isOn)
        _launchAtLoginStatus = State(initialValue: status)
        _keepAwakeEnabled = State(initialValue: KeepAwakeSettings.isEnabled())
        _keepAwakePreventDisplaySleep = State(initialValue: KeepAwakeSettings.isPreventDisplaySleepEnabled())
    }

    private var needsRestartForLanguageChange: Bool {
        AdeckAppLanguage.normalize(appLanguage).rawValue != l10n.language
    }

    var body: some View {
        Form {
            Section {
                SettingsPageHeaderBanner(
                    title: l10n["general"],
                    subtitle: l10n["settings_general_subtitle"],
                    icon: "gearshape.fill",
                    color: .gray
                )
            }

            Section(l10n["settings_general_app_group"]) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Picker(selection: $appLanguage) {
                            Text(l10n["language_english"])
                                .tag(AdeckAppLanguage.english.rawValue)
                            Text(l10n["language_simplified_chinese"])
                                .tag(AdeckAppLanguage.simplifiedChinese.rawValue)
                        } label: {
                            HStack(spacing: 6) {
                                Text(l10n["language"])
                                SettingsEffectBadge(timing: .restart)
                            }
                        }
                    }
                    .onChange(of: appLanguage) { oldValue, newValue in
                        let previous = AdeckAppLanguage.normalize(oldValue)
                        let language = AdeckAppLanguage.normalize(newValue)
                        UserDefaults.standard.set(
                            language.rawValue,
                            forKey: AdeckAppLanguage.defaultsKey
                        )
                        if language != previous, language.rawValue != l10n.language {
                            showLanguageRestartAlert = true
                        }
                    }
                    .alert(
                        l10n["language_restart_alert_title"],
                        isPresented: $showLanguageRestartAlert
                    ) {
                        Button(l10n["language_restart_now"]) {
                            requestLanguageChangeRelaunch()
                        }
                        Button(l10n["language_restart_later"], role: .cancel) {}
                    } message: {
                        Text(l10n["language_restart_alert_message"])
                    }

                    if needsRestartForLanguageChange {
                        HStack(spacing: 8) {
                            Image(systemName: "arrow.clockwise.circle.fill")
                                .foregroundStyle(.orange)
                            Text(l10n["language_restart_pending"])
                                .font(.caption)
                                .foregroundStyle(.primary)
                            Spacer()
                            Button(l10n["language_restart_now"]) {
                                requestLanguageChangeRelaunch()
                            }
                            .controlSize(.small)
                        }
                    } else {
                        Text(l10n["language_restart_hint"])
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    Toggle(l10n["launch_at_login"], isOn: $launchAtLogin)
                        .onChange(of: launchAtLogin) { _, enabled in
                            updateLaunchAtLogin(enabled)
                        }
                    HStack(spacing: 6) {
                        Image(systemName: launchAtLoginStatusIcon)
                            .foregroundStyle(launchAtLoginStatusColor)
                        Text(launchAtLoginStatusText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if launchAtLoginStatus == .requiresApproval {
                            Spacer()
                            Button(l10n["launch_at_login_open_settings"]) {
                                SettingsManager.shared.openLoginItemSettings()
                            }
                            .controlSize(.small)
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .center, spacing: 8) {
                        Toggle(isOn: $onboardingBubblesEnabled) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(l10n["onboarding_bubbles_enabled"])
                                Text(l10n["onboarding_bubbles_enabled_desc"])
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .onChange(of: onboardingBubblesEnabled) { _, enabled in
                            if FloatingBubbleSettings.shared.isEnabled != enabled {
                                FloatingBubbleSettings.shared.isEnabled = enabled
                            }
                        }

                        Button {
                            FloatingBubbleSettings.shared.requestReset(replayImmediately: false)
                            onboardingBubblesEnabled = FloatingBubbleSettings.shared.isEnabled
                            didResetOnboardingBubbles = true
                            Task { @MainActor in
                                try? await Task.sleep(for: .seconds(2))
                                didResetOnboardingBubbles = false
                            }
                        } label: {
                            Text(didResetOnboardingBubbles ? l10n["onboarding_bubbles_reset_done"] : l10n["onboarding_bubbles_reset"])
                                .frame(minWidth: 72)
                        }
                        .controlSize(.small)
                    }
                }
            }

            Section(l10n["keep_awake_section"]) {
                KeepAwakeStatusCard(
                    systemAwake: keepAwakeEnabled || keepAwakeNeverSleep,
                    displayAwake: keepAwakePreventDisplaySleep,
                    neverSleep: keepAwakeNeverSleep
                )

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        Picker(
                            l10n["keep_awake_mode_label"],
                            selection: Binding(
                                get: { currentKeepAwakeOption },
                                set: { applyKeepAwakeOption($0) }
                            )
                        ) {
                            Text(l10n["keep_awake_mode_off"]).tag(KeepAwakeSettingsOption.off)
                            Text(l10n["keep_awake_mode_lid_open"]).tag(KeepAwakeSettingsOption.lidOpen)
                            Text(l10n["keep_awake_mode_lid_closed"]).tag(KeepAwakeSettingsOption.lidClosed)
                        }
                        .pickerStyle(.segmented)
                        .disabled(isUpdatingKeepAwakeNeverSleep)

                        if isUpdatingKeepAwakeNeverSleep {
                            ProgressView()
                                .controlSize(.small)
                        }
                    }

                    Text(keepAwakeOptionDescription)
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if keepAwakeNeverSleep {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(.orange)
                            Text(l10n["keep_awake_never_sleep_active_warning"])
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.top, 2)
                    }

                    if let error = keepAwakeNeverSleepError, !error.isEmpty {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }

                if keepAwakeEnabled || keepAwakeNeverSleep {
                    Toggle(isOn: $keepAwakePreventDisplaySleep) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(l10n["keep_awake_prevent_display_sleep"])
                            Text(l10n["keep_awake_prevent_display_sleep_desc"])
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .onChange(of: keepAwakePreventDisplaySleep) { _, newValue in
                        if KeepAwakeSettings.isPreventDisplaySleepEnabled() != newValue {
                            KeepAwakeSettings.setPreventDisplaySleep(newValue)
                        }
                    }
                }
            }

            Section(l10n["settings_general_maintenance"]) {
                if !terminalModel.configPath.isEmpty {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(l10n["terminal_config_path"])
                            Text(terminalModel.configPath)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                        }
                        Spacer()
                        Button(l10n["settings_config_reveal"]) {
                            terminalModel.revealConfigInFinder()
                        }
                        .controlSize(.small)
                        Button(l10n["settings_config_open"]) {
                            terminalModel.openConfigInDefaultApp()
                        }
                        .controlSize(.small)
                    }
                    .contextMenu {
                        Button(l10n["settings_config_open"]) { terminalModel.openConfigInDefaultApp() }
                        Button(l10n["settings_config_reveal"]) { terminalModel.revealConfigInFinder() }
                        Button(l10n["settings_config_copy_path"]) { terminalModel.copyConfigPath() }
                    }
                }

                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(l10n["settings_updates_and_diag"])
                        Text(l10n["version_format"].replacingOccurrences(of: "%@", with: AppVersion.displayWithMetadata))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .help(AppVersion.commit ?? "")
                    }
                    .contextMenu {
                        Button(l10n["copy_version_info"]) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(AppVersion.diagnosticSummary, forType: .string)
                        }
                        if let commit = AppVersion.commit {
                            Button(l10n["copy_commit"]) {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(commit, forType: .string)
                            }
                        }
                    }
                    Spacer()
                    if AppVersion.edition == .standalone {
                        Button(l10n["upgrade_to_official_edition"]) {
                            NotificationCenter.default.post(
                                name: Self.upgradeToOfficialEditionNotification,
                                object: nil
                            )
                        }
                        .controlSize(.small)
                    }
                    Button(l10n["check_for_updates"]) {
                        NotificationCenter.default.post(name: Self.checkForUpdatesNotification, object: nil)
                    }
                    .controlSize(.small)
                    Button(l10n["export_diagnostics"]) {
                        DiagnosticsExporter.export()
                    }
                    .controlSize(.small)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            refreshLaunchAtLoginStatus()
            refreshKeepAwakeSettings()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshLaunchAtLoginStatus()
            refreshKeepAwakeSettings()
        }
        .onReceive(NotificationCenter.default.publisher(for: KeepAwakeSettings.didChangeNotification)) { _ in
            refreshKeepAwakeSettings()
        }
        .onReceive(NotificationCenter.default.publisher(for: FloatingBubbleSettings.didChangeNotification)) { _ in
            let latest = FloatingBubbleSettings.isEnabled()
            if onboardingBubblesEnabled != latest {
                onboardingBubblesEnabled = latest
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: AdeckSettingsRegistry.didChangeNotification)) { _ in
            let latestLanguage = AdeckAppLanguage.loadAndMigrate().rawValue
            if appLanguage != latestLanguage {
                appLanguage = latestLanguage
            }
            let latestBubbles = FloatingBubbleSettings.isEnabled()
            if onboardingBubblesEnabled != latestBubbles {
                onboardingBubblesEnabled = latestBubbles
            }
            refreshLaunchAtLoginStatus()
            refreshKeepAwakeSettings()
        }
        .alert(l10n["launch_at_login_error_title"], isPresented: Binding(
            get: { launchAtLoginError != nil },
            set: { if !$0 { launchAtLoginError = nil } }
        )) {
            Button(l10n["ok"], role: .cancel) { launchAtLoginError = nil }
        } message: {
            Text(launchAtLoginError ?? l10n["launch_at_login_error_message"])
        }
    }

    private var launchAtLoginStatusText: String {
        switch launchAtLoginStatus {
        case .disabled: l10n["launch_at_login_disabled"]
        case .enabled: l10n["launch_at_login_enabled"]
        case .requiresApproval: l10n["launch_at_login_requires_approval"]
        case .unavailable: l10n["launch_at_login_unavailable"]
        }
    }

    private var launchAtLoginStatusIcon: String {
        switch launchAtLoginStatus {
        case .disabled: "circle"
        case .enabled: "checkmark.circle.fill"
        case .requiresApproval, .unavailable: "exclamationmark.circle.fill"
        }
    }

    private var launchAtLoginStatusColor: Color {
        switch launchAtLoginStatus {
        case .disabled: .secondary
        case .enabled: .green
        case .requiresApproval, .unavailable: .orange
        }
    }

    private func updateLaunchAtLogin(_ enabled: Bool) {
        switch SettingsManager.shared.setLaunchAtLogin(enabled) {
        case .updated(let status):
            launchAtLoginStatus = status
            launchAtLogin = status.isOn
        case .requiresApproval:
            launchAtLoginStatus = .requiresApproval
            launchAtLogin = true
        case .failed:
            refreshLaunchAtLoginStatus()
            launchAtLoginError = l10n["launch_at_login_error_message"]
        }
    }

    private func refreshLaunchAtLoginStatus() {
        let status = SettingsManager.shared.launchAtLoginStatus
        launchAtLoginStatus = status
        launchAtLogin = status.isOn
    }

    private func refreshKeepAwakeSettings() {
        let enabled = KeepAwakeSettings.isEnabled()
        if keepAwakeEnabled != enabled {
            keepAwakeEnabled = enabled
        }
        let preventDisplay = KeepAwakeSettings.isPreventDisplaySleepEnabled()
        if keepAwakePreventDisplaySleep != preventDisplay {
            keepAwakePreventDisplaySleep = preventDisplay
        }
        guard !isUpdatingKeepAwakeNeverSleep else { return }
        Task {
            let actual = await Task.detached(priority: .utility) {
                KeepAwakeSettings.readSystemNeverSleepEnabled()
            }.value
            await MainActor.run {
                if !isUpdatingKeepAwakeNeverSleep && keepAwakeNeverSleep != actual {
                    keepAwakeNeverSleep = actual
                }
            }
        }
    }

    private enum KeepAwakeSettingsOption: String, Hashable {
        case off
        case lidOpen
        case lidClosed
    }

    private var currentKeepAwakeOption: KeepAwakeSettingsOption {
        if keepAwakeNeverSleep {
            return .lidClosed
        }
        return keepAwakeEnabled ? .lidOpen : .off
    }

    private var keepAwakeOptionDescription: String {
        switch currentKeepAwakeOption {
        case .off:
            return l10n["keep_awake_mode_off_desc"]
        case .lidOpen:
            return l10n["keep_awake_mode_lid_open_desc"]
        case .lidClosed:
            return l10n["keep_awake_mode_lid_closed_desc"]
        }
    }

    private func applyKeepAwakeOption(_ target: KeepAwakeSettingsOption) {
        guard !isUpdatingKeepAwakeNeverSleep else { return }
        guard target != currentKeepAwakeOption else { return }

        switch target {
        case .off:
            if keepAwakeNeverSleep {
                applyKeepAwakeNeverSleep(false, enabledOnSuccess: false)
            } else {
                keepAwakeEnabled = false
                KeepAwakeSettings.setEnabled(false)
            }
        case .lidOpen:
            if keepAwakeNeverSleep {
                applyKeepAwakeNeverSleep(false, enabledOnSuccess: true)
            } else {
                keepAwakeEnabled = true
                KeepAwakeSettings.setEnabled(true)
            }
        case .lidClosed:
            applyKeepAwakeNeverSleep(true, enabledOnSuccess: true)
        }
    }

    private func applyKeepAwakeNeverSleep(_ enabled: Bool, enabledOnSuccess: Bool) {
        guard !isUpdatingKeepAwakeNeverSleep else { return }
        if enabled {
            guard KeepAwakeSettings.confirmEnableNeverSleep() else { return }
        }
        isUpdatingKeepAwakeNeverSleep = true
        keepAwakeNeverSleepError = nil
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                KeepAwakeSettings.setSystemNeverSleepEnabled(enabled)
            }.value
            await MainActor.run {
                isUpdatingKeepAwakeNeverSleep = false
                switch result {
                case .succeeded(let actual):
                    keepAwakeNeverSleep = actual
                    keepAwakeNeverSleepError = nil
                    if keepAwakeEnabled != enabledOnSuccess {
                        keepAwakeEnabled = enabledOnSuccess
                        KeepAwakeSettings.setEnabled(enabledOnSuccess)
                    }
                case .cancelled:
                    keepAwakeNeverSleepError = nil
                    refreshKeepAwakeSettings()
                case .failed(let message):
                    keepAwakeNeverSleepError = message
                    refreshKeepAwakeSettings()
                }
            }
        }
    }

    private func requestLanguageChangeRelaunch() {
        NotificationCenter.default.post(
            name: AdeckAppLanguage.relaunchRequestedNotification,
            object: nil
        )
    }
}

// MARK: - 2. Appearance Page

private struct TerminalAppearancePage: View {
    @ObservedObject private var l10n = L10n.shared
    @ObservedObject var model: TerminalSettingsViewModel
    @State private var showAdvancedColor = false

    var body: some View {
        Form {
            TerminalConfigBannerSection(model: model)

            Section {
                TerminalAppearanceHeroPreview(
                    values: model.values,
                    configPath: model.configPath
                )
            } header: {
                Text(l10n["settings_live_preview"])
            }

            Section(l10n["terminal_colors_background"]) {
                TerminalThemeGalleryPicker(
                    selection: model.values.theme,
                    configPath: model.configPath
                ) { theme in
                    model.selectTheme(theme)
                }

                SettingsNumericSliderRow(
                    title: l10n["terminal_background_opacity"],
                    subtitle: l10n["settings_opacity_desc"],
                    rawValue: $model.values.backgroundOpacity,
                    defaultValue: 1.0,
                    range: 0.3...1.0,
                    step: 0.05,
                    formatValue: { "\(Int(($0 * 100).rounded()))%" },
                    serializeValue: { String(format: "%.2f", $0) },
                    timingBadge: .restart
                )

                BackgroundBlurCardPicker(selection: $model.values.backgroundBlur)

                DisclosureGroup(l10n["settings_more_color_options"], isExpanded: $showAdvancedColor) {
                    TerminalBoolToggleRow(
                        title: l10n["terminal_background_opacity_cells"],
                        subtitle: l10n["settings_opacity_cells_desc"],
                        rawValue: $model.values.backgroundOpacityCells,
                        defaultValue: false
                    )

                    SettingsNumericSliderRow(
                        title: l10n["terminal_minimum_contrast"],
                        subtitle: l10n["settings_min_contrast_desc"],
                        rawValue: $model.values.minimumContrast,
                        defaultValue: 1.0,
                        range: 1.0...21.0,
                        step: 0.5,
                        formatValue: { String(format: "%.1f", $0) },
                        serializeValue: { String(format: "%.1f", $0) }
                    )

                    Picker(l10n["terminal_window_colorspace"], selection: Binding(
                        get: { model.values.windowColorSpace.isEmpty ? "srgb" : model.values.windowColorSpace },
                        set: { model.values.windowColorSpace = ($0 == "srgb") ? "" : $0 }
                    )) {
                        Text(l10n["terminal_colorspace_srgb"]).tag("srgb")
                        Text(l10n["terminal_colorspace_p3"]).tag("display-p3")
                    }
                    .pickerStyle(.segmented)
                }
            }

            Section(l10n["terminal_fonts"]) {
                TerminalFontFamilyPicker(l10n["terminal_font_family"], selection: $model.values.fontFamily)
                Text(l10n["terminal_font_family_desc"])
                    .font(.caption)
                    .foregroundStyle(.secondary)

                SettingsNumericSliderRow(
                    title: l10n["terminal_font_size"],
                    subtitle: nil,
                    rawValue: $model.values.fontSize,
                    defaultValue: 13.0,
                    range: 9.0...28.0,
                    step: 1.0,
                    formatValue: { "\(Int($0.rounded())) pt" },
                    serializeValue: { "\(Int($0.rounded()))" }
                )

                TerminalBoolToggleRow(
                    title: l10n["terminal_font_thicken"],
                    subtitle: l10n["settings_font_thicken_desc"],
                    rawValue: $model.values.fontThicken,
                    defaultValue: false
                )

                if model.values.fontThicken == "true" {
                    SettingsNumericSliderRow(
                        title: l10n["terminal_font_thicken_strength"],
                        subtitle: nil,
                        rawValue: $model.values.fontThickenStrength,
                        defaultValue: 255.0,
                        range: 0.0...255.0,
                        step: 5.0,
                        formatValue: { "\(Int($0.rounded()))" },
                        serializeValue: { "\(Int($0.rounded()))" }
                    )
                }
            }

            Section(l10n["terminal_cursor_splits"]) {
                CursorStyleCardPicker(selection: $model.values.cursorStyle)

                Picker(l10n["terminal_cursor_blink"], selection: $model.values.cursorStyleBlink) {
                    Text(l10n["terminal_automatic"]).tag("")
                    Text(l10n["terminal_on"]).tag("true")
                    Text(l10n["terminal_off"]).tag("false")
                }
                .pickerStyle(.segmented)

                SettingsNumericSliderRow(
                    title: l10n["terminal_unfocused_split_opacity"],
                    subtitle: l10n["settings_unfocused_split_desc"],
                    rawValue: $model.values.unfocusedSplitOpacity,
                    defaultValue: 0.7,
                    range: 0.25...1.0,
                    step: 0.05,
                    formatValue: { "\(Int(($0 * 100).rounded()))%" },
                    serializeValue: { String(format: "%.2f", $0) }
                )
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - 3. Agents & Automation Page

private struct TerminalAgentPage: View {
    @ObservedObject private var l10n = L10n.shared
    @ObservedObject var model: TerminalSettingsViewModel
    @ObservedObject private var hooksSettings = AgentHooksSettings.shared
    @ObservedObject private var experimental = ExperimentalFeaturesSettings.shared
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(AgentHistorySettings.filterEmptySessionsKey)
    private var filterEmptySessions = AgentHistorySettings.filterEmptySessionsDefault
    @AppStorage(VisualAgentSettings.streamingOutputEnabledKey)
    private var visualAgentStreamingOutputEnabled = VisualAgentSettings.streamingOutputEnabledDefault
    @AppStorage(SettingsKey.handleApprovalsInAgentStatus)
    private var handleApprovalsInAgentStatus = SettingsDefaults.handleApprovalsInAgentStatus
    @AppStorage(SettingsKey.autoExpandOnCompletion)
    private var autoExpandOnCompletion = SettingsDefaults.autoExpandOnCompletion
    @AppStorage(SettingsKey.statusBarShowTerminal)
    private var statusBarShowTerminal = SettingsDefaults.statusBarShowTerminal
    @AppStorage(SettingsKey.statusBarShowBot)
    private var statusBarShowBot = SettingsDefaults.statusBarShowBot
    @AppStorage(SettingsKey.statusBarNotifyTerminal)
    private var statusBarNotifyTerminal = SettingsDefaults.statusBarNotifyTerminal
    @AppStorage(SettingsKey.statusBarNotifyBot)
    private var statusBarNotifyBot = SettingsDefaults.statusBarNotifyBot
    @AppStorage(SettingsKey.smartSuppress)
    private var smartSuppress = SettingsDefaults.smartSuppress
    @AppStorage(SettingsKey.pluginSessionMode)
    private var pluginSessionMode = SettingsDefaults.pluginSessionMode
    @AppStorage(SettingsKey.sessionTimeout)
    private var sessionTimeout = SettingsDefaults.sessionTimeout
    @AppStorage(SettingsKey.rotationInterval)
    private var rotationInterval = SettingsDefaults.rotationInterval
    @AppStorage(SettingsKey.maxToolHistory)
    private var maxToolHistory = SettingsDefaults.maxToolHistory
    @AppStorage(SettingsKey.autoApproveTools)
    private var autoApproveRaw = SettingsDefaults.autoApproveTools
    @AppStorage(SettingsKey.excludedHookCwdSubstrings)
    private var excludedHookCwdSubstrings = SettingsDefaults.excludedHookCwdSubstrings
    @AppStorage(SettingsKey.webhookEnabled)
    private var webhookEnabled = SettingsDefaults.webhookEnabled
    @AppStorage(SettingsKey.webhookURL)
    private var webhookURL = SettingsDefaults.webhookURL
    @AppStorage(SettingsKey.webhookEventFilter)
    private var webhookEventFilter = SettingsDefaults.webhookEventFilter
    @State private var showAdvancedHooks = false

    private var pluginSessionModeBinding: Binding<String> {
        Binding(
            get: { pluginSessionMode },
            set: { newMode in
                guard pluginSessionMode != newMode else { return }
                pluginSessionMode = newMode
                AdeckHUDManager.shared.appState.applyCurrentPluginSessionMode()
            }
        )
    }

    private func autoApproveBinding(for name: String) -> Binding<Bool> {
        Binding(
            get: { autoApproveRaw.split(separator: ",").contains(Substring(name)) },
            set: { isOn in
                var tools = Set(autoApproveRaw.split(separator: ",").map(String.init))
                if isOn {
                    tools.insert(name)
                } else {
                    tools.remove(name)
                }
                autoApproveRaw = tools.sorted().joined(separator: ",")
            }
        )
    }

    private var enabledAutoApproveCount: Int {
        autoApproveRaw.split(separator: ",").filter { !$0.isEmpty }.count
    }

    private var agentHooksToggleBinding: Binding<Bool> {
        Binding(
            get: { hooksSettings.isEnabled },
            set: { enabled in
                if enabled {
                    AdeckHUDManager.shared.enableAgentHooksInBackground(markOnboardingCompleted: true)
                } else {
                    AdeckHUDManager.shared.disableAgentHooksInBackground()
                }
            }
        )
    }

    var body: some View {
        Form {
            TerminalConfigBannerSection(model: model)

            Section {
                SettingsPageHeaderBanner(
                    title: l10n["terminalAgent"],
                    subtitle: l10n["settings_agent_subtitle"],
                    icon: "sparkles",
                    color: .pink
                )
            }

            Section {
                HStack(alignment: .center, spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(AdeckHighlight.softFill(for: colorScheme))
                            .frame(width: 32, height: 32)
                        Image(systemName: "clock.badge.checkmark")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(AdeckHighlight.foreground(for: colorScheme))
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text(l10n["agent_scheduled_tasks_title"])
                            .font(.callout.weight(.semibold))
                        Text(l10n["agent_scheduled_tasks_desc"])
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 8)

                    if experimental.adeckDaemonEnabled {
                        HStack(spacing: 6) {
                            if let openBots = SettingsWindowController.shared.openScheduledTasksInBotsWindow {
                                Button(l10n["agent_scheduled_tasks_open_bots_button"]) {
                                    openBots()
                                }
                                .controlSize(.small)
                            }
                            Button(l10n["agent_scheduled_tasks_manage_button"]) {
                                AdeckHUDManager.shared.showScheduledTasksSettings()
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(AdeckHighlight.solidFill)
                            .controlSize(.small)
                        }
                    } else {
                        Button(l10n["agent_scheduled_tasks_enable_bots_button"]) {
                            AdeckHUDManager.shared.showExperimentalSettings()
                        }
                        .controlSize(.small)
                    }
                }
                .padding(.vertical, 2)
            } header: {
                Text(l10n["agent_scheduled_tasks_section"])
            } footer: {
                Text(l10n["agent_scheduled_tasks_footer"])
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Toggle(isOn: agentHooksToggleBinding) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(l10n["agent_hooks_settings_toggle_title"])
                            if hooksSettings.isApplying {
                                ProgressView()
                                    .controlSize(.mini)
                            } else {
                                Text(
                                    hooksSettings.isEnabled
                                        ? l10n["agent_hooks_settings_status_active"]
                                        : l10n["agent_hooks_settings_status_disabled"]
                                )
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(hooksSettings.isEnabled ? .green : .secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(
                                    Capsule().fill(
                                        hooksSettings.isEnabled
                                            ? Color.green.opacity(0.14)
                                            : Color.secondary.opacity(0.12)
                                    )
                                )
                            }
                        }
                        Text(l10n["agent_hooks_settings_toggle_desc"])
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .disabled(hooksSettings.isApplying)

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(l10n["agent_hooks_onboarding_title"])
                        Text(l10n["agent_hooks_settings_configure_desc"])
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(l10n["agent_hooks_configure_button"]) {
                        AdeckHUDManager.shared.showAgentHooksOnboarding()
                    }
                    .controlSize(.small)
                    .disabled(hooksSettings.isApplying)
                }

                if let error = hooksSettings.lastError, !error.isEmpty {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .textSelection(.enabled)
                }
            } header: {
                Text(l10n["agent_hooks_settings_section"])
            }

            Section(l10n["settings_agent_core_group"]) {
                Toggle(isOn: $handleApprovalsInAgentStatus) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(l10n["terminal_handle_approvals"])
                        Text(l10n["terminal_handle_approvals_desc"])
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .onChange(of: handleApprovalsInAgentStatus) { _, enabled in
                    AdeckHUDManager.shared.setHandlesApprovalsInAgentStatus(enabled)
                }

                TerminalBoolToggleRow(
                    title: l10n["terminal_agent_api"],
                    subtitle: l10n["terminal_agent_api_desc"],
                    rawValue: $model.values.agentApi,
                    defaultValue: true
                )

                TerminalBoolToggleRow(
                    title: l10n["terminal_isolated_session_preview"],
                    subtitle: l10n["terminal_isolated_session_preview_desc"],
                    rawValue: $model.values.isolatedSessionPreview,
                    defaultValue: false
                )

                Toggle(isOn: $filterEmptySessions) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(l10n["terminal_filter_empty_agent_sessions"])
                        Text(l10n["terminal_filter_empty_agent_sessions_desc"])
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Toggle(isOn: $visualAgentStreamingOutputEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(l10n["agent_visual_streaming_output"])
                        Text(l10n["agent_visual_streaming_output_desc"])
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityIdentifier("settings-visual-agent-streaming-toggle")
            }

            Section(l10n["display_section"]) {
                Toggle(isOn: $statusBarShowTerminal) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(l10n["status_bar_show_terminal"])
                        Text(l10n["status_bar_show_terminal_desc"])
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .onChange(of: statusBarShowTerminal) { _, _ in
                    AgentStatusPresentationSettings.postDidChange()
                }

                Toggle(isOn: $statusBarShowBot) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(l10n["status_bar_show_bot"])
                        Text(l10n["status_bar_show_bot_desc"])
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .onChange(of: statusBarShowBot) { _, _ in
                    AgentStatusPresentationSettings.postDidChange()
                }

                Toggle(isOn: $autoExpandOnCompletion) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(l10n["auto_expand_on_completion"])
                        Text(l10n["auto_expand_on_completion_desc"])
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .onChange(of: autoExpandOnCompletion) { _, _ in
                    AgentStatusPresentationSettings.postDidChange()
                }

                Toggle(isOn: $statusBarNotifyTerminal) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(l10n["status_bar_notify_terminal"])
                        Text(l10n["status_bar_notify_terminal_desc"])
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .disabled(!autoExpandOnCompletion || !statusBarShowTerminal)
                .onChange(of: statusBarNotifyTerminal) { _, _ in
                    AgentStatusPresentationSettings.postDidChange()
                }

                Toggle(isOn: $statusBarNotifyBot) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(l10n["status_bar_notify_bot"])
                        Text(l10n["status_bar_notify_bot_desc"])
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .disabled(!autoExpandOnCompletion || !statusBarShowBot)
                .onChange(of: statusBarNotifyBot) { _, _ in
                    AgentStatusPresentationSettings.postDidChange()
                }

                Toggle(isOn: $smartSuppress) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(l10n["smart_suppress"])
                        Text(l10n["smart_suppress_desc"])
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section {
                Text(l10n["auto_approve_tools_desc"])
                    .font(.caption)
                    .foregroundStyle(.secondary)

                LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                    ForEach(SettingsManager.allAutoApproveTools, id: \.name) { tool in
                        let binding = autoApproveBinding(for: tool.name)
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: tool.name)
                                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                Text(l10n["auto_approve_\(tool.name)"])
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                            Spacer(minLength: 4)
                            Toggle("", isOn: binding)
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.small)
                        }
                        .padding(8)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(binding.wrappedValue ? AdeckHighlight.accent.opacity(0.10) : Color.secondary.opacity(0.05))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(binding.wrappedValue ? AdeckHighlight.accent.opacity(0.42) : Color.clear, lineWidth: 1)
                        )
                    }
                }
                .padding(.vertical, 2)
            } header: {
                HStack {
                    Text(l10n["auto_approve_tools"])
                    Spacer()
                    if enabledAutoApproveCount > 0 {
                        Text(String(format: l10n["settings_enabled_count"], enabledAutoApproveCount))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section(l10n["sessions"]) {
                Picker(selection: $sessionTimeout) {
                    Text(l10n["no_cleanup"]).tag(0)
                    Text(l10n["10_minutes"]).tag(10)
                    Text(l10n["30_minutes"]).tag(30)
                    Text(l10n["1_hour"]).tag(60)
                    Text(l10n["2_hours"]).tag(120)
                } label: {
                    Text(l10n["session_cleanup"])
                    Text(l10n["session_cleanup_desc"])
                }
                Picker(selection: $rotationInterval) {
                    Text(l10n["3_seconds"]).tag(3)
                    Text(l10n["5_seconds"]).tag(5)
                    Text(l10n["8_seconds"]).tag(8)
                    Text(l10n["10_seconds"]).tag(10)
                } label: {
                    Text(l10n["rotation_interval"])
                    Text(l10n["rotation_interval_desc"])
                }
                Picker(selection: $maxToolHistory) {
                    Text(verbatim: "10").tag(10)
                    Text(verbatim: "20").tag(20)
                    Text(verbatim: "50").tag(50)
                    Text(verbatim: "100").tag(100)
                } label: {
                    Text(l10n["tool_history_limit"])
                    Text(l10n["tool_history_limit_desc"])
                }
                Picker(selection: pluginSessionModeBinding) {
                    Text(l10n["plugin_session_mode_separate"]).tag("separate")
                    Text(l10n["plugin_session_mode_merge"]).tag("merge")
                    Text(l10n["plugin_session_mode_hide"]).tag("hide")
                } label: {
                    Text(l10n["plugin_session_mode"])
                    Text(l10n["plugin_session_mode_desc"])
                }
            }

            Section {
                DisclosureGroup(isExpanded: $showAdvancedHooks) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(l10n["excluded_hook_cwd_title"])
                            .font(.subheadline.weight(.medium))
                        Text(l10n["excluded_hook_cwd_desc"])
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        TextField(l10n["excluded_hook_cwd_placeholder"], text: $excludedHookCwdSubstrings)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))
                    }
                    .padding(.vertical, 4)

                    VStack(alignment: .leading, spacing: 6) {
                        Toggle(l10n["webhook_enable"], isOn: $webhookEnabled)
                        Text(l10n["webhook_desc"])
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if webhookEnabled {
                            TextField(l10n["webhook_url_placeholder"], text: $webhookURL)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12, design: .monospaced))
                                .autocorrectionDisabled(true)
                            TextField(l10n["webhook_filter_placeholder"], text: $webhookEventFilter)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12, design: .monospaced))
                                .autocorrectionDisabled(true)
                            Text(l10n["webhook_filter_hint"])
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                } label: {
                    HStack {
                        Text(l10n["settings_agent_advanced_hooks"])
                        Spacer()
                        if webhookEnabled || !excludedHookCwdSubstrings.trimmingCharacters(in: .whitespaces).isEmpty {
                            Text(l10n["settings_configured_badge"])
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(AdeckHighlight.foreground)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(AdeckHighlight.accent.opacity(0.14)))
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            if webhookEnabled || !excludedHookCwdSubstrings.trimmingCharacters(in: .whitespaces).isEmpty {
                showAdvancedHooks = true
            }
        }
    }
}

// MARK: - 4. Window & Layout Page

private struct TerminalWindowLayoutPage: View {
    @ObservedObject private var l10n = L10n.shared
    @ObservedObject var model: TerminalSettingsViewModel
    @State private var openToolPanelsInTabs = EmbeddedToolTabsSettings.isEnabled()
    @State private var tabCloseReturnOrder = TabNavigationSettings.closeReturnOrder()
    @State private var sidebarTreeGuideWidth = SidebarAppearanceSettings.treeGuideWidth()

    var body: some View {
        Form {
            TerminalConfigBannerSection(model: model)

            Section {
                SettingsPageHeaderBanner(
                    title: l10n["terminalWindowQuick"],
                    subtitle: l10n["settings_window_subtitle"],
                    icon: "macwindow",
                    color: AdeckHighlight.accent,
                    badge: .newWindow
                )
            }

            Section(l10n["terminal_titlebar_style"]) {
                TitlebarStyleCardPicker(selection: $model.values.macosTitlebarStyle)
            }

            Section(l10n["settings_window_tool_tabs_group"]) {
                Toggle(isOn: Binding(
                    get: { openToolPanelsInTabs },
                    set: { enabled in
                        openToolPanelsInTabs = enabled
                        EmbeddedToolTabsSettings.setEnabled(enabled)
                    }
                )) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(l10n["settings_window_tool_tabs_title"])
                            Text(l10n["settings_badge_experimental"])
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(AdeckHighlight.foreground)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(AdeckHighlight.accent.opacity(0.14), in: Capsule())
                        }
                        Text(l10n["settings_window_tool_tabs_desc"])
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .center, spacing: 12) {
                        Text(l10n["settings_window_tab_close_return_order_title"])
                        Spacer()
                        Picker(
                            "",
                            selection: Binding(
                                get: { tabCloseReturnOrder },
                                set: { next in
                                    tabCloseReturnOrder = next
                                    TabNavigationSettings.setCloseReturnOrder(next)
                                }
                            )
                        ) {
                            Text(l10n["settings_window_tab_close_return_order_last_visited"])
                                .tag(TabCloseReturnOrder.lastVisited)
                            Text(l10n["settings_window_tab_close_return_order_natural"])
                                .tag(TabCloseReturnOrder.natural)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .fixedSize()
                    }
                    Text(l10n["settings_window_tab_close_return_order_desc"])
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: EmbeddedToolTabsSettings.didChangeNotification)) { _ in
                openToolPanelsInTabs = EmbeddedToolTabsSettings.isEnabled()
            }
            .onReceive(NotificationCenter.default.publisher(for: TabNavigationSettings.didChangeNotification)) { _ in
                tabCloseReturnOrder = TabNavigationSettings.closeReturnOrder()
            }

            Section(l10n["settings_window_sidebar_group"]) {
                SidebarTreeGuideWidthRow(
                    width: Binding(
                        get: { sidebarTreeGuideWidth },
                        set: { next in
                            let normalized = SidebarAppearanceSettings.normalizedTreeGuideWidth(next)
                            sidebarTreeGuideWidth = normalized
                            SidebarAppearanceSettings.setTreeGuideWidth(normalized)
                        }
                    )
                )
            }
            .onReceive(NotificationCenter.default.publisher(for: SidebarAppearanceSettings.didChangeNotification)) { _ in
                sidebarTreeGuideWidth = SidebarAppearanceSettings.treeGuideWidth()
            }
            .onReceive(NotificationCenter.default.publisher(for: AdeckSettingsRegistry.didChangeNotification)) { _ in
                sidebarTreeGuideWidth = SidebarAppearanceSettings.treeGuideWidth()
            }

            Section(l10n["settings_window_padding_group"]) {
                WindowPaddingLiveDiagram(
                    paddingXRaw: model.values.windowPaddingX,
                    paddingYRaw: model.values.windowPaddingY,
                    paddingColorRaw: model.values.windowPaddingColor
                )

                SettingsNumericSliderRow(
                    title: l10n["terminal_padding_x"],
                    subtitle: nil,
                    rawValue: $model.values.windowPaddingX,
                    defaultValue: 2.0,
                    range: 0.0...40.0,
                    step: 1.0,
                    formatValue: { "\(Int($0.rounded())) pt" },
                    serializeValue: { "\(Int($0.rounded()))" }
                )

                SettingsNumericSliderRow(
                    title: l10n["terminal_padding_y"],
                    subtitle: nil,
                    rawValue: $model.values.windowPaddingY,
                    defaultValue: 2.0,
                    range: 0.0...40.0,
                    step: 1.0,
                    formatValue: { "\(Int($0.rounded())) pt" },
                    serializeValue: { "\(Int($0.rounded()))" }
                )

                TerminalPicker(l10n["terminal_padding_balance"], selection: $model.values.windowPaddingBalance, options: [
                    ("", String(format: l10n["terminal_default_value"], l10n["terminal_off"])),
                    ("false", l10n["terminal_off"]),
                    ("true", l10n["terminal_on"]),
                    ("equal", l10n["terminal_padding_equal"]),
                ])

                TerminalPicker(l10n["terminal_padding_color"], selection: $model.values.windowPaddingColor, options: [
                    ("", String(format: l10n["terminal_default_value"], l10n["terminal_padding_background"])),
                    ("background", l10n["terminal_padding_background"]),
                    ("extend", l10n["terminal_padding_extend"]),
                    ("extend-always", l10n["terminal_padding_extend_always"]),
                ])
            }

            Section(l10n["settings_window_pointer_group"]) {
                TerminalBoolToggleRow(
                    title: l10n["terminal_mouse_hide_typing"],
                    subtitle: l10n["settings_mouse_hide_desc"],
                    rawValue: $model.values.mouseHideWhileTyping,
                    defaultValue: false
                )
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - 4b. Terminal Keybindings Page

private struct TerminalKeybindingsPage: View {
    @ObservedObject private var l10n = L10n.shared
    @ObservedObject var model: TerminalSettingsViewModel
    @State private var filterText = ""
    @State private var recordingActionID: String?
    @State private var filterFocusTrigger = 0
    @FocusState private var isFilterFocused: Bool

    private var customizedCount: Int {
        model.values.keybinds.count
    }

    private var conflictMap: [String: [TerminalKeybindSpec]] {
        GhosttyKeybindSyntax.conflicts(for: model.values.keybinds)
    }

    private func filteredSpecs(for group: TerminalKeybindGroup) -> [TerminalKeybindSpec] {
        let query = filterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let specs = TerminalKeybindCatalog.specs(for: group)
        guard !query.isEmpty else { return specs }
        return specs.filter { spec in
            if l10n[spec.titleKey].lowercased().contains(query) { return true }
            if spec.action.lowercased().contains(query) { return true }
            if spec.searchKeywords.contains(where: { $0.lowercased().contains(query) }) { return true }
            if let display = effectiveDisplayString(for: spec)?.lowercased(), display.contains(query) {
                return true
            }
            return false
        }
    }

    private func effectiveTrigger(for spec: TerminalKeybindSpec) -> String? {
        switch model.values.keybinds[spec.action] {
        case .custom(let custom):
            return custom
        case .disabled:
            return nil
        case nil:
            return spec.primaryDefaultTrigger
        }
    }

    private func effectiveDisplayString(for spec: TerminalKeybindSpec) -> String? {
        guard let trigger = effectiveTrigger(for: spec) else { return nil }
        return GhosttyKeybindSyntax.displayString(for: trigger)
    }

    private func setRecordedTrigger(_ trigger: String, for spec: TerminalKeybindSpec) {
        recordingActionID = nil
        if let defaultTrigger = spec.primaryDefaultTrigger,
           GhosttyKeybindSyntax.parseTrigger(trigger)?.canonicalString ==
           GhosttyKeybindSyntax.parseTrigger(defaultTrigger)?.canonicalString {
            model.values.keybinds.removeValue(forKey: spec.action)
        } else {
            model.values.keybinds[spec.action] = .custom(trigger)
        }
    }

    private func clearOrDisable(spec: TerminalKeybindSpec) {
        recordingActionID = nil
        if spec.defaultTriggers.isEmpty {
            model.values.keybinds.removeValue(forKey: spec.action)
        } else {
            model.values.keybinds[spec.action] = .disabled
        }
    }

    private func resetToDefault(spec: TerminalKeybindSpec) {
        recordingActionID = nil
        model.values.keybinds.removeValue(forKey: spec.action)
    }

    private func setGlobal(_ enabled: Bool, for spec: TerminalKeybindSpec) {
        guard let currentTrigger = effectiveTrigger(for: spec) else { return }
        let updated = GhosttyKeybindSyntax.toggleGlobal(in: currentTrigger, enabled: enabled)
        setRecordedTrigger(updated, for: spec)
    }

    private func configLineForCopy(spec: TerminalKeybindSpec) -> String {
        switch model.values.keybinds[spec.action] {
        case .custom(let custom):
            return "keybind = \(custom)=\(spec.action)"
        case .disabled:
            if let def = spec.primaryDefaultTrigger {
                return "keybind = \(def)=unbind"
            }
            return ""
        case nil:
            if let def = spec.primaryDefaultTrigger {
                return "keybind = \(def)=\(spec.action)"
            }
            return ""
        }
    }

    var body: some View {
        Form {
            TerminalConfigBannerSection(model: model)

            Section {
                SettingsPageHeaderBanner(
                    title: l10n["terminalKeybindings"],
                    subtitle: l10n["settings_keybindings_subtitle"],
                    icon: "command",
                    color: .indigo,
                    badge: .instant
                )
            }

            Section {
                HStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        TextField(l10n["keybind_filter_placeholder"], text: $filterText)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12))
                            .focused($isFilterFocused)
                            .adeckHUDAutoFocusOnAppear($isFilterFocused, enabled: false, trigger: filterFocusTrigger)
                        if !filterText.isEmpty {
                            Button {
                                filterText = ""
                                filterFocusTrigger &+= 1
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help(l10n["settings_search_clear"])
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(Color.secondary.opacity(0.10))
                    )

                    if customizedCount > 0 {
                        Text(String(format: l10n["keybind_customized_count"], customizedCount))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(AdeckHighlight.foreground)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(AdeckHighlight.accent.opacity(0.14), in: Capsule())

                        Button(l10n["keybind_reset_all"]) {
                            recordingActionID = nil
                            model.values.keybinds.removeAll()
                        }
                        .font(.system(size: 11.5))
                        .controlSize(.small)
                    }
                }

                Text(l10n["keybind_recorder_tip"])
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            let visibleGroups = TerminalKeybindGroup.allCases.filter { !filteredSpecs(for: $0).isEmpty }
            if visibleGroups.isEmpty {
                Section {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(.secondary)
                        Text(l10n["settings_search_empty"])
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 12)
                }
            } else {
                ForEach(visibleGroups) { group in
                    Section {
                        ForEach(filteredSpecs(for: group)) { spec in
                            keybindRow(spec)
                        }
                    } header: {
                        Label(l10n[group.titleKey], systemImage: group.icon)
                    }
                }
            }

            if !model.values.unmanagedKeybinds.isEmpty && filterText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(l10n["keybind_custom_rules_desc"])
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        ForEach(Array(model.values.unmanagedKeybinds.enumerated()), id: \.offset) { _, rule in
                            let configSnippet = "keybind = \(rule)"
                            Text(verbatim: configSnippet)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                    .padding(.vertical, 2)
                } header: {
                    Text(l10n["keybind_custom_rules_header"])
                }
            }
        }
        .formStyle(.grouped)
        .onDisappear {
            recordingActionID = nil
        }
    }

    @ViewBuilder
    private func keybindRow(_ spec: TerminalKeybindSpec) -> some View {
        let overrideState = model.values.keybinds[spec.action]
        let isCustomized = overrideState != nil
        let isDisabled: Bool = {
            if case .disabled = overrideState { return true }
            return effectiveTrigger(for: spec) == nil
        }()
        let trigger = effectiveTrigger(for: spec)
        let displayText: String = {
            if case .disabled = overrideState {
                return l10n["keybind_disabled_label"]
            }
            if let trigger {
                return GhosttyKeybindSyntax.displayString(for: trigger)
            }
            return l10n["keybind_unset_label"]
        }()
        let conflicts = conflictMap[spec.action] ?? []
        let isGlobal = trigger.map { GhosttyKeybindSyntax.isGlobalTrigger($0) } ?? false
        let preserveGlobal = spec.supportsGlobal && (trigger == nil || isGlobal)

        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(l10n[spec.titleKey])
                        .font(.system(size: 13))
                    if !conflicts.isEmpty {
                        let names = conflicts.map { l10n[$0.titleKey] }.joined(separator: ", ")
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.orange)
                            .help(String(format: l10n["keybind_conflict_tooltip"], names))
                    }
                }
                if isCustomized, let defaultTrigger = spec.primaryDefaultTrigger {
                    Text(String(
                        format: l10n["keybind_default_hint"],
                        GhosttyKeybindSyntax.displayString(for: defaultTrigger)
                    ))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
                }
            }

            Spacer(minLength: 8)

            if spec.supportsGlobal, trigger != nil {
                Toggle(l10n["keybind_global_toggle"], isOn: Binding(
                    get: { isGlobal },
                    set: { setGlobal($0, for: spec) }
                ))
                .toggleStyle(.checkbox)
                .controlSize(.small)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .help(l10n["keybind_global_help"])
            }

            GhosttyKeybindRecorderButton(
                displayText: displayText,
                isDefault: !isCustomized,
                isDisabled: isDisabled,
                hasConflict: !conflicts.isEmpty,
                isRecording: recordingActionID == spec.action,
                recordingHint: l10n["keybind_press_shortcut"],
                preserveGlobalOnRecord: preserveGlobal,
                onStartRecording: {
                    recordingActionID = spec.action
                },
                onStopRecording: {
                    if recordingActionID == spec.action {
                        recordingActionID = nil
                    }
                },
                onRecordTrigger: { newTrigger in
                    setRecordedTrigger(newTrigger, for: spec)
                },
                onClearBinding: {
                    clearOrDisable(spec: spec)
                }
            )

            if isCustomized {
                Button {
                    resetToDefault(spec: spec)
                } label: {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(l10n["keybind_reset_single"])
            }
        }
        .padding(.vertical, 1)
        .contentShape(Rectangle())
        .contextMenu {
            Button {
                recordingActionID = spec.action
            } label: {
                Label(l10n["keybind_menu_record"], systemImage: "keyboard")
            }

            if spec.supportsGlobal, trigger != nil {
                Button {
                    setGlobal(!isGlobal, for: spec)
                } label: {
                    Label(
                        isGlobal ? l10n["keybind_menu_disable_global"] : l10n["keybind_menu_enable_global"],
                        systemImage: "globe"
                    )
                }
            }

            if !isDisabled {
                Button {
                    clearOrDisable(spec: spec)
                } label: {
                    Label(
                        spec.defaultTriggers.isEmpty ? l10n["keybind_menu_clear"] : l10n["keybind_menu_disable"],
                        systemImage: "minus.circle"
                    )
                }
            }

            if isCustomized {
                Button {
                    resetToDefault(spec: spec)
                } label: {
                    Label(l10n["keybind_reset_single"], systemImage: "arrow.counterclockwise")
                }
            }

            Divider()

            let configLine = configLineForCopy(spec: spec)
            if !configLine.isEmpty {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(configLine, forType: .string)
                } label: {
                    Label(l10n["keybind_menu_copy_rule"], systemImage: "doc.on.doc")
                }
            }

            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(spec.action, forType: .string)
            } label: {
                Label(l10n["keybind_menu_copy_action"], systemImage: "curlybraces")
            }
        }
    }
}

// MARK: - 5. Input, Assist & Safety Page

private struct TerminalInputSafetyPage: View {
    @ObservedObject private var l10n = L10n.shared
    @ObservedObject var model: TerminalSettingsViewModel

    private var autosuggestionEnabled: Bool {
        model.values.autosuggestion != "false"
    }

    private var sessionRestoreEnabled: Bool {
        model.values.sessionRestore != "false"
    }

    var body: some View {
        Form {
            TerminalConfigBannerSection(model: model)

            Section {
                SettingsPageHeaderBanner(
                    title: l10n["terminalInputSafety"],
                    subtitle: l10n["settings_input_safety_subtitle"],
                    icon: "keyboard.badge.ellipsis",
                    color: .orange
                )
            }

            Section(l10n["terminal_keyboard"]) {
                OptionAsAltVisualDiagram(selection: model.values.macosOptionAsAlt)

                TerminalPicker(l10n["terminal_option_as_alt"], selection: $model.values.macosOptionAsAlt, options: [
                    ("", String(format: l10n["terminal_default_value"], l10n["terminal_automatic_alt"])),
                    ("true", l10n["terminal_both_option_keys"]),
                    ("left", l10n["terminal_left_option_key"]),
                    ("right", l10n["terminal_right_option_key"]),
                    ("false", l10n["terminal_disabled"]),
                ])

                Text(l10n["terminal_option_as_alt_desc"])
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section(l10n["settings_smart_assist_group"]) {
                TerminalBoolToggleRow(
                    title: l10n["terminal_autosuggestion"],
                    subtitle: l10n["terminal_autosuggestion_desc"],
                    rawValue: $model.values.autosuggestion,
                    defaultValue: true
                )
                AutosuggestionEffectPreview(enabled: autosuggestionEnabled)

                TerminalBoolToggleRow(
                    title: l10n["terminal_session_restore"],
                    subtitle: l10n["terminal_session_restore_desc"],
                    rawValue: $model.values.sessionRestore,
                    defaultValue: true
                )
                SessionRestoreEffectPreview(enabled: sessionRestoreEnabled)
            }

            Section(l10n["terminal_clipboard_safety"]) {
                VStack(alignment: .leading, spacing: 4) {
                    TerminalPicker(l10n["terminal_copy_on_select"], selection: $model.values.copyOnSelect, options: [
                        ("", String(format: l10n["terminal_default_value"], l10n["terminal_copy_none"])),
                        ("none", l10n["terminal_copy_none"]),
                        ("clipboard", l10n["terminal_copy_clipboard"]),
                        ("primary", l10n["terminal_copy_primary"]),
                        ("both", l10n["terminal_copy_both"]),
                    ])
                    Text(l10n["settings_copy_on_select_desc"])
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                TerminalBoolToggleRow(
                    title: l10n["terminal_paste_protection"],
                    subtitle: l10n["settings_paste_protection_desc"],
                    rawValue: $model.values.clipboardPasteProtection,
                    defaultValue: true
                )

                VStack(alignment: .leading, spacing: 4) {
                    TerminalPicker(l10n["terminal_confirm_close"], selection: $model.values.confirmCloseSurface, options: [
                        ("", String(format: l10n["terminal_default_value"], l10n["terminal_on"])),
                        ("true", l10n["terminal_on"]),
                        ("always", l10n["terminal_always"]),
                        ("false", l10n["terminal_off"]),
                    ])
                    Text(l10n["settings_confirm_close_desc"])
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - 6. File Preview Page

private struct FilePreviewSettingsPage: View {
    @ObservedObject private var l10n = L10n.shared
    @ObservedObject var navigation: SettingsNavigation
    @State private var expandedGroups: Set<FilePreviewCategory> = []
    @State private var settingsRevision = 0

    private var enabledFormatCount: Int {
        _ = settingsRevision
        return FilePreviewSettings.formatGroups.reduce(0) { partial, group in
            partial + group.formats.filter {
                FilePreviewSettings.isEnabled(format: $0, category: group.category)
            }.count
        }
    }

    private var totalFormatCount: Int {
        FilePreviewSettings.allFormats.count
    }

    private var allEnabled: Binding<Bool> {
        Binding(
            get: {
                _ = settingsRevision
                return FilePreviewSettings.allFormats.allSatisfy { format in
                    guard let category = category(for: format) else { return true }
                    return FilePreviewSettings.isEnabled(format: format, category: category)
                }
            },
            set: { enabled in
                for format in FilePreviewSettings.allFormats {
                    FilePreviewSettings.setEnabled(enabled, forFormat: format)
                }
                settingsRevision += 1
            }
        )
    }

    var body: some View {
        ScrollViewReader { proxy in
            Form {
                Section {
                    SettingsPageHeaderBanner(
                        title: l10n["terminalFilePreview"],
                        subtitle: l10n["file_preview_desc"],
                        icon: "doc.text.magnifyingglass",
                        color: .mint,
                        badge: .instant
                    )
                }

                Section {
                    Toggle(isOn: allEnabled) {
                        HStack {
                            settingsLabel(
                                l10n["file_preview_all"],
                                detail: l10n["file_preview_all_desc"],
                                icon: "eye.fill",
                                color: AdeckHighlight.accent
                            )
                            Spacer()
                            Text(verbatim: "\(enabledFormatCount)/\(totalFormatCount)")
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(Color.secondary.opacity(0.12)))
                        }
                    }
                }

                Section(l10n["file_preview_types"]) {
                    ForEach(FilePreviewSettings.formatGroups) { group in
                        let enabledInGroup = group.formats.filter {
                            _ = settingsRevision
                            return FilePreviewSettings.isEnabled(format: $0, category: group.category)
                        }.count
                        DisclosureGroup(
                            isExpanded: Binding(
                                get: { expandedGroups.contains(group.category) },
                                set: { expanded in
                                    if expanded {
                                        expandedGroups.insert(group.category)
                                    } else {
                                        expandedGroups.remove(group.category)
                                    }
                                }
                            )
                        ) {
                            ForEach(group.formats, id: \.self) { format in
                                Toggle(isOn: formatBinding(format, category: group.category)) {
                                    Text(formatTitle(format))
                                        .font(.system(.body, design: .monospaced))
                                }
                                .id(format)
                                .listRowBackground(
                                    navigation.filePreviewFormat == format
                                        ? AdeckHighlight.accent.opacity(0.16)
                                        : Color.clear
                                )
                            }
                        } label: {
                            let metadata = groupMetadata(group.category)
                            HStack {
                                settingsLabel(
                                    metadata.title,
                                    detail: metadata.detail,
                                    icon: metadata.icon,
                                    color: metadata.color
                                )
                                Spacer()
                                Text(verbatim: "\(enabledInGroup)/\(group.formats.count)")
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                Section(l10n["file_preview_behavior"]) {
                    informationRow(
                        l10n["file_preview_complete_title"],
                        detail: l10n["file_preview_complete_desc"],
                        icon: "doc.text.fill"
                    )
                    informationRow(
                        l10n["file_preview_html_title"],
                        detail: l10n["file_preview_html_desc"],
                        icon: "safari.fill"
                    )
                    informationRow(
                        l10n["file_preview_tools_title"],
                        detail: l10n["file_preview_tools_desc"],
                        icon: "magnifyingglass"
                    )
                    informationRow(
                        l10n["file_preview_fallback_title"],
                        detail: l10n["file_preview_fallback_desc"],
                        icon: "arrow.up.forward.app.fill"
                    )
                }

                Section {
                    Button(l10n["file_preview_reset"]) {
                        FilePreviewSettings.reset()
                        settingsRevision += 1
                    }
                }
            }
            .formStyle(.grouped)
            .onAppear { focusRequestedFormat(using: proxy) }
            .onChange(of: navigation.filePreviewFormat) { _, _ in
                focusRequestedFormat(using: proxy)
            }
            .onReceive(NotificationCenter.default.publisher(for: AdeckSettingsRegistry.didChangeNotification)) { _ in
                settingsRevision += 1
            }
        }
    }

    private func formatBinding(_ format: String, category: FilePreviewCategory) -> Binding<Bool> {
        Binding(
            get: {
                _ = settingsRevision
                return FilePreviewSettings.isEnabled(format: format, category: category)
            },
            set: { enabled in
                FilePreviewSettings.setEnabled(enabled, forFormat: format)
                settingsRevision += 1
            }
        )
    }

    private func category(for format: String) -> FilePreviewCategory? {
        FilePreviewSettings.formatGroups.first(where: { $0.formats.contains(format) })?.category
    }

    private func focusRequestedFormat(using proxy: ScrollViewProxy) {
        guard let format = navigation.filePreviewFormat,
              let category = category(for: format) else { return }
        expandedGroups.insert(category)
        Task { @MainActor in
            await Task.yield()
            withAnimation { proxy.scrollTo(format, anchor: .center) }
        }
    }

    private func formatTitle(_ format: String) -> String {
        format == FilePreviewSettings.otherTextIdentifier
            ? l10n["file_preview_other_text"]
            : ".\(format)"
    }

    private func groupMetadata(
        _ category: FilePreviewCategory
    ) -> (title: String, detail: String, icon: String, color: Color) {
        switch category {
        case .markdown:
            (l10n["file_preview_markdown"], l10n["file_preview_markdown_formats"], "doc.richtext", .indigo)
        case .document:
            (l10n["file_preview_documents"], l10n["file_preview_document_formats"], "doc.text.magnifyingglass", .mint)
        case .html:
            (l10n["file_preview_web"], l10n["file_preview_web_formats"], "safari.fill", .orange)
        case .image:
            (l10n["file_preview_images"], l10n["file_preview_image_formats"], "photo.fill.on.rectangle.fill", AdeckHighlight.accent)
        case .svg:
            (l10n["file_preview_svg"], l10n["file_preview_svg_formats"], "point.3.connected.trianglepath.dotted", .purple)
        case .audio:
            (l10n["file_preview_audio"], l10n["file_preview_audio_formats"], "waveform", .pink)
        case .code:
            (l10n["file_preview_code"], l10n["file_preview_code_formats"], "chevron.left.forwardslash.chevron.right", .teal)
        }
    }

    private func settingsLabel(
        _ title: String,
        detail: String,
        icon: String,
        color: Color
    ) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 3)
        } icon: {
            Image(systemName: icon)
                .foregroundStyle(color)
                .frame(width: 22)
        }
    }

    private func informationRow(
        _ title: String,
        detail: String,
        icon: String
    ) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 3)
        } icon: {
            Image(systemName: icon)
                .foregroundStyle(.secondary)
                .frame(width: 22)
        }
    }
}

// MARK: - 7. QuickPalette Unified Page

private struct QuickPaletteUnifiedPage: View {
    @ObservedObject private var l10n = L10n.shared
    @ObservedObject var navigation: SettingsNavigation

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Picker(l10n["quickPalette"], selection: $navigation.quickPaletteTab) {
                    Text(l10n["qp_tab_overview"]).tag(QuickPaletteSettingsTab.overview)
                    Text(l10n["qp_tab_clipboard"]).tag(QuickPaletteSettingsTab.clipboard)
                    Text(l10n["qp_tab_commands"]).tag(QuickPaletteSettingsTab.commands)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)

            Divider()

            Group {
                switch navigation.quickPaletteTab {
                case .overview:
                    QPOverviewTab(navigation: navigation)
                case .clipboard:
                    QPClipboardSnippetsTab()
                case .commands:
                    QPCommandsBackupTab()
                }
            }
        }
    }
}

private struct QPOverviewTab: View {
    @ObservedObject private var l10n = L10n.shared
    @ObservedObject var navigation: SettingsNavigation
    @AppStorage("AgenticLauncherEnabled") private var launcherEnabled = true
    @AppStorage("AgenticLauncher.hotkeyKeyCode") private var keyCode: Int = 49
    @AppStorage("AgenticLauncher.hotkeyModifiers") private var modifiers: Int = 2304
    @AppStorage("AgenticLauncher.featureFileSearch") private var fileSearch = true
    @AppStorage("AgenticLauncher.featureSlashSkills") private var slashSkills = false
    @AppStorage("AgenticLauncher.featureNotes") private var notes = true
    @AppStorage("AgenticLauncher.featureSystemActions") private var systemActions = true
    @AppStorage("AgenticLauncher.featureWindowCommands") private var windowCommands = true
    @AppStorage("AgenticLauncher.featureHyperKey") private var hyperKey = false
    @AppStorage("AgenticLauncher.featureInputSource") private var inputSource = false
    @State private var recording = false

    var body: some View {
        Form {
            Section {
                SettingsPageHeaderBanner(
                    title: l10n["quickPalette"],
                    subtitle: l10n["qp_shortcuts_desc"],
                    icon: "command.square.fill",
                    color: .purple,
                    badge: .instant
                )
            }

            if let conflict = navigation.hotkeyConflict {
                Section {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundColor(.orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(l10n["qp_hotkey_conflict_title"])
                                .font(.system(size: 12, weight: .semibold))
                            Text(String(format: l10n["qp_hotkey_conflict_desc"], conflict))
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }

            Section(l10n["qpShortcuts"]) {
                Toggle(l10n["qp_launcher_enabled"], isOn: $launcherEnabled)

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(l10n["qp_hotkey_toggle_panel"])
                        Text(l10n["settings_qp_hotkey_hint"])
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    KeyRecorderButton(
                        keyCode: $keyCode,
                        modifiers: $modifiers,
                        recording: $recording,
                        placeholder: l10n["qp_hotkey_record_prompt"]
                    )
                    .onChange(of: keyCode) { _, _ in postHotkeyChanged() }
                    .onChange(of: modifiers) { _, _ in postHotkeyChanged() }
                    Button(l10n["qp_hotkey_reset"]) {
                        keyCode = 49
                        modifiers = 2304
                        postHotkeyChanged()
                    }
                    .controlSize(.small)
                }
            }

            Section(l10n["qpFeatures"]) {
                featureToggle(l10n["qp_feature_files"], icon: "doc.text.magnifyingglass", color: AdeckHighlight.accent, isOn: $fileSearch)
                featureToggle(l10n["qp_feature_slash_skills"], icon: "chevron.left.forwardslash.chevron.right", color: .pink, isOn: $slashSkills)
                featureToggle(l10n["qp_feature_notes"], icon: "note.text", color: .orange, isOn: $notes)
                featureToggle(l10n["qp_feature_system"], icon: "switch.2", color: .teal, isOn: $systemActions)
                featureToggle(l10n["qp_feature_windows"], icon: "macwindow.on.rectangle", color: .indigo, isOn: $windowCommands)
            }

            Section {
                featureToggle(l10n["qp_feature_hyper_key"], icon: "capslock.fill", color: .purple, isOn: $hyperKey)
                featureToggle(l10n["qp_feature_input_source"], icon: "globe", color: .green, isOn: $inputSource)
            } header: {
                Text(l10n["settings_qp_system_enhancements"])
            } footer: {
                Text(l10n["qp_feature_hyper_key_desc"])
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onChange(of: hyperKey) { _, _ in postFeaturesChanged() }
        .onChange(of: inputSource) { _, _ in postFeaturesChanged() }
    }

    private func featureToggle(_ title: String, icon: String, color: Color, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) {
            Label {
                Text(title)
            } icon: {
                Image(systemName: icon)
                    .foregroundStyle(color)
                    .frame(width: 20)
            }
        }
    }

    private func postHotkeyChanged() {
        navigation.hotkeyConflict = nil
        NotificationCenter.default.post(
            name: Notification.Name("dev.adeck.mac.agenticLauncherHotkeyDidChange"),
            object: nil
        )
    }

    private func postFeaturesChanged() {
        NotificationCenter.default.post(
            name: Notification.Name("dev.adeck.mac.agenticLauncherFeaturesDidChange"),
            object: nil
        )
    }
}

private struct QPClipboardSnippetsTab: View {
    @ObservedObject private var l10n = L10n.shared
    @AppStorage("AgenticLauncher.clipboardMonitorEnabled") private var monitorEnabled = true
    @AppStorage("AgenticLauncher.clipboardMaxText") private var maxText = 500
    @AppStorage("AgenticLauncher.clipboardMaxImage") private var maxImage = 100
    @AppStorage("AgenticLauncher.snippetExpanderEnabled") private var expanderEnabled = true

    var body: some View {
        Form {
            Section(l10n["qpClipboard"]) {
                Toggle(isOn: $monitorEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(l10n["qp_clipboard_monitor_enabled"])
                        Text(l10n["qp_clipboard_desc"])
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if monitorEnabled {
                    Stepper(value: $maxText, in: 50...5000, step: 50) {
                        HStack {
                            Text(l10n["qp_max_text"])
                            Spacer()
                            Text("\(maxText)")
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }
                    Stepper(value: $maxImage, in: 10...1000, step: 10) {
                        HStack {
                            Text(l10n["qp_max_image"])
                            Spacer()
                            Text("\(maxImage)")
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            Section(l10n["qpSnippets"]) {
                Toggle(isOn: $expanderEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(l10n["qp_snippet_expander_enabled"])
                        Text(l10n["qp_snippets_desc"])
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

private struct QPCommandDraft: Identifiable {
    let id = UUID()
    var name = ""
    var command = ""
    var keyword = ""
}

private struct QPLinkDraft: Identifiable {
    let id = UUID()
    var name = ""
    var destination = ""
    var keyword = ""
}

private struct QPCommandsBackupTab: View {
    @ObservedObject private var l10n = L10n.shared
    @State private var commands: [[String: String]] = []
    @State private var links: [[String: String]] = []
    @State private var newCommand: QPCommandDraft?
    @State private var newLink: QPLinkDraft?

    var body: some View {
        Form {
            Section(l10n["qp_custom_commands"]) {
                if commands.isEmpty {
                    Text(l10n["qp_commands_desc"])
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ForEach(Array(commands.enumerated()), id: \.offset) { index, item in
                    let cmd = item["command"] ?? ""
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item["name"] ?? "")
                            Text(cmd)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        Button(role: .destructive) {
                            commands.remove(at: index)
                            persistCommands()
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                    }
                    .contextMenu {
                        Button(l10n["settings_copy_command"]) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(cmd, forType: .string)
                        }
                        Button(l10n["remote_remove"], role: .destructive) {
                            commands.remove(at: index)
                            persistCommands()
                        }
                    }
                }
                Button(l10n["qp_add_command"]) {
                    newCommand = QPCommandDraft()
                }
            }

            Section(l10n["qp_quicklinks"]) {
                ForEach(Array(links.enumerated()), id: \.offset) { index, item in
                    let destination = item["destination"] ?? ""
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item["name"] ?? "")
                            Text(destination)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        Button(role: .destructive) {
                            links.remove(at: index)
                            persistLinks()
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                    }
                    .contextMenu {
                        Button(l10n["settings_copy_url"]) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(destination, forType: .string)
                        }
                        Button(l10n["remote_remove"], role: .destructive) {
                            links.remove(at: index)
                            persistLinks()
                        }
                    }
                }
                Button(l10n["qp_add_quicklink"]) {
                    newLink = QPLinkDraft()
                }
            }

            Section(l10n["qpBackup"]) {
                Text(l10n["qp_backup_desc"])
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    Button(l10n["qp_export_settings"]) {
                        NotificationCenter.default.post(
                            name: Notification.Name("dev.adeck.mac.agenticLauncherExportSettings"),
                            object: nil
                        )
                    }
                    Button(l10n["qp_import_settings"]) {
                        NotificationCenter.default.post(
                            name: Notification.Name("dev.adeck.mac.agenticLauncherImportSettings"),
                            object: nil
                        )
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { reload() }
        .sheet(item: $newCommand) { draft in
            QPEditorSheet(
                title: l10n["qp_add_command"],
                fields: [
                    (l10n["qp_field_name"], draft.name),
                    (l10n["qp_field_command"], draft.command),
                    (l10n["qp_field_keyword"], draft.keyword),
                ],
                onSave: { values in
                    commands.append([
                        "id": UUID().uuidString,
                        "name": values[0],
                        "command": values[1],
                        "keyword": values[2],
                    ])
                    persistCommands()
                    newCommand = nil
                },
                onCancel: { newCommand = nil }
            )
        }
        .sheet(item: $newLink) { draft in
            QPEditorSheet(
                title: l10n["qp_add_quicklink"],
                fields: [
                    (l10n["qp_field_name"], draft.name),
                    (l10n["qp_field_url"], draft.destination),
                    (l10n["qp_field_keyword"], draft.keyword),
                ],
                onSave: { values in
                    links.append([
                        "id": UUID().uuidString,
                        "name": values[0],
                        "destination": values[1],
                        "keyword": values[2],
                    ])
                    persistLinks()
                    newLink = nil
                },
                onCancel: { newLink = nil }
            )
        }
    }

    private func reload() {
        commands = decode(key: "AgenticLauncher.customCommands")
        links = decode(key: "AgenticLauncher.quicklinks")
    }

    private func persistCommands() {
        encode(commands, key: "AgenticLauncher.customCommands")
    }

    private func persistLinks() {
        encode(links, key: "AgenticLauncher.quicklinks")
    }

    private func decode(key: String) -> [[String: String]] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let items = try? JSONDecoder().decode([[String: String]].self, from: data)
        else { return [] }
        return items
    }

    private func encode(_ items: [[String: String]], key: String) {
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

private struct QPEditorSheet: View {
    @ObservedObject private var l10n = L10n.shared
    let title: String
    @State var fields: [(String, String)]
    let onSave: ([String]) -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            ForEach(fields.indices, id: \.self) { index in
                TextField(fields[index].0, text: Binding(
                    get: { fields[index].1 },
                    set: { fields[index].1 = $0 }
                ))
                .textFieldStyle(.roundedBorder)
            }
            HStack {
                Spacer()
                Button(l10n["qp_cancel"], action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button(l10n["qp_save"]) { onSave(fields.map(\.1)) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 360)
        .onExitCommand(perform: onCancel)
    }
}

// MARK: - 8. Remote SSH Hosts Page

private struct RemoteHostsPage: View {
    @ObservedObject private var l10n = L10n.shared
    @ObservedObject private var remoteManager = RemoteManager.shared

    @State private var discoveredHosts: [SSHConfigHostEntry] = []
    @State private var showAddHostForm = false
    @State private var name = ""
    @State private var host = ""
    @State private var user = ""
    @State private var port = ""
    @State private var identityFile = ""
    @State private var authSocket = ""
    @State private var autoConnect = false

    private var unaddedDiscoveredHosts: [SSHConfigHostEntry] {
        let existing = Set(remoteManager.hosts.map { $0.host.lowercased() })
        return discoveredHosts.filter { !existing.contains($0.alias.lowercased()) }
    }

    var body: some View {
        Form {
            Section {
                SettingsPageHeaderBanner(
                    title: l10n["remoteHosts"],
                    subtitle: l10n["remote_hint"],
                    icon: "server.rack",
                    color: .cyan
                )
            }

            Section(l10n["remote_hosts"]) {
                if remoteManager.hosts.isEmpty {
                    Text(l10n["remote_hosts_empty"])
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(remoteManager.hosts) { remoteHost in
                        RemoteHostRow(host: remoteHost)
                    }
                }
            }

            Section {
                if unaddedDiscoveredHosts.isEmpty {
                    Text(l10n["remote_ssh_config_empty"])
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(unaddedDiscoveredHosts) { entry in
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.alias)
                                    .font(.body.weight(.medium))
                                Text(entry.displayAddress)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                            Spacer()
                            Button(l10n["remote_open_terminal"]) {
                                NotificationCenter.default.post(
                                    name: TerminalActivator.openRemoteSessionTerminalNotification,
                                    object: nil,
                                    userInfo: ["sshTarget": entry.alias]
                                )
                            }
                            .buttonStyle(.bordered)
                            Button(l10n["remote_add_from_config"]) {
                                remoteManager.addHost(RemoteHost(
                                    name: entry.alias,
                                    host: entry.alias,
                                    user: "",
                                    port: nil,
                                    identityFile: "",
                                    autoConnect: false
                                ))
                            }
                            .buttonStyle(.borderedProminent)
                        }
                        .padding(.vertical, 2)
                        .contextMenu {
                            Button(l10n["remote_open_terminal"]) {
                                NotificationCenter.default.post(
                                    name: TerminalActivator.openRemoteSessionTerminalNotification,
                                    object: nil,
                                    userInfo: ["sshTarget": entry.alias]
                                )
                            }
                            Button(l10n["settings_copy_ssh_address"]) {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(entry.displayAddress, forType: .string)
                            }
                        }
                    }
                }
            } header: {
                Text(l10n["remote_ssh_config_discovered"])
            } footer: {
                Text(l10n["remote_ssh_config_note"])
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                DisclosureGroup(l10n["add_remote_host"], isExpanded: $showAddHostForm) {
                    TextField(l10n["remote_name"], text: $name)
                    TextField(l10n["remote_host"], text: $host)
                    TextField(l10n["remote_user"], text: $user)
                    TextField(l10n["remote_port"], text: $port)
                    TextField(l10n["remote_identity"], text: $identityFile)
                    TextField(l10n["remote_auth_socket"], text: $authSocket,
                              prompt: Text(l10n["remote_auth_socket_placeholder"]))
                    Toggle(l10n["remote_auto_connect"], isOn: $autoConnect)

                    Button(l10n["remote_add_button"]) {
                        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
                        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmedName.isEmpty, !trimmedHost.isEmpty else { return }

                        remoteManager.addHost(RemoteHost(
                            name: trimmedName,
                            host: trimmedHost,
                            user: user.trimmingCharacters(in: .whitespacesAndNewlines),
                            port: Int(port.trimmingCharacters(in: .whitespacesAndNewlines)),
                            identityFile: identityFile.trimmingCharacters(in: .whitespacesAndNewlines),
                            autoConnect: autoConnect,
                            authSocket: authSocket.trimmingCharacters(in: .whitespacesAndNewlines)
                        ))

                        name = ""
                        host = ""
                        user = ""
                        port = ""
                        identityFile = ""
                        authSocket = ""
                        autoConnect = false
                    }
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            discoveredHosts = SSHConfigParser.loadDefault()
            if remoteManager.hosts.isEmpty && discoveredHosts.isEmpty {
                showAddHostForm = true
            }
        }
    }
}

private struct RemoteHostRow: View {
    @ObservedObject private var l10n = L10n.shared
    @ObservedObject private var remoteManager = RemoteManager.shared
    let host: RemoteHost

    private var status: SSHForwarder.Status {
        remoteManager.connectionStatus[host.id] ?? .disconnected
    }

    private var statusText: String {
        switch status {
        case .connected: return l10n["remote_connected"]
        case .connecting: return l10n["remote_connecting"]
        case .disconnected: return l10n["remote_disconnected"]
        case .failed(let message): return message
        }
    }

    private var hasHooksInstalled: Bool {
        remoteManager.hooksInstalled.contains(host.id)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(host.name)
                            .font(.body.weight(.medium))
                        Text(hasHooksInstalled ? l10n["remote_hooks_badge_installed"] : l10n["remote_hooks_badge_osc7501"])
                            .font(.system(size: 10, weight: .medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                Capsule().fill(hasHooksInstalled ? Color.green.opacity(0.16) : Color.secondary.opacity(0.14))
                            )
                            .foregroundStyle(hasHooksInstalled ? Color.green : Color.secondary)
                    }
                    Text(host.displayAddress)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                Spacer()
                if remoteManager.installRunning[host.id] == true || remoteManager.diagnosticsRunning[host.id] == true {
                    ProgressView()
                        .controlSize(.small)
                }
            }

            Text(statusText)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)

            if let message = remoteManager.lastMessage[host.id], !message.isEmpty {
                Text(message)
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .lineLimit(2)
                    .textSelection(.enabled)
            }

            if let diag = remoteManager.diagnosticsOutput[host.id], !diag.isEmpty {
                Text(diag)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.08)))
            }

            HStack(spacing: 8) {
                Button(l10n["remote_open_terminal"]) { openRemoteTerminal() }

                switch status {
                case .connected, .connecting:
                    Button(l10n["remote_disconnect"]) { remoteManager.disconnect(id: host.id) }
                default:
                    Button(l10n["remote_connect"]) { remoteManager.connect(id: host.id) }
                }

                Button(l10n["reinstall"]) { remoteManager.reconnect(id: host.id) }

                if hasHooksInstalled {
                    Button(l10n["remote_uninstall_hooks"]) {
                        Task { _ = await remoteManager.uninstallHooks(id: host.id) }
                    }
                }

                Button(l10n["remote_diagnose"]) {
                    Task { await remoteManager.runDiagnostics(id: host.id) }
                }

                Button(role: .destructive) {
                    remoteManager.removeHost(id: host.id)
                } label: {
                    Text(l10n["remote_remove"])
                }
            }
            .buttonStyle(.bordered)
        }
        .padding(.vertical, 4)
        .contextMenu {
            Button(l10n["remote_open_terminal"]) { openRemoteTerminal() }
            Button(l10n["settings_copy_ssh_address"]) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(host.displayAddress, forType: .string)
            }
            Divider()
            Button(l10n["remote_diagnose"]) {
                Task { await remoteManager.runDiagnostics(id: host.id) }
            }
            Button(l10n["remote_remove"], role: .destructive) {
                remoteManager.removeHost(id: host.id)
            }
        }
    }

    private func openRemoteTerminal() {
        NotificationCenter.default.post(
            name: TerminalActivator.openRemoteSessionTerminalNotification,
            object: nil,
            userInfo: [
                "hostId": host.id,
                "sshTarget": host.sshTarget,
                "port": host.port as Any,
                "identityFile": host.identityFile,
            ]
        )
    }
}

// MARK: - 9. Performance Page

private struct PerformancePage: View {
    @ObservedObject private var l10n = L10n.shared
    @AppStorage(TerminalRenderingSettings.backgroundOnlyWhenInactiveKey)
    private var backgroundOnlyWhenInactive =
        TerminalRenderingSettings.backgroundOnlyWhenInactiveDefault
    @AppStorage(MemoryReclamationSettings.thresholdMBKey)
    private var memoryReclamationThresholdMB = MemoryReclamationSettings.autoSentinelMB
    @AppStorage(SettingsKey.agentHibernationEnabled)
    private var agentHibernationEnabled = SettingsDefaults.agentHibernationEnabled
    @AppStorage(SettingsKey.agentHibernationIdleMinutes)
    private var agentHibernationIdleMinutes = SettingsDefaults.agentHibernationIdleMinutes

    var body: some View {
        Form {
            Section {
                SettingsPageHeaderBanner(
                    title: l10n["performance"],
                    subtitle: l10n["settings_performance_subtitle"],
                    icon: "gauge.with.dots.needle.67percent",
                    color: .green,
                    badge: .instant
                )
            }

            Section(l10n["performance_terminal_memory"]) {
                Toggle(isOn: $backgroundOnlyWhenInactive) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(l10n["terminal_inactive_background_only"])
                        Text(l10n["terminal_inactive_background_only_desc"])
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .onChange(of: backgroundOnlyWhenInactive) { _, enabled in
                    NotificationCenter.default.post(
                        name: TerminalRenderingSettings.didChangeNotification,
                        object: enabled
                    )
                }

                MemoryReclamationGauge(thresholdMB: memoryReclamationThresholdMB)

                Picker(selection: $memoryReclamationThresholdMB) {
                    Text(
                        String(
                            format: l10n["memory_reclamation_auto"],
                            MemoryReclamationSettings.formatMB(
                                MemoryReclamationSettings.recommendedThresholdMB()
                            )
                        )
                    ).tag(MemoryReclamationSettings.autoSentinelMB)
                    Text(l10n["memory_reclamation_off"])
                        .tag(MemoryReclamationSettings.disabledSentinelMB)
                    ForEach(MemoryReclamationSettings.stepOptionsMB, id: \.self) { stepMB in
                        Text(MemoryReclamationSettings.formatMB(stepMB)).tag(stepMB)
                    }
                } label: {
                    Text(l10n["memory_reclamation_threshold"])
                    Text(l10n["memory_reclamation_threshold_desc"])
                }
                .onChange(of: memoryReclamationThresholdMB) { _, newValue in
                    NotificationCenter.default.post(
                        name: MemoryReclamationSettings.didChangeNotification,
                        object: newValue
                    )
                }
            }

            Section(l10n["performance_agent_hibernation"]) {
                Toggle(isOn: $agentHibernationEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(l10n["agent_hibernation_enabled"])
                        Text(l10n["agent_hibernation_desc"])
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if agentHibernationEnabled {
                    Picker(selection: $agentHibernationIdleMinutes) {
                        Text(l10n["5_minutes"]).tag(5)
                        Text(l10n["15_minutes"]).tag(15)
                        Text(l10n["30_minutes"]).tag(30)
                        Text(l10n["1_hour"]).tag(60)
                        Text(l10n["2_hours"]).tag(120)
                        Text(l10n["4_hours"]).tag(240)
                    } label: {
                        Text(l10n["agent_hibernation_idle_window"])
                        Text(l10n["agent_hibernation_idle_window_desc"])
                    }
                }
            }

            DiskCleanupSettingsSection()
        }
        .formStyle(.grouped)
        .navigationTitle(l10n["performance"])
    }
}

// MARK: - 10. Experimental Features Page

private struct ExperimentalFeaturesPage: View {
    @ObservedObject private var l10n = L10n.shared
    @ObservedObject private var experimental = ExperimentalFeaturesSettings.shared
    @ObservedObject private var cloudAccountRegistry = CloudAccountExtensionRegistry.shared
    @ObservedObject var navigation: SettingsNavigation

    var body: some View {
        Form {
            Section {
                SettingsPageHeaderBanner(
                    title: l10n["experimental"],
                    subtitle: l10n["settings_experimental_subtitle"],
                    icon: "flask.fill",
                    color: .purple,
                    badge: .instant
                )
            }

            Section {
                Toggle(isOn: $experimental.adeckDaemonEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(l10n["experimental_bots_title"])
                            experimentalPreviewBadge
                        }
                        Text(l10n["experimental_bots_desc"])
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if experimental.adeckDaemonEnabled {
                    HStack {
                        Spacer()
                        Button(l10n["experimental_open_bots_settings"]) {
                            navigation.page = .adeckDaemon
                        }
                        .controlSize(.small)
                    }
                }

                if let cloudToggle = cloudAccountRegistry.service.makeExperimentalCloudToggleView(
                    isEnabled: $experimental.personalAIVaultEnabled,
                    requiresDaemonWarning: !experimental.adeckDaemonEnabled,
                    language: l10n.effectiveLanguage
                ) {
                    cloudToggle
                }

                Toggle(isOn: $experimental.splitPaneVisualAgentEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(l10n["experimental_split_pane_visual_agent_title"])
                            experimentalPreviewBadge
                        }
                        Text(l10n["experimental_split_pane_visual_agent_desc"])
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Toggle(isOn: $experimental.agentSideChatEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(l10n["experimental_agent_side_chat_title"])
                            experimentalPreviewBadge
                        }
                        Text(l10n["experimental_agent_side_chat_desc"])
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text(l10n["experimental_section_unstable"])
            } footer: {
                Text(l10n["experimental_unstable_footer"])
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .navigationTitle(l10n["experimental"])
    }

    private var experimentalPreviewBadge: some View {
        Text(l10n["experimental_badge_preview"])
            .font(.system(size: 10, weight: .semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(Capsule().fill(Color.purple.opacity(0.15)))
            .foregroundStyle(.purple)
    }
}

// MARK: - Shared Controls (Font Picker, Picker)

private struct TerminalPicker: View {
    let title: String
    @Binding var selection: String
    let options: [(String, String)]

    private var visibleOptions: [(String, String)] {
        guard !selection.isEmpty, !options.contains(where: { $0.0 == selection }) else {
            return options
        }
        return [(selection, selection)] + options
    }

    init(_ title: String, selection: Binding<String>, options: [(String, String)]) {
        self.title = title
        self._selection = selection
        self.options = options
    }

    var body: some View {
        Picker(title, selection: $selection) {
            ForEach(visibleOptions, id: \.0) { value, label in
                Text(label).tag(value)
            }
        }
    }
}

/// Font-family dropdown. Only lists families the app can actually resolve
/// (`NSFontManager.availableFontFamilies`), preventing unresolvable names from
/// distorting terminal cell metrics.
private struct TerminalFontFamilyPicker: View {
    @ObservedObject private var l10n = L10n.shared
    let title: String
    @Binding var selection: String

    init(_ title: String, selection: Binding<String>) {
        self.title = title
        self._selection = selection
    }

    private static let availableFamilies: [String] =
        NSFontManager.shared.availableFontFamilies.sorted {
            $0.localizedCaseInsensitiveCompare($1) == .orderedAscending
        }

    var body: some View {
        Picker(title, selection: $selection) {
            Text(l10n["terminal_font_default"]).tag("")

            if !selection.isEmpty && !Self.availableFamilies.contains(selection) {
                Text(verbatim: selection).tag(selection)
            }

            Divider()

            ForEach(Self.availableFamilies, id: \.self) { family in
                Text(verbatim: family).tag(family)
            }
        }
    }
}

// MARK: - Reusable Channel Views (Public API for AdeckDaemonSettingsView)

/// Reusable WeChat Channel settings content that can be placed inside a `Form` section or an expandable channel card.
public struct WeChatChannelSettingsContent: View {
    @ObservedObject private var l10n = L10n.shared
    @ObservedObject private var channel = ChannelCoordinator.shared

    public init() {}

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle(l10n["channel_enable"], isOn: $channel.enabled)
            Text(l10n["channel_experimental_hint"])
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 6) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 8, height: 8)
                Text(statusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }

            if let account = channel.boundAccountID {
                LabeledContent(l10n["channel_bound_account"], value: masked(account))
                Button(role: .destructive) { channel.unbind() } label: {
                    Text(l10n["channel_unbind"])
                }
            } else if let qr = channel.qrImage {
                HStack {
                    Spacer()
                    Image(nsImage: qr)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: 220, height: 220)
                        .accessibilityLabel(l10n["channel_qr_accessibility"])
                    Spacer()
                }
                Text(l10n["channel_scan_hint"])
                    .font(.caption)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .foregroundStyle(.secondary)
                Button(l10n["channel_refresh_qr"]) { channel.refreshBinding() }
            } else {
                Button(l10n["channel_bind"]) { channel.beginBinding() }
                    .disabled(!channel.enabled)
            }

            if let message = channel.statusMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var statusText: String {
        switch channel.state {
        case .disabled: l10n["channel_status_disabled"]
        case .unbound: l10n["channel_status_unbound"]
        case .waitingForScan: l10n["channel_status_waiting_scan"]
        case .connected: l10n["channel_status_connected"]
        case .reconnecting: l10n["channel_status_reconnecting"]
        case .failed(let message): message
        }
    }

    private var statusColor: Color {
        switch channel.state {
        case .connected: .green
        case .waitingForScan, .reconnecting: .orange
        case .failed: .red
        case .disabled, .unbound: .secondary
        }
    }

    private func masked(_ value: String) -> String {
        guard value.count > 8 else { return value }
        return String(value.prefix(4)) + "…" + String(value.suffix(4))
    }
}

/// Reusable WeChat Channel settings section embedded inside a SwiftUI `Form`.
public struct WeChatChannelSettingsSection: View {
    @ObservedObject private var l10n = L10n.shared

    public init() {}

    public var body: some View {
        Section(l10n["channel_wechat"]) {
            WeChatChannelSettingsContent()
        }
    }
}

/// Reusable Adeck Mobile App (Remote Access) channel settings content.
public struct RemoteAccessSettingsContent: View {
    @ObservedObject private var l10n = L10n.shared
    @ObservedObject private var cloudAccountRegistry = CloudAccountExtensionRegistry.shared
    @ObservedObject var remoteAccess: RemoteAccessIntegration
    @State private var busy = false
    @State private var deviceLabelDraft = ""
    @State private var savingLabel = false
    @State private var standaloneUsername = ""
    @State private var standalonePassword = ""
    @State private var standaloneConfirmPassword = ""
    @State private var isCreatingStandaloneAccount = false
    @State private var localStandaloneNotice: String?
    @State private var localStandaloneError: String?

    @MainActor
    public init() {
        self.remoteAccess = SettingsWindowController.shared.remoteAccess
    }

    init(remoteAccess: RemoteAccessIntegration) {
        self.remoteAccess = remoteAccess
    }

    private var effectiveStandaloneMode: Bool {
        !cloudAccountRegistry.isCloudAccountAvailable || remoteAccess.standaloneMode
    }

    private var hasUnsavedLabelChanges: Bool {
        let trimmed = deviceLabelDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return !remoteAccess.deviceLabel.isEmpty
        }
        return trimmed != remoteAccess.effectiveDeviceLabel
    }

    private func saveDeviceLabel(_ value: String) {
        guard !savingLabel else { return }
        savingLabel = true
        Task {
            let ok = await remoteAccess.setDeviceLabel?(value) ?? false
            savingLabel = false
            if ok {
                deviceLabelDraft = remoteAccess.effectiveDeviceLabel
            }
        }
    }

    private func submitStandaloneAuth() {
        guard !busy else { return }
        localStandaloneError = nil
        localStandaloneNotice = nil
        let trimmedURL = remoteAccess.serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUser = standaloneUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty, !trimmedUser.isEmpty, !standalonePassword.isEmpty else { return }

        if isCreatingStandaloneAccount {
            guard standalonePassword == standaloneConfirmPassword else {
                localStandaloneError = l10n["remote_access_password_mismatch"]
                return
            }
            busy = true
            Task {
                let ok = await remoteAccess.register?(trimmedUser, standalonePassword) ?? false
                busy = false
                if ok {
                    isCreatingStandaloneAccount = false
                    standaloneConfirmPassword = ""
                    localStandaloneNotice = l10n["remote_access_registered"]
                }
            }
        } else {
            busy = true
            Task {
                await remoteAccess.login?(trimmedUser, standalonePassword)
                busy = false
                if remoteAccess.signedIn {
                    standalonePassword = ""
                    standaloneConfirmPassword = ""
                    localStandaloneNotice = nil
                    localStandaloneError = nil
                }
            }
        }
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if remoteAccess.signedIn {
                LabeledContent(l10n["remote_account"], value: remoteAccess.username)
                LabeledContent(l10n["remote_server_url"], value: remoteAccess.serverURL)
                VStack(alignment: .leading, spacing: 4) {
                    LabeledContent(l10n["remote_device_label"]) {
                        HStack(spacing: 6) {
                            TextField(
                                "",
                                text: $deviceLabelDraft,
                                prompt: Text(l10n["remote_device_label_placeholder"])
                            )
                            .labelsHidden()
                            .accessibilityLabel(l10n["remote_device_label"])
                            .textFieldStyle(.roundedBorder)
                            .disabled(savingLabel)
                            .onSubmit {
                                if hasUnsavedLabelChanges {
                                    saveDeviceLabel(deviceLabelDraft)
                                }
                            }
                            if hasUnsavedLabelChanges {
                                Button(l10n["remote_device_label_save"]) {
                                    saveDeviceLabel(deviceLabelDraft)
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                .disabled(savingLabel)
                            } else if !remoteAccess.deviceLabel.isEmpty {
                                Button(l10n["remote_device_label_reset"]) {
                                    saveDeviceLabel("")
                                }
                                .controlSize(.small)
                                .disabled(savingLabel)
                            }
                        }
                    }
                    Text(l10n["remote_device_label_hint"])
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .onAppear {
                    deviceLabelDraft = remoteAccess.effectiveDeviceLabel
                }
                .onChange(of: remoteAccess.effectiveDeviceLabel) { _, updated in
                    deviceLabelDraft = updated
                }
                Toggle(
                    l10n["remote_access_enable"],
                    isOn: Binding(
                        get: { remoteAccess.enabled },
                        set: { remoteAccess.setEnabled?($0) }
                    )
                )
                HStack(spacing: 6) {
                    Circle()
                        .fill(remoteAccess.connected ? Color.green : Color.secondary)
                        .frame(width: 8, height: 8)
                    Text(remoteAccess.connected
                         ? l10n["remote_access_connected"]
                         : l10n["remote_access_disconnected"])
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if remoteAccess.connected || remoteAccess.e2eeKeyFingerprint != nil {
                        RemoteAccessE2EEBadge(fingerprint: remoteAccess.e2eeKeyFingerprint)
                    }
                }
                Text(l10n["remote_access_keep_running"])
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button {
                        SettingsWindowController.shared.show(initialPage: .account)
                    } label: {
                        Label(l10n["account_manage_button"], systemImage: "person.crop.circle")
                    }
                    .buttonStyle(.bordered)
                    .disabled(busy)

                    if !effectiveStandaloneMode,
                       let consoleButton = cloudAccountRegistry.service.makeAccountConsoleButton(
                           forServer: remoteAccess.serverURL,
                           compact: false,
                           language: l10n.effectiveLanguage
                       )
                    {
                        consoleButton
                            .disabled(busy)
                    }

                    Button(l10n["remote_access_logout"], role: .destructive) {
                        busy = true
                        Task {
                            await remoteAccess.logout?()
                            busy = false
                        }
                    }
                    .disabled(busy)
                }
            } else {
                if cloudAccountRegistry.isCloudAccountAvailable {
                    Picker(
                        l10n["remote_connection_mode"],
                        selection: Binding(
                            get: { remoteAccess.standaloneMode },
                            set: { enabled in
                                localStandaloneError = nil
                                localStandaloneNotice = nil
                                isCreatingStandaloneAccount = false
                                remoteAccess.setStandaloneMode?(enabled)
                            }
                        )
                    ) {
                        Text(l10n["remote_mode_cloud"]).tag(false)
                        Text(l10n["remote_mode_standalone"]).tag(true)
                    }
                    .pickerStyle(.segmented)
                    .disabled(busy)
                }

                if effectiveStandaloneMode {
                    Text(l10n["remote_access_standalone_intro"])
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    TextField(
                        l10n["remote_server_url"],
                        text: Binding(
                            get: { remoteAccess.serverURL },
                            set: { remoteAccess.setServerURL?($0) }
                        ),
                        prompt: Text(l10n["remote_server_url_placeholder"])
                    )
                    .textFieldStyle(.roundedBorder)
                    .disabled(busy)
                    .onSubmit {
                        Task { await remoteAccess.refreshServerCapabilities?() }
                    }

                    TextField(
                        l10n["remote_access_username"],
                        text: $standaloneUsername
                    )
                    .textFieldStyle(.roundedBorder)
                    .disabled(busy)

                    SecureField(
                        l10n["remote_access_password"],
                        text: $standalonePassword
                    )
                    .textFieldStyle(.roundedBorder)
                    .disabled(busy)
                    .onSubmit {
                        if !isCreatingStandaloneAccount {
                            submitStandaloneAuth()
                        }
                    }

                    if isCreatingStandaloneAccount {
                        SecureField(
                            l10n["remote_access_confirm_password"],
                            text: $standaloneConfirmPassword
                        )
                        .textFieldStyle(.roundedBorder)
                        .disabled(busy)
                        .onSubmit {
                            submitStandaloneAuth()
                        }
                    }

                    HStack(spacing: 8) {
                        Button {
                            submitStandaloneAuth()
                        } label: {
                            HStack(spacing: 6) {
                                if busy {
                                    ProgressView()
                                        .controlSize(.small)
                                }
                                Text(
                                    isCreatingStandaloneAccount
                                        ? l10n["remote_access_create_account"]
                                        : l10n["remote_access_login"]
                                )
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(
                            busy
                                || remoteAccess.serverURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                || standaloneUsername.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                || standalonePassword.isEmpty
                                || (isCreatingStandaloneAccount && standaloneConfirmPassword.isEmpty)
                        )

                        if isCreatingStandaloneAccount {
                            Button(l10n["remote_access_back_to_login"]) {
                                isCreatingStandaloneAccount = false
                                localStandaloneError = nil
                            }
                            .buttonStyle(.bordered)
                            .disabled(busy)
                        } else if remoteAccess.registrationEnabled {
                            Button(l10n["remote_access_create_account"]) {
                                isCreatingStandaloneAccount = true
                                localStandaloneError = nil
                                localStandaloneNotice = nil
                            }
                            .buttonStyle(.bordered)
                            .disabled(busy)
                        }
                    }

                    if let notice = localStandaloneNotice {
                        Text(notice)
                            .font(.caption)
                            .foregroundStyle(.green)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let localErr = localStandaloneError {
                        Text(localErr)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else if let cloudSignInView = cloudAccountRegistry.service.makeCloudSignInView(
                    context: MacCloudLoginContext(
                        serverURL: remoteAccess.serverURL,
                        deviceName: remoteAccess.effectiveDeviceLabel,
                        language: l10n.effectiveLanguage,
                        completeSignIn: { session in
                            await remoteAccess.completeExternalSignIn?(session)
                        }
                    )
                ) {
                    cloudSignInView
                }
            }

            if let error = remoteAccess.errorMessage {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .task(id: remoteAccess.signedIn) {
            if !remoteAccess.signedIn {
                await remoteAccess.refreshServerCapabilities?()
            }
        }
    }
}

/// Reusable Remote Access settings section embedded inside a SwiftUI `Form`.
public struct RemoteAccessSettingsSection: View {
    @ObservedObject private var l10n = L10n.shared
    private let remoteAccess: RemoteAccessIntegration

    @MainActor
    public init() {
        self.remoteAccess = SettingsWindowController.shared.remoteAccess
    }

    init(remoteAccess: RemoteAccessIntegration) {
        self.remoteAccess = remoteAccess
    }

    public var body: some View {
        Section(l10n["remote_access"]) {
            RemoteAccessSettingsContent(remoteAccess: remoteAccess)
        }
    }
}

private struct AdeckDaemonFallbackPage: View {
    let remoteAccess: RemoteAccessIntegration

    var body: some View {
        Form {
            RemoteAccessSettingsSection(remoteAccess: remoteAccess)
            WeChatChannelSettingsSection()
        }
        .formStyle(.grouped)
    }
}

// MARK: - Account Page

private struct AccountPage: View {
    @ObservedObject private var l10n = L10n.shared
    @ObservedObject private var cloudAccountRegistry = CloudAccountExtensionRegistry.shared
    @ObservedObject var remoteAccess: RemoteAccessIntegration
    @State private var busy = false
    @State private var deviceLabelDraft = ""
    @State private var savingLabel = false
    @State private var confirmLogout = false
    @State private var sessionPendingRevoke: RemoteAccountSession?
    @State private var revokingSessionID: String?
    @State private var showCredentialsSheet = false
    @State private var showUsernameSheet = false

    private var effectiveStandaloneMode: Bool {
        !cloudAccountRegistry.isCloudAccountAvailable || remoteAccess.standaloneMode
    }

    private func makeAccountUICallbacks() -> MacCloudAccountUICallbacks? {
        guard !effectiveStandaloneMode,
              let session = remoteAccess.sessionContextProvider?(l10n.effectiveLanguage)
        else {
            return nil
        }
        return MacCloudAccountUICallbacks(
            session: session,
            onUserUpdated: { username, email, verified in
                remoteAccess.applyExternalProfileUpdate?(username, email, verified)
            },
            onUnauthorized: { code in
                remoteAccess.handleExternalUnauthorized?(code)
            },
            onAttentionChanged: { needsAttention in
                remoteAccess.setAccountAttention?(needsAttention)
            }
        )
    }

    private var hasUnsavedLabelChanges: Bool {
        let trimmed = deviceLabelDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return !remoteAccess.deviceLabel.isEmpty
        }
        return trimmed != remoteAccess.effectiveDeviceLabel
    }

    private var avatarInitials: String {
        let trimmed = remoteAccess.username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "AD" }
        return String(trimmed.prefix(2)).uppercased()
    }

    private var serverHostDisplay: String {
        if let host = URL(string: remoteAccess.serverURL)?.host, !host.isEmpty {
            return host
        }
        return remoteAccess.serverURL
    }

    private func saveDeviceLabel(_ value: String) {
        guard !savingLabel else { return }
        savingLabel = true
        Task {
            let ok = await remoteAccess.setDeviceLabel?(value) ?? false
            savingLabel = false
            if ok {
                deviceLabelDraft = remoteAccess.effectiveDeviceLabel
            }
        }
    }

    private func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func platformIcon(for platform: String) -> String {
        switch platform.lowercased() {
        case "macos": return "desktopcomputer"
        case "ios": return "iphone"
        case "web": return "globe"
        case "linux", "cli", "daemon": return "terminal"
        default: return "laptopcomputer"
        }
    }

    private func platformLabel(for platform: String) -> String {
        switch platform.lowercased() {
        case "macos": return "macOS"
        case "ios": return "iOS"
        case "web": return "Web"
        case "cli": return "CLI"
        case "linux": return "Linux"
        case "daemon": return "Daemon"
        default: return platform
        }
    }

    private func formattedRelativeTime(_ isoString: String) -> String {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]

        guard let date = fractional.date(from: isoString) ?? standard.date(from: isoString) else {
            return isoString
        }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        formatter.locale = Locale(identifier: l10n.effectiveLanguage == "zh" ? "zh_CN" : "en_US")
        return formatter.localizedString(for: date, relativeTo: Date())
    }

    var body: some View {
        Form {
            Section {
                SettingsPageHeaderBanner(
                    title: l10n["account"],
                    subtitle: l10n[cloudAccountRegistry.service.accountSubtitleKey],
                    icon: SettingsPage.account.icon,
                    color: SettingsPage.account.color
                )
            }

            if remoteAccess.signedIn {
                profileSection
                thisMacAndRemoteSection
                securityMethodsSection
                activeSessionsSection
            } else {
                signedOutSection
            }
        }
        .formStyle(.grouped)
        .task(id: remoteAccess.signedIn) {
            if remoteAccess.signedIn {
                deviceLabelDraft = remoteAccess.effectiveDeviceLabel
                await remoteAccess.refreshServerCapabilities?()
                await remoteAccess.refreshAccountDetails?()
            } else {
                await remoteAccess.refreshServerCapabilities?()
            }
        }
        .onChange(of: remoteAccess.effectiveDeviceLabel) { _, updated in
            deviceLabelDraft = updated
        }
        .confirmationDialog(
            l10n["account_logout_confirm_title"],
            isPresented: $confirmLogout,
            titleVisibility: .visible
        ) {
            Button(l10n["remote_access_logout"], role: .destructive) {
                busy = true
                Task {
                    await remoteAccess.logout?()
                    busy = false
                }
            }
            Button(l10n["remote_access_cancel"], role: .cancel) {}
        } message: {
            Text(l10n[cloudAccountRegistry.service.logoutConfirmMessageKey])
        }
        .confirmationDialog(
            l10n["account_sessions_revoke_confirm_title"],
            isPresented: Binding(
                get: { sessionPendingRevoke != nil },
                set: { if !$0 { sessionPendingRevoke = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let session = sessionPendingRevoke {
                Button(l10n["account_sessions_revoke"], role: .destructive) {
                    sessionPendingRevoke = nil
                    revokingSessionID = session.id
                    Task {
                        _ = await remoteAccess.revokeSession?(session.id)
                        revokingSessionID = nil
                    }
                }
            }
            Button(l10n["remote_access_cancel"], role: .cancel) {
                sessionPendingRevoke = nil
            }
        } message: {
            Text(l10n["account_sessions_revoke_confirm_message"])
        }
        .sheet(isPresented: $showCredentialsSheet) {
            AccountCredentialsSheet(remoteAccess: remoteAccess)
        }
        .sheet(isPresented: $showUsernameSheet) {
            if let callbacks = makeAccountUICallbacks(),
               let sheet = cloudAccountRegistry.service.makeAccountUsernameEditSheet(callbacks: callbacks)
            {
                sheet
            }
        }
    }

    private var signedOutSection: some View {
        Section(l10n["account_sign_in_section"]) {
            RemoteAccessSettingsContent(remoteAccess: remoteAccess)
        }
    }

    private var profileSection: some View {
        Section(l10n["account_profile_section"]) {
            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(AdeckHighlight.solidFill.gradient)
                        .frame(width: 40, height: 40)
                    Text(avatarInitials)
                        .font(.system(size: 14, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("@\(remoteAccess.username)")
                            .font(.system(size: 14, weight: .semibold))
                            .textSelection(.enabled)
                        Button(l10n["account_username_edit_action"]) {
                            if !effectiveStandaloneMode && cloudAccountRegistry.isCloudAccountAvailable {
                                showUsernameSheet = true
                            } else {
                                showCredentialsSheet = true
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                    HStack(spacing: 6) {
                        if let email = remoteAccess.email, !email.isEmpty {
                            Text(email)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                            Text("·")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                        Text(serverHostDisplay)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        if effectiveStandaloneMode {
                            Text(l10n["remote_access_standalone_badge"])
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(AdeckHighlight.foreground)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(AdeckHighlight.softFill))
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 2)
            .contextMenu {
                if effectiveStandaloneMode {
                    Button(remoteAccess.hasPassword
                           ? l10n["account_credentials_edit_title"]
                           : l10n["account_credentials_setup_title"]) {
                        showCredentialsSheet = true
                    }
                } else if cloudAccountRegistry.isCloudAccountAvailable {
                    Button(l10n["account_username_edit_title"]) {
                        showUsernameSheet = true
                    }
                }
                Divider()
                Button(l10n["account_copy_username"]) {
                    copyToPasteboard(remoteAccess.username)
                }
                if !remoteAccess.serverURL.isEmpty {
                    Button(l10n["account_copy_server"]) {
                        copyToPasteboard(remoteAccess.serverURL)
                    }
                }
                if !effectiveStandaloneMode,
                   cloudAccountRegistry.service.isCloudServer(remoteAccess.serverURL)
                {
                    Divider()
                    Button(l10n["remote_access_open_vault"]) {
                        cloudAccountRegistry.service.openCloudConsole(forServer: remoteAccess.serverURL)
                    }
                }
            }

            if let callbacks = makeAccountUICallbacks(),
               let banner = cloudAccountRegistry.service.makeAccountAttentionBanner(callbacks: callbacks)
            {
                banner
            }

            HStack(spacing: 8) {
                if !effectiveStandaloneMode,
                   let consoleButton = cloudAccountRegistry.service.makeAccountConsoleButton(
                       forServer: remoteAccess.serverURL,
                       compact: false,
                       language: l10n.effectiveLanguage
                   )
                {
                    consoleButton
                        .disabled(busy)
                }

                Spacer(minLength: 0)

                Button(l10n["remote_access_logout"], role: .destructive) {
                    confirmLogout = true
                }
                .disabled(busy)
            }

            if let error = remoteAccess.errorMessage, !error.isEmpty {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var thisMacAndRemoteSection: some View {
        Section(l10n["account_this_mac_section"]) {
            VStack(alignment: .leading, spacing: 4) {
                LabeledContent(l10n["remote_device_label"]) {
                    HStack(spacing: 6) {
                        TextField(
                            "",
                            text: $deviceLabelDraft,
                            prompt: Text(l10n["remote_device_label_placeholder"])
                        )
                        .labelsHidden()
                        .accessibilityLabel(l10n["remote_device_label"])
                        .textFieldStyle(.roundedBorder)
                        .disabled(savingLabel)
                        .onSubmit {
                            if hasUnsavedLabelChanges {
                                saveDeviceLabel(deviceLabelDraft)
                            }
                        }
                        if hasUnsavedLabelChanges {
                            Button(l10n["remote_device_label_save"]) {
                                saveDeviceLabel(deviceLabelDraft)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(savingLabel)
                        } else if !remoteAccess.deviceLabel.isEmpty {
                            Button(l10n["remote_device_label_reset"]) {
                                saveDeviceLabel("")
                            }
                            .controlSize(.small)
                            .disabled(savingLabel)
                        }
                    }
                }
                Text(l10n["remote_device_label_hint"])
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Toggle(
                l10n["remote_access_enable"],
                isOn: Binding(
                    get: { remoteAccess.enabled },
                    set: { remoteAccess.setEnabled?($0) }
                )
            )

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(remoteAccess.connected ? Color.green : Color.secondary)
                        .frame(width: 8, height: 8)
                    Text(remoteAccess.connected
                         ? l10n["remote_access_connected"]
                         : l10n["remote_access_disconnected"])
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if remoteAccess.connected || remoteAccess.e2eeKeyFingerprint != nil {
                        RemoteAccessE2EEBadge(fingerprint: remoteAccess.e2eeKeyFingerprint)
                    }
                }
                Text(l10n["remote_access_keep_running"])
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private var securityMethodsSection: some View {
        if let callbacks = makeAccountUICallbacks(),
           let cloudSecuritySection = cloudAccountRegistry.service.makeAccountSecuritySection(
               callbacks: callbacks
           )
        {
            cloudSecuritySection
        } else {
            Section(l10n["account_linked_methods"]) {
                if let detailsError = remoteAccess.accountDetailsError, !detailsError.isEmpty {
                    Text(detailsError)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 10) {
                    Image(systemName: "key.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(l10n["account_password_login"])
                            .font(.callout.weight(.medium))
                        if !remoteAccess.username.isEmpty {
                            Text("@\(remoteAccess.username)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                    Text(remoteAccess.hasPassword
                         ? l10n["account_password_set"]
                         : l10n["account_password_not_set"])
                        .font(.caption.weight(.medium))
                        .foregroundStyle(remoteAccess.hasPassword ? .green : .secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(
                            Capsule(style: .continuous)
                                .fill((remoteAccess.hasPassword ? Color.green : Color.secondary).opacity(0.12))
                        )
                    Button(remoteAccess.hasPassword
                           ? l10n["account_password_edit_action"]
                           : l10n["account_password_setup_action"]) {
                        showCredentialsSheet = true
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    showCredentialsSheet = true
                }
                .contextMenu {
                    Button(remoteAccess.hasPassword
                           ? l10n["account_credentials_edit_title"]
                           : l10n["account_credentials_setup_title"]) {
                        showCredentialsSheet = true
                    }
                    if !remoteAccess.username.isEmpty {
                        Button(l10n["account_copy_username"]) {
                            copyToPasteboard(remoteAccess.username)
                        }
                    }
                }
            }
        }
    }

    private var activeSessionsSection: some View {
        Section {
            if let detailsError = remoteAccess.accountDetailsError, !detailsError.isEmpty {
                Text(detailsError)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if remoteAccess.isLoadingAccountDetails && remoteAccess.activeSessions.isEmpty {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(l10n["account_loading_details"])
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if remoteAccess.activeSessions.isEmpty {
                Text(l10n["account_sessions_empty"])
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(remoteAccess.activeSessions) { session in
                    HStack(spacing: 10) {
                        Image(systemName: platformIcon(for: session.platform))
                            .font(.system(size: 15))
                            .foregroundStyle(session.isCurrent ? AdeckHighlight.foreground : Color.secondary)
                            .frame(width: 22)

                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(session.deviceName)
                                    .font(.callout.weight(.medium))
                                    .lineLimit(1)
                                Text(platformLabel(for: session.platform))
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1)
                                    .background(
                                        Capsule(style: .continuous)
                                            .fill(Color.secondary.opacity(0.12))
                                    )
                                if session.isCurrent {
                                    Text(l10n["account_sessions_this_device"])
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.green)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 1)
                                        .background(
                                            Capsule(style: .continuous)
                                                .fill(Color.green.opacity(0.14))
                                        )
                                }
                            }
                            Text("\(l10n["account_last_active"]) · \(formattedRelativeTime(session.lastSeen))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        Spacer(minLength: 0)

                        if !session.isCurrent {
                            if revokingSessionID == session.id {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Button(l10n["account_sessions_revoke"], role: .destructive) {
                                    sessionPendingRevoke = session
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .disabled(revokingSessionID != nil)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        } header: {
            HStack {
                Text(l10n["account_sessions_title"])
                Spacer()
                Button {
                    Task { await remoteAccess.refreshAccountDetails?() }
                } label: {
                    if remoteAccess.isLoadingAccountDetails {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Label(l10n["account_refresh"], systemImage: "arrow.clockwise")
                            .labelStyle(.iconOnly)
                    }
                }
                .buttonStyle(.borderless)
                .help(l10n["account_refresh"])
                .disabled(remoteAccess.isLoadingAccountDetails)
            }
        }
    }
}

// MARK: - Account Credentials Sheet (Standalone)

private struct AccountCredentialsSheet: View {
    private enum UsernameCheckState: Equatable {
        case idle
        case checking
        case available(isCurrent: Bool)
        case taken
        case invalid
    }

    private enum Field: Hashable {
        case username
        case currentPassword
        case newPassword
        case confirmPassword
    }

    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var l10n = L10n.shared
    @ObservedObject var remoteAccess: RemoteAccessIntegration

    @State private var usernameDraft = ""
    @State private var currentPassword = ""
    @State private var newPassword = ""
    @State private var confirmPassword = ""
    @State private var checkState: UsernameCheckState = .idle
    @State private var checkTask: Task<Void, Never>?
    @State private var submitting = false
    @State private var errorMessage: String?
    @FocusState private var focusedField: Field?

    private var hasExistingPassword: Bool { remoteAccess.hasPassword }

    private var normalizedUsername: String {
        usernameDraft.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var normalizedCurrentUsername: String {
        remoteAccess.username.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var usernameChanged: Bool {
        normalizedUsername != normalizedCurrentUsername
    }

    private var isUsernameFormatValid: Bool {
        Self.isValidUsernameFormat(normalizedUsername)
    }

    private var wantsPasswordUpdate: Bool {
        !hasExistingPassword || !newPassword.isEmpty
    }

    private var isPasswordValid: Bool {
        !wantsPasswordUpdate || (newPassword.count >= 8 && newPassword.count <= 256)
    }

    private var isConfirmValid: Bool {
        !wantsPasswordUpdate || newPassword == confirmPassword
    }

    private var isCurrentPasswordValid: Bool {
        !hasExistingPassword || !wantsPasswordUpdate || !currentPassword.isEmpty
    }

    private var hasAnyChange: Bool {
        !hasExistingPassword || usernameChanged || !newPassword.isEmpty
    }

    private var canSave: Bool {
        guard !submitting, hasAnyChange, isUsernameFormatValid, isPasswordValid, isConfirmValid, isCurrentPasswordValid else {
            return false
        }
        switch checkState {
        case .checking, .taken, .invalid:
            return false
        case .idle, .available:
            return true
        }
    }

    private static func isValidUsernameFormat(_ value: String) -> Bool {
        guard value.count >= 3, value.count <= 64 else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (v >= 97 && v <= 122) || (v >= 48 && v <= 57) || v == 95 || v == 46 || v == 45
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(hasExistingPassword
                     ? l10n["account_credentials_edit_title"]
                     : l10n["account_credentials_setup_title"])
                    .font(.headline)
                Text(hasExistingPassword
                     ? l10n["account_credentials_edit_desc"]
                     : l10n["account_credentials_setup_desc"])
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let errorMessage, !errorMessage.isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.red.opacity(0.1))
                )
            }

            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(l10n["account_credentials_username"])
                        .font(.caption.weight(.medium))
                    HStack(spacing: 4) {
                        Text("@")
                            .font(.callout.monospaced())
                            .foregroundStyle(.secondary)
                        TextField(
                            l10n["account_credentials_username"],
                            text: $usernameDraft
                        )
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .font(.callout.monospaced())
                        .focused($focusedField, equals: .username)
                        .disabled(submitting)
                    }
                    usernameAvailabilityRow
                }

                if hasExistingPassword {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(l10n["account_credentials_current_password"])
                            .font(.caption.weight(.medium))
                        SecureField(
                            l10n["account_credentials_current_password"],
                            text: $currentPassword
                        )
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .focused($focusedField, equals: .currentPassword)
                        .disabled(submitting)
                    }
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text(hasExistingPassword
                         ? l10n["account_credentials_new_password"]
                         : l10n["account_credentials_password"])
                        .font(.caption.weight(.medium))
                    SecureField(
                        hasExistingPassword
                            ? l10n["account_credentials_new_password"]
                            : l10n["account_credentials_password"],
                        text: $newPassword
                    )
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .focused($focusedField, equals: .newPassword)
                    .disabled(submitting)
                    Text(l10n["account_credentials_password_hint"])
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                if wantsPasswordUpdate {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(l10n["account_credentials_confirm_password"])
                            .font(.caption.weight(.medium))
                        SecureField(
                            l10n["account_credentials_confirm_password"],
                            text: $confirmPassword
                        )
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .focused($focusedField, equals: .confirmPassword)
                        .disabled(submitting)
                        .onSubmit {
                            if canSave { save() }
                        }
                        if !confirmPassword.isEmpty && !isConfirmValid {
                            Text(l10n["account_credentials_password_mismatch"])
                                .font(.caption2)
                                .foregroundStyle(.red)
                        }
                    }
                }
            }

            Divider()

            HStack {
                Spacer()
                Button(l10n["remote_access_cancel"]) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                .disabled(submitting)

                Button {
                    save()
                } label: {
                    if submitting {
                        ProgressView()
                            .controlSize(.small)
                            .frame(minWidth: 44)
                    } else {
                        Text(l10n["account_credentials_save"])
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(AdeckHighlight.solidFill)
                .keyboardShortcut(.defaultAction)
                .disabled(!canSave)
            }
        }
        .padding(20)
        .frame(width: 420)
        .onAppear {
            usernameDraft = remoteAccess.username
            checkState = isUsernameFormatValid ? .available(isCurrent: true) : .invalid
            DispatchQueue.main.async {
                focusedField = .username
            }
        }
        .onDisappear {
            checkTask?.cancel()
        }
        .onChange(of: usernameDraft) { _, _ in
            errorMessage = nil
            scheduleUsernameCheck()
        }
        .onChange(of: currentPassword) { _, _ in errorMessage = nil }
        .onChange(of: newPassword) { _, _ in errorMessage = nil }
        .onChange(of: confirmPassword) { _, _ in errorMessage = nil }
    }

    @ViewBuilder
    private var usernameAvailabilityRow: some View {
        switch checkState {
        case .checking:
            HStack(spacing: 5) {
                ProgressView()
                    .controlSize(.mini)
                Text(l10n["account_credentials_username_checking"])
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        case .available(let isCurrent):
            HStack(spacing: 4) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.caption2)
                    .foregroundStyle(.green)
                Text(isCurrent
                     ? l10n["account_credentials_username_current"]
                     : l10n["account_credentials_username_available"])
                    .font(.caption2)
                    .foregroundStyle(.green)
            }
        case .taken:
            HStack(spacing: 4) {
                Image(systemName: "xmark.circle.fill")
                    .font(.caption2)
                    .foregroundStyle(.red)
                Text(l10n["account_credentials_username_taken"])
                    .font(.caption2)
                    .foregroundStyle(.red)
            }
        case .invalid:
            Text(l10n["account_credentials_username_hint"])
                .font(.caption2)
                .foregroundStyle(.orange)
        case .idle:
            Text(l10n["account_credentials_username_hint"])
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private func scheduleUsernameCheck() {
        checkTask?.cancel()
        let candidate = normalizedUsername
        guard Self.isValidUsernameFormat(candidate) else {
            checkState = .invalid
            return
        }
        if candidate == normalizedCurrentUsername {
            checkState = .available(isCurrent: true)
            return
        }
        checkState = .checking
        checkTask = Task {
            try? await Task.sleep(for: .milliseconds(280))
            guard !Task.isCancelled else { return }
            let result = await remoteAccess.checkUsernameAvailability?(candidate)
            guard !Task.isCancelled else { return }
            guard normalizedUsername == candidate else { return }
            guard let result else {
                checkState = .idle
                return
            }
            if !result.valid {
                checkState = .invalid
            } else if result.available {
                checkState = .available(isCurrent: result.isCurrent)
            } else {
                checkState = .taken
            }
        }
    }

    private func save() {
        guard canSave else { return }
        submitting = true
        errorMessage = nil
        let targetUsername = normalizedUsername
        let curPW = hasExistingPassword && wantsPasswordUpdate ? currentPassword : nil
        let nextPW = wantsPasswordUpdate ? newPassword : nil
        Task {
            let err = await remoteAccess.updateAccountCredentials?(targetUsername, curPW, nextPW)
            submitting = false
            if let err, !err.isEmpty {
                errorMessage = err
            } else {
                dismiss()
            }
        }
    }
}

// MARK: - App Logo

struct AppLogoView: View {
    var size: CGFloat = 100
    var showBackground: Bool = true

    var body: some View {
        Image(nsImage: NSApplication.shared.applicationIconImage)
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fit)
            .frame(width: size, height: size)
            .shadow(color: .black.opacity(showBackground ? 0.18 : 0), radius: size * 0.12, y: size * 0.04)
    }
}

// MARK: - Key Recorder Button

/// Lightweight shortcut recorder button backed by an `NSButton` with a local
/// key-down monitor active only while recording.
private struct KeyRecorderButton: NSViewRepresentable {
    @Binding var keyCode: Int
    @Binding var modifiers: Int
    @Binding var recording: Bool
    let placeholder: String

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(title: "", target: context.coordinator, action: #selector(Coordinator.click(_:)))
        button.bezelStyle = .rounded
        return button
    }

    func updateNSView(_ nsView: NSButton, context: Context) {
        if recording {
            nsView.title = "…"
            context.coordinator.startMonitoring()
        } else {
            nsView.title = displayString()
            context.coordinator.stopMonitoring()
        }
    }

    func displayString() -> String {
        // Mirrors ALHotkey.displayString constants because AdeckHUD does not
        // depend directly on the host app target.
        let cmdKey = 256, optionKey = 2048, controlKey = 4096, shiftKey = 512
        var out = ""
        if modifiers & controlKey != 0 { out += "⌃" }
        if modifiers & optionKey != 0 { out += "⌥" }
        if modifiers & shiftKey != 0 { out += "⇧" }
        if modifiers & cmdKey != 0 { out += "⌘" }
        out += keyLabel(keyCode)
        return out.isEmpty ? placeholder : out
    }

    private func keyLabel(_ code: Int) -> String {
        let table: [Int: String] = [
            0: "A", 11: "B", 8: "C", 2: "D", 14: "E", 3: "F", 5: "G", 4: "H",
            34: "I", 38: "J", 40: "K", 37: "L", 46: "M", 45: "N", 31: "O", 35: "P",
            12: "Q", 15: "R", 1: "S", 17: "T", 32: "U", 9: "V", 13: "W", 7: "X",
            16: "Y", 6: "Z", 29: "0", 18: "1", 19: "2", 20: "3", 21: "4", 23: "5",
            22: "6", 26: "7", 28: "8", 25: "9",
            49: "Space", 36: "↵", 48: "⇥", 51: "⌫", 53: "⎋",
            123: "←", 124: "→", 126: "↑", 125: "↓",
            122: "F1", 120: "F2", 99: "F3", 118: "F4",
            96: "F5", 97: "F6", 98: "F7", 100: "F8",
            101: "F9", 109: "F10", 103: "F11", 111: "F12",
        ]
        return table[code] ?? "keyCode \(code)"
    }

    final class Coordinator: NSObject {
        var parent: KeyRecorderButton
        private var monitor: Any?
        init(_ parent: KeyRecorderButton) { self.parent = parent }

        @objc func click(_ sender: NSButton) {
            parent.recording.toggle()
        }

        func startMonitoring() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
                guard let self, self.parent.recording else { return event }
                if event.type == .keyDown {
                    let cmdKey = 256, optionKey = 2048, controlKey = 4096, shiftKey = 512
                    var m = 0
                    let f = event.modifierFlags
                    if f.contains(.command) { m |= cmdKey }
                    if f.contains(.option) { m |= optionKey }
                    if f.contains(.control) { m |= controlKey }
                    if f.contains(.shift) { m |= shiftKey }
                    // Ignore bare keys without a modifier; Carbon RegisterEventHotKey requires at least one.
                    if m == 0 { return nil }
                    self.parent.keyCode = Int(event.keyCode)
                    self.parent.modifiers = m
                    self.parent.recording = false
                    return nil
                }
                return event
            }
        }

        func stopMonitoring() {
            if let m = monitor {
                NSEvent.removeMonitor(m)
                monitor = nil
            }
        }
    }
}

/// Interactive E2EE badge that opens a plain-language explanation popover when clicked,
/// with optional one-click copy of this Mac's safety code.
private struct RemoteAccessE2EEBadge: View {
    let fingerprint: String?
    @ObservedObject private var l10n = L10n.shared
    @State private var showingInfo = false
    @State private var isHovered = false
    @State private var pushedCursor = false
    @State private var copiedFingerprint = false
    @State private var copyResetTask: Task<Void, Never>?

    private var trimmedFingerprint: String? {
        guard let fingerprint else { return nil }
        let trimmed = fingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    var body: some View {
        Button {
            showingInfo.toggle()
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 9, weight: .semibold))
                Text(l10n["remote_access_e2ee_badge"])
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
            }
            .foregroundStyle(Color.green)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.green.opacity(isHovered ? 0.22 : 0.14))
            .overlay(
                Capsule()
                    .strokeBorder(Color.green.opacity(isHovered ? 0.45 : 0.22), lineWidth: 0.75)
            )
            .clipShape(Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(l10n["remote_access_e2ee_tooltip"])
        .accessibilityLabel(Text(l10n["remote_access_e2ee_popover_title"]))
        .onHover { hovering in
            isHovered = hovering
            if hovering && !pushedCursor {
                NSCursor.pointingHand.push()
                pushedCursor = true
            } else if !hovering && pushedCursor {
                NSCursor.pop()
                pushedCursor = false
            }
        }
        .onDisappear {
            copyResetTask?.cancel()
            copyResetTask = nil
            if pushedCursor {
                NSCursor.pop()
                pushedCursor = false
            }
        }
        .contextMenu {
            Button {
                showingInfo = true
            } label: {
                Label(l10n["remote_access_e2ee_learn_more"], systemImage: "lock.shield")
            }
            if let fp = trimmedFingerprint {
                Button {
                    copyFingerprint(fp)
                } label: {
                    Label(l10n["remote_access_e2ee_copy_fingerprint"], systemImage: "doc.on.doc")
                }
            }
        }
        .popover(isPresented: $showingInfo, arrowEdge: .bottom) {
            popoverContent
        }
    }

    private var popoverContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color.green)
                Text(l10n["remote_access_e2ee_popover_title"])
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)
            }

            Text(l10n["remote_access_e2ee_popover_body"])
                .font(.system(size: 12))
                .foregroundStyle(.primary.opacity(0.9))
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 6) {
                bulletRow(l10n["remote_access_e2ee_point_server"])
                bulletRow(l10n["remote_access_e2ee_point_route"])
            }

            if let fp = trimmedFingerprint {
                Divider()
                VStack(alignment: .leading, spacing: 4) {
                    Text(l10n["remote_access_e2ee_fingerprint_title"])
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text(l10n["remote_access_e2ee_fingerprint_hint"])
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        Text(fp)
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 4)
                        Button {
                            copyFingerprint(fp)
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: copiedFingerprint ? "checkmark" : "doc.on.doc")
                                    .font(.system(size: 10, weight: .semibold))
                                Text(copiedFingerprint ? l10n["remote_access_e2ee_copied"] : l10n["remote_access_e2ee_copy_fingerprint"])
                                    .font(.system(size: 10.5, weight: .medium))
                            }
                            .foregroundStyle(copiedFingerprint ? Color.green : Color.accentColor)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(Color.primary.opacity(0.05))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
            }
        }
        .padding(14)
        .frame(width: 310)
    }

    private func bulletRow(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 11))
                .foregroundStyle(Color.green)
                .padding(.top, 2)
            Text(text)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func copyFingerprint(_ fp: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(fp, forType: .string)
        copiedFingerprint = true
        copyResetTask?.cancel()
        copyResetTask = Task {
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            copiedFingerprint = false
        }
    }
}
