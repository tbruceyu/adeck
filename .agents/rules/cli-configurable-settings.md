# CLI-Configurable Settings (Single Source of Truth)

Every user-configurable preference added to Adeck's Settings UI MUST also be
controllable via `adeck +ctl config` (alias: `adeck +ctl settings`) with the
exact same validation, persistence, live-reload / notification side effects,
and restart-timing semantics as changing it in Settings.

## Canonical Architecture

- **Registry (`AdeckHUD`)**: `Desktop/Mac/AdeckKit/Sources/AdeckHUD/AdeckSettingsRegistry.swift`
  owns the single source of truth for all built-in settings (`AdeckBuiltInSettingID`),
  dynamic namespaces (`file-preview.format.<ext>`, `terminal.keybind.<action>`,
  `terminal.<ghostty-key>`), and external host-app registrations (`registerExternal(_:)`).
- **Host App Extension**: Host-app settings outside `AdeckHUD` (such as
  `AdeckDaemonSettings`) register their descriptors via
  `AdeckSettingsRegistry.shared.registerExternal(_:)` during `AppDelegate` startup.
- **IPC & CLI**: `AgentControlServer` dispatches `config_list`, `config_get`,
  `config_set`, `config_reset`, and `config_reload` directly to
  `AdeckSettingsRegistry.shared`. `Desktop/Vendor/ghostty/src/cli/ctl.zig` forwards
  `adeck +ctl config ...` generically — **no Zig CLI changes are required when
  adding new settings**.

## Mandatory Rules When Adding a New Setting

1. **Register in `AdeckSettingsRegistry`**:
   - For settings in `AdeckHUD` or `TerminalConfigStore.managedKeys`: add a new
     case to `AdeckBuiltInSettingID` and implement its `AdeckSettingDescriptor`
     in `builtInDescriptor(for:)`.
   - For settings in the host macOS app (`Desktop/Mac/Sources/`): add its
     `AdeckSettingDescriptor` in the owning settings class's
     `registerInSettingsRegistry(_:)` method and ensure it is called during
     `AppDelegate` startup.
2. **Declare Honest `SettingEffectTiming`**:
   - `.instant`: applies immediately to the running app (the setter MUST post
     the same `NotificationCenter` notifications / call `reloadConfig()` / sync
     daemon state as the Settings UI).
   - `.newWindow`: applies to newly opened windows (`ctl` prints a new-window
     reminder on `stderr`).
   - `.restart`: requires restarting Adeck (`ctl` sets `restart_required: true`
     and prints a restart reminder on `stderr`). Provide a concise
     `restartReason`.
3. **Keep an Open Settings Window in Sync**:
   - Views holding `@State` copies of settings (instead of `@AppStorage` /
     `@ObservedObject`) MUST observe `AdeckSettingsRegistry.didChangeNotification`
     (or their domain `didChangeNotification`) so CLI edits reflect immediately.
4. **Hard Automated Enforcement**:
   - `Desktop/Mac/AdeckKit/Tests/AdeckCoreTests/AdeckSettingsRegistryTests.swift`
     automatically fails `swift test` / `verify.sh fast --adeckkit` if:
     - any key in `TerminalConfigStore.managedKeys` lacks a CLI descriptor,
     - any `@AppStorage` or `SettingsKey.*` bound in `SettingsView.swift` is
       missing from `AdeckSettingsRegistry`,
     - any persistent `*Key` in `AdeckDaemonSettings.swift` is missing from
       `registerInSettingsRegistry`, or
     - any canonical key or alias collides.
5. **Rare Non-CLI Exceptions**:
   - Only interactive flows that require OS authorization prompts, OAuth/QR
     pairing, or opaque multi-record JSON collections (e.g., `pmset` Touch ID
     never-sleep, WeChat/Feishu QR login, QuickPalette custom commands list)
     may be excluded, and must be explicitly documented in the test allowlist
     with justification.
