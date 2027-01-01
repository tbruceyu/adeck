import AppKit
import Carbon.HIToolbox

enum QPInputSource {
    private static var saved: TISInputSource?

    static func applyPaletteSource() {
        guard QPKeys.inputSourceEnabled,
              let id = UserDefaults.standard.string(forKey: QPKeys.paletteInputSourceID),
              !id.isEmpty
        else { return }
        saved = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue()
        if let source = source(id: id) {
            TISSelectInputSource(source)
        }
    }

    static func restore() {
        if let saved {
            TISSelectInputSource(saved)
        }
        self.saved = nil
    }

    static func available() -> [(id: String, name: String)] {
        let list = TISCreateInputSourceList(nil, false)?.takeRetainedValue() as? [TISInputSource] ?? []
        return list.compactMap { source in
            guard let id = string(source, kTISPropertyInputSourceID),
                  let name = string(source, kTISPropertyLocalizedName)
            else { return nil }
            let category = string(source, kTISPropertyInputSourceCategory)
            guard category == (kTISCategoryKeyboardInputSource as String) else { return nil }
            return (id, name)
        }
    }

    private static func source(id: String) -> TISInputSource? {
        let filter = [kTISPropertyInputSourceID as String: id] as CFDictionary
        let list = TISCreateInputSourceList(filter, false)?.takeRetainedValue() as? [TISInputSource]
        return list?.first
    }

    private static func string(_ source: TISInputSource, _ key: CFString) -> String? {
        guard let raw = TISGetInputSourceProperty(source, key) else { return nil }
        return Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
    }
}
