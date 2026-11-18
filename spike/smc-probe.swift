#!/usr/bin/env swift
// SMC probe — M0 spike for SystemMonitor (no sudo required).
// Opens the AppleSMC user client, enumerates all keys at runtime, reads every
// float ("flt ") key, prints CPU/GPU die temps + PSTR power + OS thermal
// pressure. Protocol transcribed from matti/power src/samplers/thermal.rs
// (itself from macmon's sources.rs): IOConnectCallStructMethod(conn, 2, ...);
// data8: 8 = key-by-index, 9 = key-info, 5 = read-value; result != 0 fails
// (132 = key not found). Nothing is hardcoded per chip.

import Darwin
import Foundation
import IOKit

// MARK: - SMC FFI structs — must match macmon's C layout byte-for-byte (80 B)

// SMCKeyInfo is a plain value type for the read API only. SMCKeyData itself is
// fully flat (scalars + explicit padding): Swift places nested struct members
// by content size, which would shift result/data8 off their C offsets.
struct SMCKeyInfo { var dataSize: UInt32 = 0; var dataType: UInt32 = 0; var dataAttributes: UInt8 = 0 }

struct SMCKeyData {
    var key: UInt32 = 0                 // @0
    var versMajor: UInt8 = 0            // @4
    var versMinor: UInt8 = 0            // @5
    var versBuild: UInt8 = 0            // @6
    var versReserved: UInt8 = 0         // @7
    var versRelease: UInt16 = 0         // @8
    var padV: UInt16 = 0                // @10 (C pads vers to 8)
    var plimitVersion: UInt16 = 0       // @12
    var plimitLength: UInt16 = 0        // @14
    var cpuPLimit: UInt32 = 0           // @16
    var gpuPLimit: UInt32 = 0           // @20
    var memPLimit: UInt32 = 0           // @24
    var keyInfoDataSize: UInt32 = 0     // @28
    var keyInfoDataType: UInt32 = 0     // @32
    var keyInfoAttributes: UInt8 = 0    // @36
    var pad1: UInt8 = 0                 // @37 (C pads keyInfo to 12)
    var pad2: UInt8 = 0                 // @38
    var pad3: UInt8 = 0                 // @39
    var result: UInt8 = 0               // @40
    var status: UInt8 = 0               // @41
    var data8: UInt8 = 0                // @42
    var pad4: UInt8 = 0                 // @43
    var data32: UInt32 = 0              // @44
    var bytesW0: UInt64 = 0             // @48
    var bytesW1: UInt64 = 0             // @56
    var bytesW2: UInt64 = 0             // @64
    var bytesW3: UInt64 = 0             // @72
}

// Runtime layout guard — catches FFI drift before the first kernel call.
assert(MemoryLayout<SMCKeyData>.size == 80, "SMCKeyData must be 80 bytes")
assert(MemoryLayout<SMCKeyData>.offset(of: \.key)! == 0)
assert(MemoryLayout<SMCKeyData>.offset(of: \.versMajor)! == 4)
assert(MemoryLayout<SMCKeyData>.offset(of: \.versRelease)! == 8)
assert(MemoryLayout<SMCKeyData>.offset(of: \.plimitVersion)! == 12)
assert(MemoryLayout<SMCKeyData>.offset(of: \.cpuPLimit)! == 16)
assert(MemoryLayout<SMCKeyData>.offset(of: \.keyInfoDataSize)! == 28)
assert(MemoryLayout<SMCKeyData>.offset(of: \.result)! == 40)
assert(MemoryLayout<SMCKeyData>.offset(of: \.status)! == 41)
assert(MemoryLayout<SMCKeyData>.offset(of: \.data8)! == 42)
assert(MemoryLayout<SMCKeyData>.offset(of: \.pad4)! == 43)
assert(MemoryLayout<SMCKeyData>.offset(of: \.data32)! == 44)
assert(MemoryLayout<SMCKeyData>.offset(of: \.bytesW0)! == 48)
assert(MemoryLayout<SMCKeyData>.offset(of: \.bytesW3)! == 72)

