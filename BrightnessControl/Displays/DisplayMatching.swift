import CoreGraphics
import Foundation
import IOKit

/// A DCPAVServiceProxy matched to a display, ready for DDC I2C.
struct MatchedService {
    let service: IOAVService
    /// True when DDC is known-unreliable on this connection (e.g. the
    /// built-in HDMI port's LSPCON converter passes no I2C) — fall back
    /// to software dimming instead of sending writes into the void.
    let discouraged: Bool
}

/// Matches DCPAVServiceProxy IORegistry nodes to CGDirectDisplayIDs on
/// Apple Silicon. Ported from MonitorControl's Arm64DDC service matching:
/// framebuffer nodes (AppleCLCD2 / IOMobileFramebufferShim) appear in
/// registry order immediately before their DCPAVServiceProxy, so we carry
/// the framebuffer's identity forward and score it against each display.
enum DisplayMatching {

    static func matchExternalDisplays(_ displayIDs: [CGDirectDisplayID]) -> [CGDirectDisplayID: MatchedService] {
        guard PrivateFrameworks.hasIOAVService, !displayIDs.isEmpty else { return [:] }
        let candidates = discoverCandidates()
        guard !candidates.isEmpty else { return [:] }

        // Unambiguous case: one external display, one external AV service.
        if displayIDs.count == 1, candidates.count == 1 {
            let c = candidates[0]
            return [displayIDs[0]: MatchedService(service: c.service, discouraged: c.discouraged)]
        }

        // Score every pair, then greedily assign best unique matches.
        var scored: [(score: Int, displayID: CGDirectDisplayID, index: Int)] = []
        for id in displayIDs {
            for (index, candidate) in candidates.enumerated() {
                scored.append((score(displayID: id, candidate: candidate), id, index))
            }
        }
        var result: [CGDirectDisplayID: MatchedService] = [:]
        var usedCandidates = Set<Int>()
        for entry in scored.sorted(by: { $0.score > $1.score }) where entry.score >= 2 {
            guard !usedCandidates.contains(entry.index), result[entry.displayID] == nil else { continue }
            usedCandidates.insert(entry.index)
            let c = candidates[entry.index]
            result[entry.displayID] = MatchedService(service: c.service, discouraged: c.discouraged)
        }
        return result
    }

    // MARK: - Discovery

    private struct Candidate {
        let service: IOAVService
        let edidUUID: String
        let location: String
        let productName: String
        let serialNumber: UInt32
        let discouraged: Bool
    }

    private struct FramebufferInfo {
        var edidUUID = ""
        var location = ""
        var productName = ""
        var serialNumber: UInt32 = 0
        var hdmiDownstream = false
    }

    private static func discoverCandidates() -> [Candidate] {
        var iterator = io_iterator_t()
        guard IORegistryEntryCreateIterator(IORegistryGetRootEntry(kIOMainPortDefault),
                                            kIOServicePlane,
                                            IOOptionBits(kIORegistryIterateRecursively),
                                            &iterator) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iterator) }

        var candidates: [Candidate] = []
        var framebuffer: FramebufferInfo?

        while true {
            let entry = IOIteratorNext(iterator)
            guard entry != 0 else { break }
            defer { IOObjectRelease(entry) }

            guard let classCF = IOObjectCopyClass(entry)?.takeRetainedValue() else { continue }
            let className = classCF as String

            if className == "AppleCLCD2" || className == "IOMobileFramebufferShim" {
                var info = FramebufferInfo()
                info.edidUUID = stringProperty(entry, "EDID UUID") ?? ""
                info.location = registryPath(entry)
                if let attributes = dictProperty(entry, "DisplayAttributes"),
                   let product = attributes["ProductAttributes"] as? [String: Any] {
                    info.productName = product["ProductName"] as? String ?? ""
                    info.serialNumber = (product["SerialNumber"] as? NSNumber)?.uint32Value ?? 0
                }
                if let transport = dictProperty(entry, "Transport"),
                   let downstream = transport["Downstream"] as? String {
                    info.hdmiDownstream = downstream.uppercased().contains("HDMI")
                }
                framebuffer = info
            } else if className == "DCPAVServiceProxy" {
                // Only "External" proxies do DDC; "Embedded" is the built-in panel.
                guard stringProperty(entry, "Location") == "External" else { continue }
                guard let service = createAVService(entry) else { continue }
                let fb = framebuffer ?? FramebufferInfo()
                candidates.append(Candidate(service: service,
                                            edidUUID: fb.edidUUID,
                                            location: fb.location,
                                            productName: fb.productName,
                                            serialNumber: fb.serialNumber,
                                            discouraged: fb.hdmiDownstream))
                framebuffer = nil
            }
        }
        return candidates
    }

    private static func createAVService(_ entry: io_service_t) -> IOAVService? {
        guard let unmanaged = IOAVServiceCreateWithService(kCFAllocatorDefault, entry) else { return nil }
        return unmanaged.takeRetainedValue()
    }

    // MARK: - Scoring

    private static func score(displayID: CGDirectDisplayID, candidate: Candidate) -> Int {
        var score = 0

        // IOKit registry path match against CoreDisplay's IODisplayLocation
        // is the strongest signal.
        if PrivateFrameworks.hasCoreDisplayInfo,
           let info = CoreDisplay_DisplayCreateInfoDictionary(displayID)?.takeRetainedValue() as? [String: Any] {
            if let location = info["IODisplayLocation"] as? String,
               !candidate.location.isEmpty, location == candidate.location {
                score += 10
            }
            if !candidate.productName.isEmpty,
               let names = info["DisplayProductName"] as? [String: String],
               names.values.contains(candidate.productName) {
                score += 1
            }
        }

        // EDID UUID starts with vendor + product id as hex.
        let vendor = CGDisplayVendorNumber(displayID)
        let model = CGDisplayModelNumber(displayID) & 0xFFFF
        if candidate.edidUUID.count >= 8 {
            let prefix = String(candidate.edidUUID.prefix(8)).uppercased()
            let direct = String(format: "%04X%04X", Int(vendor), Int(model))
            let swapped = String(format: "%04X%04X", Int(vendor), Int((model & 0xFF) << 8 | (model >> 8)))
            if prefix == direct || prefix == swapped { score += 2 }
        }

        let serial = CGDisplaySerialNumber(displayID)
        if serial != 0, candidate.serialNumber != 0, serial == candidate.serialNumber {
            score += 1
        }
        return score
    }

    // MARK: - IORegistry helpers

    private static func stringProperty(_ entry: io_service_t, _ key: String) -> String? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? String
    }

    private static func dictProperty(_ entry: io_service_t, _ key: String) -> [String: Any]? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? [String: Any]
    }

    private static func registryPath(_ entry: io_service_t) -> String {
        var path = [CChar](repeating: 0, count: 512) // io_string_t
        guard IORegistryEntryGetPath(entry, kIOServicePlane, &path) == KERN_SUCCESS else { return "" }
        return String(cString: path)
    }
}
