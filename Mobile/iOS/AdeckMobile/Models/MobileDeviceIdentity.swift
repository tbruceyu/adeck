import Foundation
import UIKit

/// Resolves a readable device label for Adeck login sessions on iOS.
///
/// Since iOS 16, `UIDevice.current.name` returns the generic string `"iPhone"` (or `"iPad"`)
/// on physical devices unless the app holds Apple's restricted
/// `com.apple.developer.device-information.user-assigned-device-name` entitlement.
/// This helper preserves a user-assigned name whenever the OS provides one, otherwise falls
/// back to the hardware model name (e.g. `"iPhone 17 Pro"`), and tags simulator logins with
/// `"(Simulator)"` so they are never confused with physical phones.
enum MobileDeviceIdentity {
    static let maxDeviceNameLength = 128

    /// Generic placeholders returned by iOS 16+ when the user-assigned device name
    /// entitlement is absent.
    private static let genericDeviceNames: Set<String> = [
        "iphone",
        "ipad",
        "ipod",
        "ipod touch",
        "iphone simulator",
        "ipad simulator",
    ]

    /// Marketing model names for hardware identifiers (`utsname.machine`).
    /// Covers all iPhone models supporting iOS 18+ plus common iPad compatibility targets.
    private static let modelNames: [String: String] = [
        // iPhone 17 family
        "iPhone18,1": "iPhone 17 Pro",
        "iPhone18,2": "iPhone 17 Pro Max",
        "iPhone18,3": "iPhone 17",
        "iPhone18,4": "iPhone Air",
        "iPhone18,5": "iPhone 17e",
        // iPhone 16 family
        "iPhone17,1": "iPhone 16 Pro",
        "iPhone17,2": "iPhone 16 Pro Max",
        "iPhone17,3": "iPhone 16",
        "iPhone17,4": "iPhone 16 Plus",
        "iPhone17,5": "iPhone 16e",
        // iPhone 15 family
        "iPhone16,1": "iPhone 15 Pro",
        "iPhone16,2": "iPhone 15 Pro Max",
        "iPhone15,4": "iPhone 15",
        "iPhone15,5": "iPhone 15 Plus",
        // iPhone 14 family
        "iPhone15,2": "iPhone 14 Pro",
        "iPhone15,3": "iPhone 14 Pro Max",
        "iPhone14,7": "iPhone 14",
        "iPhone14,8": "iPhone 14 Plus",
        // iPhone SE (3rd generation)
        "iPhone14,6": "iPhone SE (3rd generation)",
        // iPhone 13 family
        "iPhone14,2": "iPhone 13 Pro",
        "iPhone14,3": "iPhone 13 Pro Max",
        "iPhone14,4": "iPhone 13 mini",
        "iPhone14,5": "iPhone 13",
        // iPhone 12 family
        "iPhone13,1": "iPhone 12 mini",
        "iPhone13,2": "iPhone 12",
        "iPhone13,3": "iPhone 12 Pro",
        "iPhone13,4": "iPhone 12 Pro Max",
        // iPhone SE (2nd generation)
        "iPhone12,8": "iPhone SE (2nd generation)",
        // iPhone 11 family
        "iPhone12,1": "iPhone 11",
        "iPhone12,3": "iPhone 11 Pro",
        "iPhone12,5": "iPhone 11 Pro Max",
        // iPhone XS / XR family
        "iPhone11,2": "iPhone XS",
        "iPhone11,4": "iPhone XS Max",
        "iPhone11,6": "iPhone XS Max",
        "iPhone11,8": "iPhone XR",
        // Common iPad models (compatibility mode)
        "iPad16,3": "iPad Pro 11-inch (M4)",
        "iPad16,4": "iPad Pro 11-inch (M4)",
        "iPad16,5": "iPad Pro 13-inch (M4)",
        "iPad16,6": "iPad Pro 13-inch (M4)",
        "iPad16,1": "iPad mini (A17 Pro)",
        "iPad16,2": "iPad mini (A17 Pro)",
        "iPad14,8": "iPad Air 11-inch (M2)",
        "iPad14,9": "iPad Air 11-inch (M2)",
        "iPad14,10": "iPad Air 13-inch (M2)",
        "iPad14,11": "iPad Air 13-inch (M2)",
        "iPad14,3": "iPad Pro 11-inch (4th generation)",
        "iPad14,4": "iPad Pro 11-inch (4th generation)",
        "iPad14,5": "iPad Pro 12.9-inch (6th generation)",
        "iPad14,6": "iPad Pro 12.9-inch (6th generation)",
    ]

