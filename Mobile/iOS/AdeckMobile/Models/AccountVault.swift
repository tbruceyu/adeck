import AdeckMobileCloudBridge
import CryptoKit
import Foundation
import SwiftUI

enum RemoteServerDefaults {
    static func migrated(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func normalized(_ raw: String) -> String {
        let migratedValue = migrated(raw)
        guard var components = URLComponents(string: migratedValue) else {
            return migratedValue.lowercased()
        }
        components.scheme = components.scheme?.lowercased()
        components.host = components.host?.lowercased()
        while components.path.count > 1 && components.path.hasSuffix("/") {
            components.path.removeLast()
        }
        if components.path == "/" {
            components.path = ""
        }
        return components.string ?? migratedValue.lowercased()
    }
}

struct StoredAccount: Codable, Identifiable, Equatable, Sendable {
    let server: String
    let login: RemoteLogin

    /// Stable isolation key spanning both server endpoint and user ID.
    var id: String {
        Self.makeID(server: server, userID: login.user.id)
    }

    var displayName: String {
        let username = login.user.username
        guard !username.isEmpty else { return "" }
        return username.prefix(1).uppercased() + username.dropFirst()
    }

    var initials: String {
        let trimmed = login.user.username.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)
        guard let first = trimmed.first else { return "?" }
        return String(first).uppercased()
    }

    var serverHostDisplay: String {
        let stripped = server
            .replacingOccurrences(of: "https://", with: "")
            .replacingOccurrences(of: "http://", with: "")
        return stripped.hasSuffix("/") ? String(stripped.dropLast()) : stripped
    }

    /// Deterministic accent color so simultaneously signed-in accounts are visually distinct.
    var avatarColor: Color {
        let palette: [UInt] = [
            0x298FB3, // Adeck sky-cyan
            0x109E6B, // Emerald
            0x7C5CE0, // Violet
            0xD97724, // Amber
            0xC94C84, // Rose
            0x268C9B, // Deep cyan
        ]
        let digest = SHA256.hash(data: Data(id.utf8))
        let byte = Array(digest).first ?? 0
        return Color(hex: palette[Int(byte) % palette.count])
    }

    init(server: String, login: RemoteLogin) {
        self.server = RemoteServerDefaults.normalized(server)
        self.login = login
    }

    static func makeID(server: String, userID: String) -> String {
        RemoteServerDefaults.normalized(server) + "\u{1f}" + userID
    }
}

struct AccountVault: Codable, Equatable, Sendable {
    var version: Int = 1
    var activeAccountID: String?
    var accounts: [StoredAccount] = []

    var activeAccount: StoredAccount? {
        if let activeAccountID, let match = accounts.first(where: { $0.id == activeAccountID }) {
            return match
        }
        return accounts.first
    }

    func account(id: String) -> StoredAccount? {
        accounts.first { $0.id == id }
    }

    /// Inserts or replaces an account (by normalized server + user ID), activates it,
    /// and returns any superseded entry whose remote session can be revoked best-effort.
    @discardableResult
    mutating func upsertAndActivate(_ account: StoredAccount) -> StoredAccount? {
        let superseded: StoredAccount?
        if let index = accounts.firstIndex(where: { $0.id == account.id }) {
            superseded = accounts[index]
            accounts[index] = account
        } else {
            superseded = nil
            accounts.append(account)
        }
        activeAccountID = account.id
        return superseded
    }

    /// Activates an existing account by ID. Returns true when found.
    @discardableResult
    mutating func activate(accountID: String) -> Bool {
        guard accounts.contains(where: { $0.id == accountID }) else { return false }
        activeAccountID = accountID
        return true
    }

    /// Removes an account by ID and falls back to the next remaining account if it was active.
    @discardableResult
    mutating func remove(accountID: String) -> StoredAccount? {
        guard let index = accounts.firstIndex(where: { $0.id == accountID }) else { return nil }
        let removed = accounts.remove(at: index)
        if activeAccountID == accountID {
            activeAccountID = accounts.first?.id
        }
        return removed
    }