func fourCC(_ s: String) -> UInt32 {
    var v: UInt32 = 0
    for b in Array(s.utf8).prefix(4) { v = (v << 8) | UInt32(b) }
    return v
}
let kTypeFlt = fourCC("flt ") // 0x666C7420

func keyName(_ k: UInt32) -> String? {
    let b = [UInt8((k >> 24) & 0xFF), UInt8((k >> 16) & 0xFF), UInt8((k >> 8) & 0xFF), UInt8(k & 0xFF)]
    return String(bytes: b, encoding: .ascii)
}

let smcMasterPort: mach_port_t = 0 // kIOMasterPortDefault == MACH_PORT_NULL; literal to avoid SDK drift

enum SMCError: Error, CustomStringConvertible {
    case noService, noEndpoint
    var description: String {
        switch self {
        case .noService: return "AppleSMC service not found"
        case .noEndpoint: return "AppleSMCKeysEndpoint not openable"
        }
    }
}

final class SMC {
    let conn: io_connect_t

    init() throws {
        let match = IOServiceMatching("AppleSMC")
        var iter: io_iterator_t = 0
        defer { IOObjectRelease(iter) }
        guard IOServiceGetMatchingServices(smcMasterPort, match, &iter) == KERN_SUCCESS
        else { throw SMCError.noService }
        var opened: io_connect_t = 0
        while true {
            let service = IOIteratorNext(iter)
            if service == 0 { break }
            var name = [Int8](repeating: 0, count: 128)
            let isEndpoint = IORegistryEntryGetName(service, &name) == KERN_SUCCESS
                && String(cString: name) == "AppleSMCKeysEndpoint"
            if isEndpoint {
                var c: io_connect_t = 0
                let kr = IOServiceOpen(service, mach_task_self_, 0, &c)
                IOObjectRelease(service)
                if kr == KERN_SUCCESS { opened = c; break }
            } else {
                IOObjectRelease(service)
            }
        }
        guard opened != 0 else { throw SMCError.noEndpoint }
        conn = opened
    }

    deinit { if conn != 0 { IOServiceClose(conn) } }

    /// One IOConnectCallStructMethod(conn, 2, ...) round-trip. nil on any failure (incl. result 132).
    func call(_ input: SMCKeyData) -> SMCKeyData? {
        var output = SMCKeyData()
        var outLen = MemoryLayout<SMCKeyData>.size
        let kr = withUnsafeBytes(of: input) { ip in
            withUnsafeMutablePointer(to: &output) { op in
                IOConnectCallStructMethod(conn, 2, ip.baseAddress!, MemoryLayout<SMCKeyData>.size, op, &outLen)
            }
        }
        guard kr == KERN_SUCCESS, output.result == 0 else { return nil }
        return output
    }

    func keyCount() -> UInt32? {
        guard let d = readValue(fourCC("#KEY")) else { return nil }
        let raw = UInt32(truncatingIfNeeded: d.data.bytesW0) // memory bytes[0..4] as LE u32 on arm64
        let be = raw.bigEndian                            // SMC stores the count big-endian
        return (50...4000).contains(be) ? be : raw
    }

    func keyAt(_ index: UInt32) -> String? {
        var in_ = SMCKeyData(); in_.data8 = 8; in_.data32 = index
        guard let out = call(in_) else { return nil }
        return keyName(out.key)
    }

    func keyInfo(_ key: UInt32) -> SMCKeyInfo? {
        var in_ = SMCKeyData(); in_.key = key; in_.data8 = 9
        guard let out = call(in_) else { return nil }
        return SMCKeyInfo(dataSize: out.keyInfoDataSize, dataType: out.keyInfoDataType, dataAttributes: out.keyInfoAttributes)
    }

