import Darwin

// What units are proc_taskinfo.pti_total_user/system in?
// Spin exactly one core for 1s of wall time, compare the pti delta against
// mach_absolute_time ticks (converted via mach_timebase_info).

var tb = mach_timebase_info_data_t()
mach_timebase_info(&tb)
print("timebase: \(tb.numer)/\(tb.denom)")

func myTicks() -> UInt64 {
    var ti = proc_taskinfo()
    let kr = proc_pidinfo(getpid(), PROC_PIDTASKINFO, 0, &ti, Int32(MemoryLayout<proc_taskinfo>.size))
    precondition(kr == MemoryLayout<proc_taskinfo>.size)
    return ti.pti_total_user &+ ti.pti_total_system
}

let t0 = myTicks()
// Burn one core for exactly 1s of wall time (mach ticks -> ns via timebase).
let start = mach_absolute_time()
let oneSecondInMachTicks = UInt64(1_000_000_000) * UInt64(tb.denom) / UInt64(tb.numer)
while mach_absolute_time() - start < oneSecondInMachTicks {}
let t1 = myTicks()

let dticks = t1 &- t0
print("pti delta for 1s single-core spin: \(dticks)")
print("mach ticks in that same second:   \(oneSecondInMachTicks)")
let ratio = Double(dticks) / Double(oneSecondInMachTicks)
print("ratio (pti/mach): \(ratio)")
if abs(ratio - 1.0) < 0.05 { print("=> pti is in mach absolute time units; convert with mach_timebase_info") }
else if abs(ratio * 1e3 - 1.0) < 0.05 { print("=> pti is in milliseconds") }
else if abs(ratio * 1e6 - 1.0) < 0.05 { print("=> pti is in microseconds") }
