// vk-status.swift: Strictly READ-ONLY Ulanzi AU05 (Vibe Key) HID status helper.
//
// Safety invariants:
// - ZERO HID write commands (never sends dir=0x02/0x04 or any LED/shortcut/mic/power/firmware setter).
// - ZERO sendHeartbeat() (never sends 0x06 0x01 0x23).
// - `presence` subcommand only queries the IOKit registry and never opens any HID device.
// - `query` subcommand sends at most bounded read-only GET frames (dir=0x01) and closes cleanly.

import Foundation
import IOKit
import IOKit.hid

// MARK: - Minimal TEA Crypto (ported from VibeKitCrypto)

private enum StatusCrypto {
    private static let teaKey: [UInt32] = [0xcaa5baca, 0xbc2a8a6d, 0xca5a9eba, 0x9bb88bca]
    private static let delta: UInt32 = 0x9e3779b9

    private static func encryptBlock(_ v0in: UInt32, _ v1in: UInt32, _ k: [UInt32]) -> (UInt32, UInt32) {
        var v0 = v0in
        var v1 = v1in
        var sum: UInt32 = 0
        for _ in 0..<32 {
            sum = sum &+ delta
            v0 = v0 &+ (((v1 << 4) &+ k[0]) ^ (v1 &+ sum) ^ ((v1 >> 5) &+ k[1]))
            v1 = v1 &+ (((v0 << 4) &+ k[2]) ^ (v0 &+ sum) ^ ((v0 >> 5) &+ k[3]))
        }
        return (v0, v1)
    }

    private static func decryptBlock(_ v0in: UInt32, _ v1in: UInt32, _ k: [UInt32]) -> (UInt32, UInt32) {
        var v0 = v0in
        var v1 = v1in
        var sum: UInt32 = delta &* 32
        for _ in 0..<32 {
            v1 = v1 &- (((v0 << 4) &+ k[2]) ^ (v0 &+ sum) ^ ((v0 >> 5) &+ k[3]))
            v0 = v0 &- (((v1 << 4) &+ k[0]) ^ (v1 &+ sum) ^ ((v1 >> 5) &+ k[1]))
            sum = sum &- delta
        }
        return (v0, v1)
    }

    private static func readU32LE(_ b: [UInt8], _ o: Int) -> UInt32 {
        UInt32(b[o])
            | (UInt32(b[o + 1]) << 8)
            | (UInt32(b[o + 2]) << 16)
            | (UInt32(b[o + 3]) << 24)
    }

    private static func writeU32LE(_ b: inout [UInt8], _ o: Int, _ v: UInt32) {
        b[o] = UInt8(v & 0xff)
        b[o + 1] = UInt8((v >> 8) & 0xff)
        b[o + 2] = UInt8((v >> 16) & 0xff)
        b[o + 3] = UInt8((v >> 24) & 0xff)
    }

    static func teaEncrypt(_ input: [UInt8]) -> [UInt8] {
        var bytes = input
        var off = 0
        while off + 8 <= bytes.count {
            let (a, b) = encryptBlock(readU32LE(bytes, off), readU32LE(bytes, off + 4), teaKey)
            writeU32LE(&bytes, off, a)
            writeU32LE(&bytes, off + 4, b)
            off += 8
        }
        return bytes
    }

    static func teaDecrypt(_ input: [UInt8]) -> [UInt8] {
        var bytes = input
        var off = 0
        while off + 8 <= bytes.count {
            let (a, b) = decryptBlock(readU32LE(bytes, off), readU32LE(bytes, off + 4), teaKey)
            writeU32LE(&bytes, off, a)
            writeU32LE(&bytes, off + 4, b)
            off += 8
        }
        return bytes
    }
}

// MARK: - Minimal Keymap Decoder (strictly read-only, ported from VibeKitKeymap)

private struct StatusKeyEntry: Equatable {
    let page: UInt8
    let value: UInt8
    let sign: UInt8
}

