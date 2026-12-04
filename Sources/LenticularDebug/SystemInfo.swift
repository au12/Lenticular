import Foundation
import LenticularCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Facts about the machine and the process, for the session record and resource samples.
public enum SystemInfo {
    public static func environment() -> [String: TelemetryValue] {
        var e: [String: TelemetryValue] = [:]
        let info = Bundle.main.infoDictionary ?? [:]
        e["app_version"] = .string(info["CFBundleShortVersionString"] as? String ?? "dev")
        e["app_build"] = .string(info["CFBundleVersion"] as? String ?? "dev")
        e["os"] = .string(ProcessInfo.processInfo.operatingSystemVersionString)
        e["cores"] = .int(ProcessInfo.processInfo.activeProcessorCount)
        e["ram_gb"] = .double((Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824 * 10).rounded() / 10)
        e["locale"] = .string(Locale.current.identifier)
        #if arch(arm64)
        e["arch"] = "arm64"
        #elseif arch(x86_64)
        e["arch"] = "x86_64"
        #endif
        #if os(macOS)
        e["model"] = .string(sysctlString("hw.model") ?? "?")
        e["cpu"] = .string(sysctlString("machdep.cpu.brand_string") ?? "?")
        if let p = sysctlInt("hw.perflevel0.physicalcpu") { e["performance_cores"] = .int(p) }
        if let p = sysctlInt("hw.perflevel1.physicalcpu") { e["efficiency_cores"] = .int(p) }
        e["rosetta"] = .bool(sysctlInt("sysctl.proc_translated") == 1)
        #else
        if let cpu = try? String(contentsOfFile: "/proc/cpuinfo", encoding: .utf8),
           let line = cpu.split(separator: "\n").first(where: { $0.hasPrefix("model name") }) {
            e["cpu"] = .string(line.split(separator: ":").last.map { $0.trimmingCharacters(in: .whitespaces) } ?? "?")
        }
        #endif
        return e
    }

    public static func sample() -> [String: TelemetryValue] {
        var s: [String: TelemetryValue] = [:]
        if let r = residentMB() { s["rss_mb"] = .double((r * 10).rounded() / 10) }
        if let t = threadCount() { s["threads"] = .int(t) }
        #if os(macOS)
        let thermal: String
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: thermal = "nominal"
        case .fair: thermal = "fair"
        case .serious: thermal = "serious"
        case .critical: thermal = "critical"
        @unknown default: thermal = "unknown"
        }
        s["thermal"] = .string(thermal)
        s["low_power"] = .bool(ProcessInfo.processInfo.isLowPowerModeEnabled)
        #endif
        let home = URL(fileURLWithPath: NSHomeDirectory())
        #if os(macOS)
        if let v = try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let free = v.volumeAvailableCapacityForImportantUsage {
            s["disk_free_gb"] = .double((Double(free) / 1_073_741_824 * 10).rounded() / 10)
        }
        #else
        if let attrs = try? FileManager.default.attributesOfFileSystem(forPath: home.path),
           let free = attrs[.systemFreeSize] as? NSNumber {
            s["disk_free_gb"] = .double((free.doubleValue / 1_073_741_824 * 10).rounded() / 10)
        }
        #endif
        return s
    }

    /// User + system CPU seconds used by this process.
    public static func cpuSeconds() -> Double {
        var u = rusage()
        #if canImport(Glibc)
        getrusage(__rusage_who_t(RUSAGE_SELF.rawValue), &u)
        #else
        getrusage(RUSAGE_SELF, &u)
        #endif
        return Double(u.ru_utime.tv_sec) + Double(u.ru_utime.tv_usec) / 1e6 + Double(u.ru_stime.tv_sec) + Double(u.ru_stime.tv_usec) / 1e6
    }

    public static func residentMB() -> Double? {
        #if os(macOS)
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        guard kr == KERN_SUCCESS else { return nil }
        return Double(info.phys_footprint) / 1_048_576
        #else
        guard let s = try? String(contentsOfFile: "/proc/self/statm", encoding: .utf8) else { return nil }
        let parts = s.split(separator: " ")
        guard parts.count > 1, let pages = Double(parts[1]) else { return nil }
        return pages * Double(sysconf(Int32(_SC_PAGESIZE))) / 1_048_576
        #endif
    }

    public static func threadCount() -> Int? {
        #if os(macOS)
        var threads: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &threads, &count) == KERN_SUCCESS, let t = threads else { return nil }
        vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: t)), vm_size_t(Int(count) * MemoryLayout<thread_t>.stride))
        return Int(count)
        #else
        guard let s = try? String(contentsOfFile: "/proc/self/status", encoding: .utf8),
              let line = s.split(separator: "\n").first(where: { $0.hasPrefix("Threads:") }) else { return nil }
        return Int(line.split(separator: ":").last?.trimmingCharacters(in: .whitespaces) ?? "")
        #endif
    }

    #if os(macOS)
    static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
        return String(cString: buf)
    }

    static func sysctlInt(_ name: String) -> Int? {
        var v: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname(name, &v, &size, nil, 0) == 0 else { return nil }
        return Int(v)
    }
    #endif
}

// MARK: fatal signals

private var crashPath = [CChar](repeating: 0, count: 1024)
private var crashHeader = [CChar](repeating: 0, count: 256)

/// Writes a backtrace for fatal signals (Swift traps, bad memory access) and uncaught
/// Objective-C exceptions into the debug folder, then lets the process die as it would have.
enum CrashCatcher {
    static var installed = false

    static func install(directory: URL, sessionID: String) {
        guard !installed else { return }
        installed = true
        let path = directory.appendingPathComponent("crash-\(sessionID).txt").path
        _ = path.withCString { strncpy(&crashPath, $0, 1023) }
        let header = "Lenticular fatal signal, session \(sessionID)\n"
        _ = header.withCString { strncpy(&crashHeader, $0, 255) }
        for sig in [SIGSEGV, SIGBUS, SIGILL, SIGFPE, SIGABRT, SIGTRAP] {
            signal(sig, crashHandler)
        }
        #if canImport(ObjectiveC)
        NSSetUncaughtExceptionHandler { exception in
            let text = "Uncaught exception \(exception.name.rawValue): \(exception.reason ?? "")\n" + exception.callStackSymbols.joined(separator: "\n")
            let url = DebugRecorder.shared.directory.appendingPathComponent("crash-\(DebugRecorder.shared.sessionID)-exception.txt")
            try? text.write(to: url, atomically: true, encoding: .utf8)
        }
        #endif
    }
}

private func crashHandler(_ sig: Int32) {
    let fd = open(&crashPath, O_WRONLY | O_CREAT | O_APPEND, 0o644)
    if fd >= 0 {
        _ = write(fd, &crashHeader, strlen(&crashHeader))
        var buf = [CChar](repeating: 0, count: 32)
        let msg = "signal "
        _ = msg.withCString { write(fd, $0, strlen($0)) }
        var n = Int(sig), i = 30
        repeat { buf[i] = CChar(48 + n % 10); n /= 10; i -= 1 } while n > 0 && i > 0
        _ = buf.withUnsafeBufferPointer { b in write(fd, b.baseAddress! + i + 1, 30 - i) }
        _ = "\n".withCString { write(fd, $0, 1) }
        #if canImport(Darwin)
        var frames = [UnsafeMutableRawPointer?](repeating: nil, count: 128)
        let count = backtrace(&frames, 128)
        backtrace_symbols_fd(&frames, count, fd)
        #endif
        close(fd)
    }
    signal(sig, SIG_DFL)
    raise(sig)
}
