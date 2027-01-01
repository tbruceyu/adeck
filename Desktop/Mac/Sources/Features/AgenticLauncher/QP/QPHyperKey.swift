import AppKit
import Carbon.HIToolbox

/// Optional Caps Lock -> Ctrl+Opt+Shift+Cmd (Hyper) layer. Off by default.
@MainActor
final class QPHyperKey {
    static let shared = QPHyperKey()

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var capsLockActive = false

    func start() {
        guard QPKeys.hyperKeyEnabled, tap == nil else { return }
        let mask: CGEventMask =
            (1 << CGEventType.flagsChanged.rawValue)
            | (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.keyUp.rawValue)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: QPHyperKey.callback,
            userInfo: refcon
        )
        guard let tap else { return }
        source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        if let source {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        }
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    func stop() {
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let source {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        tap = nil
        source = nil
        capsLockActive = false
    }

    func reload() {
        stop()
        start()
    }

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }

        let hyperFlags: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift]
        switch type {
        case .flagsChanged:
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            if keyCode == Int64(kVK_CapsLock) {
                capsLockActive = event.flags.contains(.maskAlphaShift)
                event.flags.remove(.maskAlphaShift)
                if capsLockActive {
                    event.flags.insert(hyperFlags)
                }
            } else if capsLockActive {
                event.flags.remove(.maskAlphaShift)
                event.flags.insert(hyperFlags)
            }
        case .keyDown, .keyUp:
            if capsLockActive || event.flags.contains(.maskAlphaShift) {
                event.flags.remove(.maskAlphaShift)
                event.flags.insert(hyperFlags)
            }
        default:
            break
        }
        return Unmanaged.passUnretained(event)
    }

    private static let callback: CGEventTapCallBack = { _, type, event, refcon in
        guard let refcon else { return Unmanaged.passUnretained(event) }
        let this = Unmanaged<QPHyperKey>.fromOpaque(refcon).takeUnretainedValue()
        return this.handle(type: type, event: event)
    }
}