private enum StatusKeymap {
    private static func mod(_ v: UInt8, _ s: UInt8) -> StatusKeyEntry { StatusKeyEntry(page: 3, value: v, sign: s) }
    private static func key(_ v: UInt8) -> StatusKeyEntry { StatusKeyEntry(page: 2, value: v, sign: 0) }

    static let entryMap: [String: StatusKeyEntry] = [
        "Scroll5": StatusKeyEntry(page: 7, value: 5, sign: 0),
        "Scroll6": StatusKeyEntry(page: 7, value: 6, sign: 0),
        "LCtrl": mod(0x01, 1), "LShift": mod(0x02, 1), "LOpt": mod(0x04, 1), "LCmd": mod(0x08, 1),
        "RCtrl": mod(0x10, 0), "RShift": mod(0x20, 0), "ROpt": mod(0x40, 0), "RCmd": mod(0x80, 0),
        "A": key(0x04), "B": key(0x05), "C": key(0x06), "D": key(0x07), "E": key(0x08), "F": key(0x09),
        "G": key(0x0a), "H": key(0x0b), "I": key(0x0c), "J": key(0x0d), "K": key(0x0e), "L": key(0x0f),
        "M": key(0x10), "N": key(0x11), "O": key(0x12), "P": key(0x13), "Q": key(0x14), "R": key(0x15),
        "S": key(0x16), "T": key(0x17), "U": key(0x18), "V": key(0x19), "W": key(0x1a), "X": key(0x1b),
        "Y": key(0x1c), "Z": key(0x1d),
        "1": key(0x1e), "2": key(0x1f), "3": key(0x20), "4": key(0x21), "5": key(0x22),
        "6": key(0x23), "7": key(0x24), "8": key(0x25), "9": key(0x26), "0": key(0x27),
        "Enter": key(0x28), "Esc": key(0x29), "Backspace": key(0x2a), "Tab": key(0x2b), "Space": key(0x2c),
        "CapsLock": key(0x39), "Delete": key(0x4c),
        "-": key(0x2d), "=": key(0x2e), "[": key(0x2f), "]": key(0x30), "\\": key(0x31),
        ";": key(0x33), "'": key(0x34), "`": key(0x35), ",": key(0x36), ".": key(0x37), "/": key(0x38),
        "F1": key(0x3a), "F2": key(0x3b), "F3": key(0x3c), "F4": key(0x3d), "F5": key(0x3e), "F6": key(0x3f),
        "F7": key(0x40), "F8": key(0x41), "F9": key(0x42), "F10": key(0x43), "F11": key(0x44), "F12": key(0x45),
        "Up": key(0x52), "Down": key(0x51), "Left": key(0x50), "Right": key(0x4f),
        "Home": key(0x4a), "End": key(0x4d), "PageUp": key(0x4b), "PageDown": key(0x4e),
        "VolumeUp": key(0x80), "VolumeDown": key(0x81), "Mute": key(0x7f),
    ]

    static func entryFromWire(_ pageSign: UInt8, _ value: UInt8) -> StatusKeyEntry {
        StatusKeyEntry(page: pageSign & 0x7f, value: value, sign: (pageSign & 0x80) != 0 ? 1 : 0)
    }

    static func entryToToken(_ e: StatusKeyEntry) -> String? {
        for (k, v) in entryMap where v == e { return k }
        return nil
    }
}

// MARK: - Minimal Frame Encoding/Decoding (ported from VibeKitFrame)

private enum StatusFrame {
    static let vendorReportSize = 63

    /// Encodes a read-only GET request frame (dir is fixed to 0x01).
    static func sentReadOnlyFrame(b0: UInt8, b1: UInt8, b2: UInt8, payload: [UInt8] = []) -> [UInt8] {
        var buf = [UInt8](repeating: 0, count: 64)
        buf[0] = b0
        buf[1] = b1
        buf[2] = b2
        buf[3] = 0x01 // GET only
        let copyCount = min(payload.count, buf.count - 4)
        for i in 0..<copyCount {
            buf[4 + i] = payload[i]
        }
        return Array(StatusCrypto.teaEncrypt(buf).prefix(vendorReportSize))
    }

