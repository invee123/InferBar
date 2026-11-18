import Darwin

// Probe proc_pid_rusage semantics on this machine: does it write an 8-byte
// pointer into &rp (kernel-allocated, caller frees), or fill a struct in place?
// rp lives inside a padded heap buffer so any over-write is observable, not fatal.
var pad = [UInt8](repeating: 0xAB, count: 512)
let kr: Int32 = pad.withUnsafeMutableBytes { raw -> Int32 in
    let base = raw.baseAddress!
    // Place rp at offset 256 (middle of the buffer).
    let rpPtr = UnsafeMutableRawPointer(base + 256).assumingMemoryBound(to: UnsafeMutableRawPointer?.self)
    rpPtr.pointee = nil
    let pid = getpid() // our own process: guaranteed success path
    print("pid=\(pid)")
    return proc_pid_rusage(pid, RUSAGE_INFO_V4, rpPtr)
}
print("kr=\(kr)")

// Dump what's around offset 256 after the call.
pad.withUnsafeBytes { raw in
    let bytes = Array(raw[248..<368])
    for i in stride(from: 0, to: bytes.count, by: 16) {
        var line = "  \(248+i): "
        for b in bytes[i..<min(i+16, bytes.count)] {
            line += String(b, radix: 16).leftPad(toLength: 2, withPad: "0") + " "
        }
        print(line)
    }
}

// Interpret the 8 bytes at offset 256 as a pointer; if non-nil, read rusage_info_v4 from it.
let rpVal = pad.withUnsafeBytes { raw -> UInt64 in
    let p = raw.baseAddress!.advanced(by: 256).assumingMemoryBound(to: UInt64.self)
    return p.pointee
}
print("rp_value=0x\(String(rpVal, radix: 16))")
if rpVal != 0, rpVal < (1 << 48) {
    if let riPtr = UnsafeMutableRawPointer(bitPattern: Int(rpVal)) {
        let ri = riPtr.assumingMemoryBound(to: rusage_info_v4.self).pointee
        print("via-pointer: phys_footprint=\(ri.ri_phys_footprint) resident=\(ri.ri_resident_size)")
    }
}

extension String {
    func leftPad(toLength length: Int, withPad padCharacter: Character) -> String {
        let padding = String(repeating: String(padCharacter), count: max(0, length - count))
        return padding + self
    }
}