    /// Current resolved device display name for login and session metadata.
    @MainActor
    static var displayName: String {
        #if targetEnvironment(simulator)
        let isSimulator = true
        let machine = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"]
            ?? hardwareMachineIdentifier()
        #else
        let isSimulator = false
        let machine = hardwareMachineIdentifier()
        #endif
        return resolveDisplayName(
            uiDeviceName: UIDevice.current.name,
            machineIdentifier: machine,
            isSimulator: isSimulator
        )
    }

    /// Reads the raw hardware identifier via `uname(2)` (e.g. `"iPhone18,1"`).
    nonisolated static func hardwareMachineIdentifier() -> String {
        var systemInfo = utsname()
        uname(&systemInfo)
        let machine = systemInfo.machine
        return withUnsafeBytes(of: machine) { rawBuffer in
            let bytes = rawBuffer.prefix { $0 != 0 }
            return String(decoding: bytes, as: UTF8.self)
        }
    }

    /// Maps an Apple hardware identifier to its marketing model name when known.
    nonisolated static func marketingModelName(for machineIdentifier: String) -> String? {
        let trimmed = machineIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return modelNames[trimmed]
    }

    /// Pure resolver shared by production code and unit tests.
    nonisolated static func resolveDisplayName(
        uiDeviceName: String,
        machineIdentifier: String,
        isSimulator: Bool
    ) -> String {
        let cleanedName = normalizeWhitespace(uiDeviceName)
        let cleanedMachine = normalizeWhitespace(machineIdentifier)
        let mappedModel = marketingModelName(for: cleanedMachine)

        let resolved: String
        if isSimulator {
            let base: String
            if !cleanedName.isEmpty && !isGenericDeviceName(cleanedName) {
                base = cleanedName
            } else if let mappedModel {
                base = mappedModel
            } else if !cleanedName.isEmpty {
                base = cleanedName
            } else {
                base = "iPhone"
            }
            if base.localizedCaseInsensitiveContains("simulator") {
                resolved = base
            } else {
                resolved = "\(base) (Simulator)"
            }
        } else {
            if !cleanedName.isEmpty && !isGenericDeviceName(cleanedName) {
                resolved = cleanedName
            } else if let mappedModel {
                resolved = mappedModel
            } else if !cleanedMachine.isEmpty
                        && cleanedMachine != "arm64"
                        && cleanedMachine != "x86_64"
                        && cleanedMachine != "i386" {
                let family = cleanedMachine.hasPrefix("iPad") ? "iPad" : "iPhone"
                resolved = "\(family) (\(cleanedMachine))"
            } else if !cleanedName.isEmpty {
                resolved = cleanedName
            } else {
                resolved = "iPhone"
            }
        }

        return clampLength(resolved, limit: maxDeviceNameLength)
    }

    nonisolated static func isGenericDeviceName(_ name: String) -> Bool {
        genericDeviceNames.contains(normalizeWhitespace(name).lowercased())
    }

    private nonisolated static func normalizeWhitespace(_ raw: String) -> String {
        raw.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private nonisolated static func clampLength(_ value: String, limit: Int) -> String {
        guard value.count > limit else { return value }
        return String(value.prefix(limit)).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
