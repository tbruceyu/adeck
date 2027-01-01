import AppKit
import Carbon.HIToolbox

struct QPHotkeyBinding: Codable, Hashable, Identifiable {
    var id: String
    var keyCode: Int
    var modifiers: Int
    /// `app:<path>` or `cmd:<QPCommandID>`
    var target: String
}

@MainActor
final class QPHotkeyCenter {
    static let shared = QPHotkeyCenter()

    private var handlerRef: EventHandlerRef?
    private var refs: [UInt32: EventHotKeyRef] = [:]
    private var bindings: [UInt32: QPHotkeyBinding] = [:]
    private let signature = OSType(0x51504B48) // "QPKH"

    func install() {
        installHandlerIfNeeded()
        reload()
    }

    func uninstall() {
        unregisterAll()
        if let h = handlerRef {
            RemoveEventHandler(h)
            handlerRef = nil
        }
    }

    func allBindings() -> [QPHotkeyBinding] {
        QPJSONStore.load([QPHotkeyBinding].self, key: QPKeys.perAppHotkeys, fallback: [])
            + QPJSONStore.load([QPHotkeyBinding].self, key: QPKeys.commandHotkeys, fallback: [])
    }

    func savePerApp(_ items: [QPHotkeyBinding]) {
        QPJSONStore.save(items, key: QPKeys.perAppHotkeys)
        reload()
    }

    func bindApp(path: String, keyCode: Int, modifiers: Int) {
        var items = QPJSONStore.load([QPHotkeyBinding].self, key: QPKeys.perAppHotkeys, fallback: [])
        items.removeAll { $0.target == "app:\(path)" }
        if modifiers != 0 {
            items.append(QPHotkeyBinding(
                id: UUID().uuidString, keyCode: keyCode, modifiers: modifiers, target: "app:\(path)"
            ))
        }
        savePerApp(items)
    }

    func reload() {
        unregisterAll()
        let all = allBindings().filter { $0.modifiers != 0 }
        var nextID: UInt32 = 10
        for binding in all {
            var ref: EventHotKeyRef?
            let hid = EventHotKeyID(signature: signature, id: nextID)
            let status = RegisterEventHotKey(
                UInt32(binding.keyCode),
                UInt32(binding.modifiers),
                hid,
                GetApplicationEventTarget(),
                0,
                &ref
            )
            if status == noErr, let ref {
                refs[nextID] = ref
                bindings[nextID] = binding
            }
            nextID += 1
        }
    }

    private func unregisterAll() {
        for (_, ref) in refs { UnregisterEventHotKey(ref) }
        refs.removeAll()
        bindings.removeAll()
    }

    private func installHandlerIfNeeded() {
        guard handlerRef == nil else { return }
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        var ref: EventHandlerRef?
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            QPHotkeyCenter.handleEvent,
            1,
            &eventType,
            refcon,
            &ref
        )
        if status == noErr { handlerRef = ref }
    }

    private static let handleEvent: EventHandlerUPP = { _, event, userData -> OSStatus in
        guard let event, let userData else { return OSStatus(eventNotHandledErr) }
        var hkid = EventHotKeyID()
        let status = GetEventParameter(
            event,
            EventParamName(kEventParamDirectObject),
            EventParamType(typeEventHotKeyID),
            nil,
            MemoryLayout<EventHotKeyID>.size,
            nil,
            &hkid
        )
        guard status == noErr else { return status }
        let this = Unmanaged<QPHotkeyCenter>.fromOpaque(userData).takeUnretainedValue()
        guard hkid.signature == this.signature, let binding = this.bindings[hkid.id] else {
            return OSStatus(eventNotHandledErr)
        }
        DispatchQueue.main.async {
            this.fire(binding)
        }
        return noErr
    }

    private func fire(_ binding: QPHotkeyBinding) {
        if binding.target.hasPrefix("app:") {
            QPAppActions.toggle(path: String(binding.target.dropFirst(4)))
            return
        }
        if binding.target.hasPrefix("cmd:") {
            let raw = String(binding.target.dropFirst(4))
            if let id = QPCommandID(rawValue: raw) {
                NotificationCenter.default.post(
                    name: .agenticLauncherCatalogCommand,
                    object: nil,
                    userInfo: ["id": id.rawValue]
                )
            }
        }
    }
}

extension Notification.Name {
    static let agenticLauncherCatalogCommand = Notification.Name("dev.adeck.mac.agenticLauncherCatalogCommand")
}
