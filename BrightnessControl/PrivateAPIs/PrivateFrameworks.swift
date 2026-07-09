import Darwin
import Foundation

/// Loads the private frameworks whose symbols are declared in BridgingHeader.h
/// and exposes dlsym-based capability flags.
///
/// The target links with `-undefined dynamic_lookup`, so the private symbols
/// bind lazily at first call. Calling one that doesn't exist would crash —
/// therefore every call site must check the corresponding `has…` flag first.
enum PrivateFrameworks {
    private static let frameworkPaths = [
        "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices",
        "/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay",
        "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",
    ]

    private static let loadOnce: Void = {
        for path in frameworkPaths {
            if dlopen(path, RTLD_NOW) == nil {
                NSLog("PrivateFrameworks: failed to load \(path)")
            }
        }
    }()

    static func loadAll() { _ = loadOnce }

    private static func has(_ symbol: String) -> Bool {
        _ = loadOnce
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
        return dlsym(rtldDefault, symbol) != nil
    }

    static let hasDisplayServices =
        has("DisplayServicesGetBrightness") && has("DisplayServicesSetBrightness")
    static let hasBrightnessChangedNotify = has("DisplayServicesBrightnessChanged")
    static let hasCoreDisplayInfo = has("CoreDisplay_DisplayCreateInfoDictionary")
    static let hasIOAVService =
        has("IOAVServiceCreateWithService") && has("IOAVServiceWriteI2C") && has("IOAVServiceReadI2C")
}