    static func decodeVendorFrame(_ cipher: [UInt8]) -> [UInt8] {
        StatusCrypto.teaDecrypt(cipher)
    }
}

// MARK: - Minimal Response Parsers (ported from VibeKitResponses & VibeKitDevice)

private enum StatusResponses {
    static func parseVersion(_ data: [UInt8]) -> String? {
        guard data.count >= 9 else { return nil }
        return "\(data[6]).\(data[7]).\(data[8])"
    }

    static func parseBatteryFull(_ data: [UInt8]) -> (percent: Int, voltageMv: Int, charging: Bool)? {
        guard data.count >= 3 else { return nil }
        let voltageMv = Int(data[0]) | (Int(data[1]) << 8)
        let percent = max(0, min(100, Int(data[2])))
        let charging = data.count > 6 && data[6] != 0
        return (percent, voltageMv, charging)
    }

    /// Decodes GET 06 50 shortcut response payload (ported from VibeKitDevice.getShortcut).
    static func parseShortcut(_ data: [UInt8]) -> [String]? {
        guard data.count >= 3 else { return nil }
        let num = Int(data[2])
        guard num >= 0 && num <= 4 else { return nil }
        if num == 0 { return [] }
        var tokens: [String] = []
        for i in 0..<num {
            let o = 3 + 2 * i
            guard o + 1 < data.count else { return nil }
            let entry = StatusKeymap.entryFromWire(data[o], data[o + 1])
            if let token = StatusKeymap.entryToToken(entry) {
                tokens.append(token)
            } else {
                tokens.append("raw(p\(entry.page),v\(entry.value),s\(entry.sign))")
            }
        }
        return tokens
    }
}

// MARK: - Strict Read-Only Query Allowlist

private enum ReadOnlyQuery {
    case batteryFull   // b0=0x01, b1=0x01, b2=0x02, dir=0x01
    case version       // b0=0x01, b1=0x04, b2=0x04, dir=0x01
    case dongleVersion // b0=0x06, b1=0x02, b2=0x03, dir=0x01
    case wheelSlot4    // b0=0x01, b1=0x06, b2=0x50, dir=0x01, payload=[4]
    case wheelSlot5    // b0=0x01, b1=0x06, b2=0x50, dir=0x01, payload=[5]

    var header: (b0: UInt8, b1: UInt8, b2: UInt8, payload: [UInt8]) {
        switch self {
        case .batteryFull: return (0x01, 0x01, 0x02, [])
        case .version: return (0x01, 0x04, 0x04, [])
        case .dongleVersion: return (0x06, 0x02, 0x03, [])
        case .wheelSlot4: return (0x01, 0x06, 0x50, [0x04])
        case .wheelSlot5: return (0x01, 0x06, 0x50, [0x05])
        }
    }
}

// MARK: - Read-Only HID Transport (ported & hardened from VibeKitHID)

private enum StatusHIDError: Error, CustomStringConvertible {
    case notFound
    case openFailed(IOReturn)
    case sendFailed(IOReturn)

    var description: String {
        switch self {
        case .notFound:
            return "vendor_interface_not_found"
        case .openFailed(let code):
            return String(format: "hid_open_failed(0x%08x)", UInt32(bitPattern: code))
        case .sendFailed(let code):
            return String(format: "hid_send_failed(0x%08x)", UInt32(bitPattern: code))
        }
    }
}

private final class ReadOnlyHID: @unchecked Sendable {
    static let vendorID = 0xfff1
    static let productID = 0x00dd
    static let usagePage = 0xfffc
    static let reportID: CFIndex = 0x55
    private static let bufSize = 64

