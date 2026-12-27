import Foundation
import Darwin

// notify(3) is not in the Swift Darwin overlay on this SDK — bind directly.
@_silgen_name("notify_register_check")
func _notifyRegisterCheck(_ name: UnsafePointer<CChar>?, _ token: UnsafeMutablePointer<Int32>?) -> Int32
@_silgen_name("notify_get_state")
func _notifyGetState(_ token: Int32, _ value: UnsafeMutablePointer<Int64>?) -> Int32
@_silgen_name("notify_cancel")
func _notifyCancel(_ token: Int32) -> Int32

/// OSThermalPressureLevel on macOS (0 nominal, 1 moderate, 2 heavy, 3 trapping, 4 sleeping).
func osThermalPressure() -> Int64? {
    var token: Int32 = 0
    let kr = _notifyRegisterCheck("com.apple.system.thermalpressurelevel", &token)
    guard kr == 0, token >= 0 else { return nil }
    defer { _ = _notifyCancel(token) }
    var state: Int64 = 0
    if _notifyGetState(token, &state) == 0 { return state }
    return nil
}

/// Die temps + system power from the AppleSMC user client. Temp keys are
/// enumerated once at first sample; per-sample reads touch only the cached
/// ~50 keys (Tp/Te/Ts = CPU, Tg = GPU, PSTR = total system power).
public final class SMCCollector: Collector {
    public let name = "smc"
    public let interval: TimeInterval = 2.0

    private var client: SMCClient?
    private var tempKeys: [String] = []
    private var enumerated = false

    public init() {}

    public func sample() -> Metrics? {
        if !enumerated {
            do {
                let c = try SMCClient()
                let keys = c.enumerateTempKeys()
                client = c
                tempKeys = keys
                enumerated = !keys.isEmpty
            } catch {
                return nil
            }
        }
        guard let c = client else { return nil }

        var cpu: [Float] = [], gpu: [Float] = []
        for n in tempKeys where n != "PSTR" {
            // macmon parity (metrics.rs): "Ts*P" keys don't follow CPU load — skip them.
            if n.hasPrefix("Ts") && n.hasSuffix("P") { continue }
            // Validity window matches macmon's is_valid_temp (>10, <=150): when the GPU power
            // domain drops to idle its Tg sensors report ~5 C and must be discarded — with no
            // valid readings left we omit the gpu_temp keys (macmon emits null; plan §5).
            guard let v = c.readFlt(n), v > 10.0 && v <= 150.0 else { continue }
            if n.hasPrefix("Tg") { gpu.append(v) } else { cpu.append(v) }
        }

        var m: Metrics = [:]
        if !cpu.isEmpty {
            m["cpu_temp_avg_c"] = .num(rounded(Double(cpu.reduce(0, +)) / Double(cpu.count)))
            m["cpu_temp_max_c"] = .num(rounded(Double(cpu.max()!)))
        }
        if !gpu.isEmpty {
            m["gpu_temp_avg_c"] = .num(rounded(Double(gpu.reduce(0, +)) / Double(gpu.count)))
            m["gpu_temp_max_c"] = .num(rounded(Double(gpu.max()!)))
        }
        if let pstr = c.readFlt("PSTR") { m["system_power_watts"] = .num(rounded(Double(pstr), 1)) }
        if let level = osThermalPressure() { m["thermal_pressure_level"] = .num(Double(level)) }
        return m.isEmpty ? nil : m
    }
}