    func readValue(_ key: UInt32) -> (info: SMCKeyInfo, data: SMCKeyData)? {
        guard let info = keyInfo(key) else { return nil }
        var in_ = SMCKeyData(); in_.key = key; in_.data8 = 5; in_.keyInfoDataSize = info.dataSize; in_.keyInfoDataType = info.dataType; in_.keyInfoAttributes = info.dataAttributes
        guard let out = call(in_) else { return nil }
        return (info, out)
    }

    func readFlt(_ key: UInt32) -> Float? {
        guard let r = readValue(key), r.info.dataType == kTypeFlt, r.info.dataSize >= 4 else { return nil }
        let v = Float(bitPattern: UInt32(truncatingIfNeeded: r.data.bytesW0)) // f32 LE on arm64
        return v.isFinite ? v : nil
    }
}

// notify(3) is not in the Swift Darwin overlay on this SDK — bind directly.
@_silgen_name("notify_register_check")
func _notifyRegisterCheck(_ name: UnsafePointer<CChar>?, _ token: UnsafeMutablePointer<Int32>?) -> Int32
@_silgen_name("notify_get_state")
func _notifyGetState(_ token: Int32, _ value: UnsafeMutablePointer<Int64>?) -> Int32

func thermalPressure() -> Int64? {
    var token: Int32 = 0
    let kr = _notifyRegisterCheck("com.apple.system.thermalpressurelevel", &token)
    guard kr == 0, token >= 0 else { return nil }
    var state: Int64 = 0
    if _notifyGetState(token, &state) == 0 { return state }
    return nil
}

func fmt(_ v: Float?) -> String { v.map { String(format: "%.1f", $0) } ?? "n/a" }

setvbuf(stdout, nil, 2 /* _IOLBF */, 0) // line-buffered: don't lose prints on crash
do {
    let smc = try SMC()
    print("== SMC probe (AppleSMCKeysEndpoint, no sudo) ==")
    guard let count = smc.keyCount() else { fatalError("#KEY unreadable") }
    print("key count: \(count)")

    var floats: [(String, Float)] = []
    for i in 0..<count {
        guard let name = smc.keyAt(i), let v = smc.readFlt(fourCC(name)) else { continue }
        floats.append((name, v))
    }
    print("float keys: \(floats.count)")

    let cpu = floats.filter { ($0.0.hasPrefix("Tp") || $0.0.hasPrefix("Te") || $0.0.hasPrefix("Ts")) && (0.0...130.0).contains($0.1) }.map(\.1)
    let gpu = floats.filter { $0.0.hasPrefix("Tg") && (0.0...130.0).contains($0.1) }.map(\.1)

    print("--- die temps ---")
    if cpu.isEmpty { print("CPU: no plausible Tp/Te/Ts float keys in 0...130 C") }
    else { print(String(format: "CPU: max %.1f C, mean %.2f C (%d sensors)", cpu.max()!, cpu.reduce(Float(0), +) / Float(cpu.count), cpu.count)) }
    if gpu.isEmpty { print("GPU: no plausible Tg float keys in 0...130 C") }
    else { print(String(format: "GPU: max %.1f C (%d sensors)", gpu.max()!, gpu.count)) }

    let pstr = smc.readFlt(fourCC("PSTR"))
    print("PSTR (system power): \(fmt(pstr)) W")

    if let p = thermalPressure() { print("thermal pressure level: \(p)") } else { print("thermal pressure: unavailable") }

    print("--- all float keys ---")
    // No %s with Swift String — CVarArg bridges it as an ObjC pointer and segfaults.
    for (n, v) in floats.sorted(by: { $0.0 < $1.0 }) {
        print("\(n.padding(toLength: 8, withPad: " ", startingAt: 0)) \(String(format: "%8.2f", v))")
    }
} catch {
    FileHandle.standardError.write("SMC probe failed: \(error)\n".data(using: .utf8)!)
    exit(1)
}