    private var manager: IOHIDManager?
    private var managerOpened = false
    private var device: IOHIDDevice?
    private var deviceActivated = false
    private var cancelSemaphore: DispatchSemaphore?

    private let queue = DispatchQueue(label: "com.vibekey.status.hid")
    private let inputBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: bufSize)
    private let lock = NSLock()
    private var closing = false
    private var received: [[UInt8]] = []

    deinit {
        close()
        inputBuf.deallocate()
    }

    /// Checks whether the AU05 receiver (VID 0xfff1 / PID 0x00dd) exists in the IOKit registry.
    /// Does NOT open any HID device.
    static func devicePresent() -> Bool {
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(
            kIOMainPortDefault,
            IOServiceMatching("IOHIDDevice"),
            &iter
        ) == KERN_SUCCESS, iter != 0 else {
            return false
        }
        defer { IOObjectRelease(iter) }

        var svc = IOIteratorNext(iter)
        while svc != 0 {
            defer {
                IOObjectRelease(svc)
                svc = IOIteratorNext(iter)
            }
            func prop(_ key: String) -> Int? {
                (IORegistryEntryCreateCFProperty(svc, key as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? NSNumber)?.intValue
            }
            if prop("VendorID") == vendorID, prop("ProductID") == productID {
                return true
            }
        }
        return false
    }

    func open() throws {
        close()

        let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        var openedMgr = false
        let match: [String: Any] = [
            kIOHIDVendorIDKey as String: Self.vendorID,
            kIOHIDProductIDKey as String: Self.productID,
            kIOHIDPrimaryUsagePageKey as String: Self.usagePage,
        ]
        IOHIDManagerSetDeviceMatching(mgr, match as CFDictionary)

        var devices = IOHIDManagerCopyDevices(mgr) as? Set<IOHIDDevice>
        if devices == nil || devices!.isEmpty {
            let mgrRet = IOHIDManagerOpen(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
            if mgrRet == kIOReturnSuccess {
                openedMgr = true
            }
            devices = IOHIDManagerCopyDevices(mgr) as? Set<IOHIDDevice>
        }

        guard let dev = devices?.first else {
            if openedMgr {
                IOHIDManagerClose(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
            }
            throw StatusHIDError.notFound
        }

        let devOpen = IOHIDDeviceOpen(dev, IOOptionBits(kIOHIDOptionsTypeNone))
        guard devOpen == kIOReturnSuccess else {
            if openedMgr {
                IOHIDManagerClose(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
            }
            throw StatusHIDError.openFailed(devOpen)
        }

        lock.lock()
        closing = false
        received.removeAll()
        lock.unlock()

        let sem = DispatchSemaphore(value: 0)
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDDeviceRegisterInputReportCallback(dev, inputBuf, Self.bufSize, { context, _, _, _, _, report, length in
            guard let context, length > 0 else { return }
            let me = Unmanaged<ReadOnlyHID>.fromOpaque(context).takeUnretainedValue()
            me.lock.lock()
            let isClosing = me.closing
            me.lock.unlock()
            if isClosing { return }

            let cipher = Array(UnsafeBufferPointer(start: report, count: length))
            let body = (cipher.first == 0x55 && cipher.count > 1) ? Array(cipher.dropFirst()) : cipher
            let plain = StatusFrame.decodeVendorFrame(body)
            me.lock.lock()
            if !me.closing {
                me.received.append(plain)
            }
            me.lock.unlock()
        }, ctx)

        IOHIDDeviceSetDispatchQueue(dev, queue)
        IOHIDDeviceSetCancelHandler(dev) {
            sem.signal()
        }
        IOHIDDeviceActivate(dev)

        self.manager = mgr
        self.managerOpened = openedMgr
        self.device = dev
        self.deviceActivated = true
        self.cancelSemaphore = sem
    }

    func close() {
        lock.lock()
        closing = true
        received.removeAll()
        lock.unlock()

        if let dev = device {
            if deviceActivated {
                IOHIDDeviceCancel(dev)
                if let sem = cancelSemaphore {
                    _ = sem.wait(timeout: .now() + 0.25)
                }
                deviceActivated = false
            }
            IOHIDDeviceClose(dev, IOOptionBits(kIOHIDOptionsTypeNone))
            device = nil
        }
        cancelSemaphore = nil

        if let mgr = manager {
            if managerOpened {
                IOHIDManagerClose(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
                managerOpened = false
            }
            manager = nil
        }
    }

    private func clearReceived() {
        lock.lock()
        received.removeAll()
        lock.unlock()
    }

    private func drain() -> [[UInt8]] {
        lock.lock()
        defer { lock.unlock() }
        return received
    }

    /// Sends one allowlisted read-only GET request and waits up to `timeout` seconds for the matching reply.
    func request(_ query: ReadOnlyQuery, timeout: TimeInterval) throws -> [UInt8]? {
        guard let dev = device else { throw StatusHIDError.notFound }
        let hdr = query.header
        clearReceived()

        let frame = StatusFrame.sentReadOnlyFrame(b0: hdr.b0, b1: hdr.b1, b2: hdr.b2, payload: hdr.payload)
        let buf: [UInt8] = [UInt8(Self.reportID)] + frame
        let ret = buf.withUnsafeBufferPointer {
            IOHIDDeviceSetReport(dev, kIOHIDReportTypeOutput, Self.reportID, $0.baseAddress!, buf.count)
        }
        guard ret == kIOReturnSuccess else {
            throw StatusHIDError.sendFailed(ret)
        }

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            for p in drain() where p.count >= 4 && (p[0] & 0x80) != 0 && p[1] == hdr.b1 && p[2] == hdr.b2 {
                return Array(p.dropFirst(4))
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return nil
    }
}

// MARK: - JSON Output

private func printJSON(_ object: [String: Any]) {
    if let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
       let str = String(data: data, encoding: .utf8) {
        print(str)
    } else {
        print("{\"state\":\"error\",\"error\":\"json_encode_failed\"}")
    }
}

// MARK: - CLI Entrypoint

private func runPresence() {
    printJSON(["receiverPresent": ReadOnlyHID.devicePresent()])
}

private func buildWheelStatus(slot4: [String]?, slot5: [String]?) -> [String: Any] {
    let expected4 = ["Scroll5"]
    let expected5 = ["Scroll6"]
    guard let s4 = slot4, let s5 = slot5 else {
        return [
            "status": "read_failed",
            "mismatch": false,
            "reason": "read_failed",
            "slot4": slot4 ?? NSNull(),
            "slot5": slot5 ?? NSNull(),
            "expectedSlot4": expected4,
            "expectedSlot5": expected5,
        ]
    }
    if s4 == expected4 && s5 == expected5 {
        return [
            "status": "ok",
            "mismatch": false,
            "reason": "expected",
            "slot4": s4,
            "slot5": s5,
            "expectedSlot4": expected4,
            "expectedSlot5": expected5,
        ]
    }
    let reason: String
    if s4 == ["Scroll6"] && s5 == ["Scroll5"] {
        reason = "factory_swapped"
    } else if s4.isEmpty && s5.isEmpty {
        reason = "cleared_or_default"
    } else {
        reason = "unexpected_binding"
    }
    return [
        "status": "mismatched",
        "mismatch": true,
        "reason": reason,
        "slot4": s4,
        "slot5": s5,
        "expectedSlot4": expected4,
        "expectedSlot5": expected5,
    ]
}

private func runQuery(timeoutMs: Int) {
    if !ReadOnlyHID.devicePresent() {
        printJSON([
            "receiverPresent": false,
            "keypadResponding": false,
            "state": "receiver_unplugged",
            "wheel": [
                "status": "unplugged",
                "mismatch": false,
                "reason": "receiver_unplugged",
                "expectedSlot4": ["Scroll5"],
                "expectedSlot5": ["Scroll6"],
            ],
        ])
        return
    }

    let hid = ReadOnlyHID()
    defer { hid.close() }

    do {
        try hid.open()
    } catch {
        printJSON([
            "receiverPresent": true,
            "keypadResponding": false,
            "state": "error",
            "error": "\(error)",
            "wheel": [
                "status": "error",
                "mismatch": false,
                "reason": "hid_open_failed",
                "expectedSlot4": ["Scroll5"],
                "expectedSlot5": ["Scroll6"],
            ],
        ])
        return
    }

    let batteryTimeout = Double(max(50, min(5000, timeoutMs))) / 1000.0
    let subTimeout = min(0.30, max(0.15, batteryTimeout * 0.6))

    do {
        if let battData = try hid.request(.batteryFull, timeout: batteryTimeout),
           let batt = StatusResponses.parseBatteryFull(battData) {
            let fw: Any
            if let fwData = try? hid.request(.version, timeout: subTimeout),
               let parsedFw = StatusResponses.parseVersion(fwData) {
                fw = parsedFw
            } else {
                fw = NSNull()
            }

            // Bounded read-only wheel assignment readback (GET 06 50 slots 4 & 5 only).
            let slot4: [String]?
            if let s4Data = try? hid.request(.wheelSlot4, timeout: subTimeout) {
                slot4 = StatusResponses.parseShortcut(s4Data)
            } else {
                slot4 = nil
            }
            Thread.sleep(forTimeInterval: 0.02)
            let slot5: [String]?
            if let s5Data = try? hid.request(.wheelSlot5, timeout: subTimeout) {
                slot5 = StatusResponses.parseShortcut(s5Data)
            } else {
                slot5 = nil
            }
            let wheel = buildWheelStatus(slot4: slot4, slot5: slot5)

            printJSON([
                "receiverPresent": true,
                "keypadResponding": true,
                "state": "awake",
                "batteryPercent": batt.percent,
                "voltageMv": batt.voltageMv,
                "charging": batt.charging,
                "firmware": fw,
                "wheel": wheel,
            ])
            return
        }

        // Timed out without waking keypad: read dongle firmware only (never wake or query wheel).
        let dongleFw: Any
        if let dfwData = try? hid.request(.dongleVersion, timeout: 0.25),
           let parsedDfw = StatusResponses.parseVersion(dfwData) {
            dongleFw = parsedDfw
        } else {
            dongleFw = NSNull()
        }
        printJSON([
            "receiverPresent": true,
            "keypadResponding": false,
            "state": "asleep",
            "dongleFirmware": dongleFw,
            "wheel": [
                "status": "asleep",
                "mismatch": false,
                "reason": "keypad_asleep",
                "expectedSlot4": ["Scroll5"],
                "expectedSlot5": ["Scroll6"],
            ],
        ])
    } catch {
        printJSON([
            "receiverPresent": true,
            "keypadResponding": false,
            "state": "error",
            "error": "\(error)",
            "wheel": [
                "status": "error",
                "mismatch": false,
                "reason": "query_failed",
                "expectedSlot4": ["Scroll5"],
                "expectedSlot5": ["Scroll6"],
            ],
        ])
    }
}

private func parseTimeoutMs(_ args: [String]) -> Int {
    var i = 0
    while i < args.count {
        if args[i] == "--timeout-ms", i + 1 < args.count, let v = Int(args[i + 1]) {
            return max(50, min(5000, v))
        }
        i += 1
    }
    return 450
}

let args = Array(CommandLine.arguments.dropFirst())
switch args.first {
case "presence":
    runPresence()
case "query":
    runQuery(timeoutMs: parseTimeoutMs(Array(args.dropFirst())))
default:
    fputs("Usage: vk-status <presence | query [--timeout-ms 450]>\n", stderr)
    exit(2)
}