    /// Normalizes all stored server URLs, deduplicates identical account IDs, and repairs activeAccountID.
    mutating func normalized() -> Bool {
        var changed = false
        var deduplicated: [StoredAccount] = []
        var seen: Set<String> = []
        for entry in accounts {
            let normalizedAccount = StoredAccount(server: entry.server, login: entry.login)
            if normalizedAccount.server != entry.server { changed = true }
            if seen.insert(normalizedAccount.id).inserted {
                deduplicated.append(normalizedAccount)
            } else {
                changed = true
            }
        }
        if deduplicated != accounts {
            accounts = deduplicated
            changed = true
        }
        let repairedActiveID: String?
        if let activeAccountID, accounts.contains(where: { $0.id == activeAccountID }) {
            repairedActiveID = activeAccountID
        } else {
            repairedActiveID = accounts.first?.id
        }
        if repairedActiveID != activeAccountID {
            activeAccountID = repairedActiveID
            changed = true
        }
        return changed
    }
}

struct AccountVaultLoadResult: Equatable, Sendable {
    let vault: AccountVault
    let migratedFromLegacy: Bool
}

protocol AccountVaultStorage: Sendable {
    func load() -> AccountVaultLoadResult
    func save(_ vault: AccountVault) throws
}

struct KeychainAccountVaultStorage: AccountVaultStorage {
    private struct LegacyCredential: Codable {
        let server: String
        let login: RemoteLogin
    }

    func load() -> AccountVaultLoadResult {
        if let data = RemoteKeychain.read(account: RemoteKeychain.accountsVaultAccount),
           var vault = try? JSONDecoder().decode(AccountVault.self, from: data) {
            if vault.normalized() {
                try? save(vault)
            }
            return AccountVaultLoadResult(vault: vault, migratedFromLegacy: false)
        }

        // Transparently migrate a legacy single-account Keychain entry into the multi-account vault.
        if let legacyData = RemoteKeychain.read(account: RemoteKeychain.legacyLoginAccount),
           let legacy = try? JSONDecoder().decode(LegacyCredential.self, from: legacyData),
           let url = try? RemoteAPI.serverURL(RemoteServerDefaults.migrated(legacy.server)) {
            let account = StoredAccount(server: url.absoluteString, login: legacy.login)
            let vault = AccountVault(version: 1, activeAccountID: account.id, accounts: [account])
            try? save(vault)
            return AccountVaultLoadResult(vault: vault, migratedFromLegacy: true)
        }

        return AccountVaultLoadResult(vault: AccountVault(), migratedFromLegacy: false)
    }

    func save(_ vault: AccountVault) throws {
        if vault.accounts.isEmpty {
            try RemoteKeychain.save(nil, account: RemoteKeychain.accountsVaultAccount)
            try RemoteKeychain.save(nil, account: RemoteKeychain.legacyLoginAccount)
            return
        }
        let encoded = try JSONEncoder().encode(vault)
        try RemoteKeychain.save(encoded, account: RemoteKeychain.accountsVaultAccount)
        // Ensure legacy single-account item does not linger after migration.
        try? RemoteKeychain.save(nil, account: RemoteKeychain.legacyLoginAccount)
    }
}

struct AccountPreferences: Equatable, Sendable {
    var mode: String = "auto"
    var terminalFontScale: Double = TerminalFontScale.defaultScale
    var terminalFontChoice: TerminalFontChoice = .system
    var terminalInputMode: TerminalInputMode = .live
    var terminalCommandBarAutocorrect: Bool = false
    var terminalResizePolicy: TerminalResizePolicy = .preserveDesktop
    var selectedDeviceID: String? = nil
}

/// Persists preferences in strictly isolated per-account UserDefaults namespaces.
@MainActor
final class AccountPreferencesStore {
    private static let legacyModePrefix = "remote.mode."
    private static let legacyFontScaleKey = "terminal.fontScale"
    private static let legacyInputModeKey = "terminal.inputMode"
    private static let legacyAutocorrectKey = "terminal.commandBarAutocorrect"
    private static let legacyResizePolicyKey = "terminal.resizePolicy"
    private static let legacyServerKey = "remote.server"
    private static let legacyMigrationFlagKey = "account.legacyPrefsMigrated"

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func lastUsedServer() -> String {
        let saved = defaults.string(forKey: Self.legacyServerKey)
        return saved.map(RemoteServerDefaults.migrated)
            ?? MobileCloudAccountRegistry.shared.service.defaultCloudServerURL
            ?? ""
    }

    func saveLastUsedServer(_ server: String) {
        defaults.set(RemoteServerDefaults.normalized(server), forKey: Self.legacyServerKey)
    }

