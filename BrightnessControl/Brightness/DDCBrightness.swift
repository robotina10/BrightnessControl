import CoreGraphics
import Foundation

/// DDC/CI brightness for third-party external monitors on Apple Silicon,
/// using the private IOAVService I2C API on DCPAVServiceProxy nodes.
/// Packet format and timing follow MonitorControl/m1ddc (proven in the field).
enum Arm64DDC {
    static let luminanceVCP: UInt8 = 0x10
    private static let chipAddress: UInt32 = 0x37   // DDC/CI 7-bit I2C address
    private static let dataAddress: UInt32 = 0x51   // DDC "source address" register

    /// Wraps a DDC payload: [0x80 + n + 1, n] + payload + XOR checksum.
    /// For payload [vcp, hi, lo] this yields the standard Set VCP message
    /// [0x84, 0x03, vcp, hi, lo, chk]; for [vcp] the Get VCP request
    /// [0x82, 0x01, vcp, chk]. Checksum is spec-correct DDC/CI: XOR seeded
    /// with destination (0x6E) and source (0x51) — the same framing ddcutil
    /// uses; strict monitor firmware rejects packets without the 0x51.
    private static func wrap(_ payload: [UInt8]) -> [UInt8] {
        var packet: [UInt8] = [UInt8(0x80 + payload.count + 1), UInt8(payload.count)] + payload + [0]
        var checksum: UInt8 = 0x6E ^ 0x51
        for byte in packet.dropLast() { checksum ^= byte }
        packet[packet.count - 1] = checksum
        return packet
    }

    /// Writes a VCP value. Two write cycles per attempt with 10 ms spacing,
    /// up to 3 attempts — DDC on many monitors is flaky and needs retries.
    static func write(service: IOAVService, vcp: UInt8, value: UInt16) -> Bool {
        var packet = wrap([vcp, UInt8(value >> 8), UInt8(value & 0xFF)])
        for attempt in 0..<3 {
            if attempt > 0 { usleep(20_000) }
            var succeeded = false
            for _ in 0..<2 {
                usleep(10_000)
                if IOAVServiceWriteI2C(service, chipAddress, dataAddress, &packet, UInt32(packet.count)) == 0 {
                    succeeded = true
                }
            }
            if succeeded { return true }
        }
        return false
    }

    /// Reads a VCP value (current, max). Used once at startup only — polling
    /// I2C makes some monitors flicker.
    static func read(service: IOAVService, vcp: UInt8) -> (current: UInt16, max: UInt16)? {
        var request = wrap([vcp])
        for attempt in 0..<4 {
            if attempt > 0 { usleep(20_000) }
            usleep(10_000)
            guard IOAVServiceWriteI2C(service, chipAddress, dataAddress, &request, UInt32(request.count)) == 0 else { continue }
            usleep(50_000)
            var reply = [UInt8](repeating: 0, count: 11)
            guard IOAVServiceReadI2C(service, chipAddress, 0, &reply, UInt32(reply.count)) == 0 else { continue }
            // Reply: [addr, len, 0x02, result, vcp, type, maxHi, maxLo, curHi, curLo, chk]
            guard reply[2] == 0x02, reply[4] == vcp else { continue }
            let maxValue = UInt16(reply[6]) << 8 | UInt16(reply[7])
            let current = UInt16(reply[8]) << 8 | UInt16(reply[9])
            if maxValue > 0, current <= maxValue { return (current, maxValue) }
        }
        return nil
    }
}

/// Per-display DDC controller. Writes happen on a serial background queue
/// with coalescing (slider drags produce many values; only the latest one
/// matters). After 4 consecutive failed writes it degrades permanently to
/// gamma dimming and notifies the UI.
final class DDCBrightnessController: BrightnessController {
    private let displayID: CGDirectDisplayID
    private let service: IOAVService
    private let queue = DispatchQueue(label: "BrightnessControl.ddc", qos: .userInitiated)
    private let lock = NSLock()

    private var pendingValue: Double?
    private var isWriting = false
    private var consecutiveFailures = 0
    private var maxDDCValue: UInt16 = 100
    private var lastValue: Double?
    private var degraded = false
    private lazy var gammaFallback = GammaDimmingController(displayID: displayID)

    /// Over the Mac's built-in HDMI port the LSPCON converter chip ACKs I2C
    /// itself and answers DDC NULL — writes "succeed" without reaching the
    /// monitor. When the startup probe fails on such a link, degrade rather
    /// than present a dead slider.
    private let hdmiDownstream: Bool

    /// Fired (on the DDC queue) after the one startup read succeeds.
    var onInitialValue: ((Double) -> Void)?
    /// Fired on the main queue when DDC gives up and gamma takes over.
    var onDegradeToSoftware: (() -> Void)?

    var method: ControlMethod {
        lock.lock(); defer { lock.unlock() }
        return degraded ? .software : .ddc
    }

    init(displayID: CGDirectDisplayID, service: IOAVService, hdmiDownstream: Bool) {
        self.displayID = displayID
        self.service = service
        self.hdmiDownstream = hdmiDownstream
        queue.async { [weak self] in self?.probeAndReadInitialValue() }
    }

    /// Startup capability probe: a valid Get VCP reply confirms DDC and
    /// seeds the slider with the monitor's real value. Failure over HDMI
    /// downstream means the converter chip is eating DDC — fall back.
    private func probeAndReadInitialValue() {
        if let result = Arm64DDC.read(service: service, vcp: Arm64DDC.luminanceVCP) {
            lock.lock()
            maxDDCValue = max(result.max, 1)
            let value = Double(result.current) / Double(maxDDCValue)
            lastValue = value
            lock.unlock()
            onInitialValue?(value)
            return
        }
        if hdmiDownstream {
            lock.lock()
            degraded = true
            lock.unlock()
            DispatchQueue.main.async { [weak self] in self?.onDegradeToSoftware?() }
        }
        // Non-HDMI links keep trying DDC: ~30% of monitors have broken DDC
        // reads but working writes (write failures still trigger degrade).
    }

    func readBrightness() -> Double? {
        lock.lock(); defer { lock.unlock() }
        return lastValue
    }

    @discardableResult
    func setBrightness(_ value: Double) -> Bool {
        let clamped = min(max(value, 0), 1)
        lock.lock()
        if degraded {
            lock.unlock()
            return gammaFallback.setBrightness(clamped)
        }
        pendingValue = clamped
        let shouldStartDraining = !isWriting
        if shouldStartDraining { isWriting = true }
        lock.unlock()
        if shouldStartDraining {
            queue.async { [weak self] in self?.drainWrites() }
        }
        return true
    }

    private func drainWrites() {
        while true {
            lock.lock()
            guard let value = pendingValue, !degraded else {
                isWriting = false
                lock.unlock()
                return
            }
            pendingValue = nil
            let ddcValue = UInt16((value * Double(maxDDCValue)).rounded())
            lock.unlock()

            let ok = Arm64DDC.write(service: service, vcp: Arm64DDC.luminanceVCP, value: ddcValue)

            lock.lock()
            if ok {
                consecutiveFailures = 0
                lastValue = value
                lock.unlock()
            } else {
                consecutiveFailures += 1
                let giveUp = consecutiveFailures >= 4
                if giveUp { degraded = true; isWriting = false }
                lock.unlock()
                if giveUp {
                    _ = gammaFallback.setBrightness(value)
                    DispatchQueue.main.async { [weak self] in self?.onDegradeToSoftware?() }
                    return
                }
            }
        }
    }
}