    func load(for account: StoredAccount, allowLegacyMigration: Bool) -> AccountPreferences {
        let prefix = Self.namespacePrefix(for: account.id)
        let initializedKey = prefix + "initialized"

        if !defaults.bool(forKey: initializedKey) {
            if allowLegacyMigration && !defaults.bool(forKey: Self.legacyMigrationFlagKey) {
                let migrated = loadLegacyPreferences(userID: account.login.user.id)
                save(migrated, for: account.id)
                defaults.set(true, forKey: Self.legacyMigrationFlagKey)
                return migrated
            }
            let fresh = AccountPreferences()
            save(fresh, for: account.id)
            return fresh
        }

        let mode = defaults.string(forKey: prefix + "mode") ?? "auto"
        let storedScale = defaults.double(forKey: prefix + "terminal.fontScale")
        let fontScale = storedScale > 0
            ? TerminalFontScale.snapped(storedScale)
            : TerminalFontScale.defaultScale
        let fontChoice = TerminalFontChoice(
            rawValue: defaults.string(forKey: prefix + "terminal.fontChoice") ?? ""
        ) ?? .system
        let inputMode = TerminalInputMode(
            rawValue: defaults.string(forKey: prefix + "terminal.inputMode") ?? ""
        ) ?? .live
        let autocorrect = defaults.bool(forKey: prefix + "terminal.commandBarAutocorrect")
        let resizePolicy = TerminalResizePolicy(
            rawValue: defaults.string(forKey: prefix + "terminal.resizePolicy") ?? ""
        ) ?? .preserveDesktop
        let selectedDeviceID = defaults.string(forKey: prefix + "selectedDeviceID")

        return AccountPreferences(
            mode: mode,
            terminalFontScale: fontScale,
            terminalFontChoice: fontChoice,
            terminalInputMode: inputMode,
            terminalCommandBarAutocorrect: autocorrect,
            terminalResizePolicy: resizePolicy,
            selectedDeviceID: selectedDeviceID
        )
    }

    func save(_ prefs: AccountPreferences, for accountID: String) {
        let prefix = Self.namespacePrefix(for: accountID)
        defaults.set(true, forKey: prefix + "initialized")
        defaults.set(prefs.mode, forKey: prefix + "mode")
        defaults.set(TerminalFontScale.snapped(prefs.terminalFontScale), forKey: prefix + "terminal.fontScale")
        defaults.set(prefs.terminalFontChoice.rawValue, forKey: prefix + "terminal.fontChoice")
        defaults.set(prefs.terminalInputMode.rawValue, forKey: prefix + "terminal.inputMode")
        defaults.set(prefs.terminalCommandBarAutocorrect, forKey: prefix + "terminal.commandBarAutocorrect")
        defaults.set(prefs.terminalResizePolicy.rawValue, forKey: prefix + "terminal.resizePolicy")
        if let selectedDeviceID = prefs.selectedDeviceID {
            defaults.set(selectedDeviceID, forKey: prefix + "selectedDeviceID")
        } else {
            defaults.removeObject(forKey: prefix + "selectedDeviceID")
        }
    }

    func removeAll(for accountID: String) {
        let prefix = Self.namespacePrefix(for: accountID)
        let suffixes = [
            "initialized",
            "mode",
            "terminal.fontScale",
            "terminal.fontChoice",
            "terminal.inputMode",
            "terminal.commandBarAutocorrect",
            "terminal.resizePolicy",
            "selectedDeviceID",
        ]
        for suffix in suffixes {
            defaults.removeObject(forKey: prefix + suffix)
        }
    }

    private func loadLegacyPreferences(userID: String) -> AccountPreferences {
        let mode = defaults.string(forKey: Self.legacyModePrefix + userID) ?? "auto"
        let storedScale = defaults.double(forKey: Self.legacyFontScaleKey)
        let fontScale = storedScale > 0
            ? TerminalFontScale.snapped(storedScale)
            : TerminalFontScale.defaultScale
        let inputMode = TerminalInputMode(
            rawValue: defaults.string(forKey: Self.legacyInputModeKey) ?? ""
        ) ?? .live
        let autocorrect = defaults.bool(forKey: Self.legacyAutocorrectKey)
        let resizePolicy = TerminalResizePolicy(
            rawValue: defaults.string(forKey: Self.legacyResizePolicyKey) ?? ""
        ) ?? .preserveDesktop
        return AccountPreferences(
            mode: mode,
            terminalFontScale: fontScale,
            terminalInputMode: inputMode,
            terminalCommandBarAutocorrect: autocorrect,
            terminalResizePolicy: resizePolicy,
            selectedDeviceID: nil
        )
    }

    static func namespacePrefix(for accountID: String) -> String {
        let digest = SHA256.hash(data: Data(accountID.utf8))
        let hex = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        return "account.\(hex)."
    }
}
