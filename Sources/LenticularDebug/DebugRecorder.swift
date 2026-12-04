import Foundation
import LenticularCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Debug mode: detailed local telemetry for finding what fails, what is slow, and where memory
/// and time go. Modelled on Hyperfocal's debug mode.
///
/// Off, every hook in the engine is one nil check (`Diagnostics.sink`). On:
/// - log lines grouped by the line of code they come from, with counts and the latest message;
/// - events (each stage, each frame decision, every export) and timers with percentiles;
/// - a resource sample every few seconds (memory, CPU, threads, thermal state, disk);
/// - the previous session's unclean end (crash, force quit, out of memory) and fatal signals;
/// - everything in capped NDJSON files under Application Support/Lenticular/Debug.
///
/// "Export Diagnostics" writes it all, plus macOS crash reports, into one .zip to send.
///
/// To remove debug mode entirely: delete this target, its line in Package.swift, and the two
/// lines in the app that reference `DebugSupport`.
public final class DebugRecorder: DiagnosticsSink, @unchecked Sendable {
    public static let shared = DebugRecorder()

    public let sessionID: String
    public let started = Date()
    public private(set) var directory: URL
    public var maxBytes: Int = 256 << 20
    public var keepDays: Int = 21
    public var traceLevel: LogLevel = .debug
    /// Extra environment facts (GPU name, app settings) added by the app.
    public var environment: [String: TelemetryValue] = [:]

    private let lock = NSLock()
    private var file: FileHandle?
    private var fileURL: URL?
    private var bytesWritten = 0
    private var pending = Data()
    private var lastFlush = Date()
    private var sampler: DispatchSourceTimer?
    private(set) var previousSession: [String: TelemetryValue]?

    // aggregates for the live view and the summary
    public struct LogSite: Sendable { public var site: String; public var level: LogLevel; public var count: Int; public var last: String; public var lastAt: Date }
    public struct Timer: Sendable { public var name: String; public var count: Int; public var total: Double; public var max: Double; public var samples: [Double] }
    private var sites: [String: LogSite] = [:]
    private var timers: [String: Timer] = [:]
    private var recentEvents: [(Date, String, [String: TelemetryValue])] = []
    private var lastSample: [String: TelemetryValue] = [:]
    private var peakRSS: Double = 0

    init() {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        sessionID = f.string(from: Date()) + "-" + String(ProcessInfo.processInfo.processIdentifier)
        directory = DebugRecorder.defaultDirectory()
    }

    public static func defaultDirectory() -> URL {
        #if os(macOS)
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("Lenticular/Debug", isDirectory: true)
        #else
        return URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".lenticular/debug", isDirectory: true)
        #endif
    }

    public var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return file != nil }

    // MARK: lifecycle

    /// Starts recording and installs the engine hook.
    public func start(directory dir: URL? = nil, sampleInterval: TimeInterval = 5) {
        lock.lock()
        if file != nil { lock.unlock(); return }
        if let d = dir { directory = d }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        prune()
        previousSession = readUncleanSession()
        let url = directory.appendingPathComponent("session-\(sessionID).ndjson")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        file = FileHandle(forWritingAtPath: url.path)
        fileURL = url
        writeLock()
        lock.unlock()

        Diagnostics.sink = self
        record(["type": "session", "phase": "start", "env": .object(SystemInfo.environment().merging(environment) { $1 })])
        if let p = previousSession {
            record(["type": "previous_unclean", "session": p["session"] ?? .null, "started": p["started"] ?? .null,
                    "last_event": p["last_event"] ?? .null])
        }
        CrashCatcher.install(directory: directory, sessionID: sessionID)
        startSampler(interval: sampleInterval)
    }

    /// Clean shutdown: flushes and removes the session lock.
    public func stop() {
        sampler?.cancel()
        sampler = nil
        record(["type": "session", "phase": "stop", "uptime_s": .double(Date().timeIntervalSince(started))])
        lock.lock()
        flushLocked()
        try? file?.close()
        file = nil
        try? FileManager.default.removeItem(at: lockURL)
        lock.unlock()
        if Diagnostics.sink === self { Diagnostics.sink = nil }
    }

    /// Deletes every telemetry file (and keeps recording into a fresh one when running).
    public func clear() {
        let running = isRunning
        if running { stop() }
        if let items = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            for u in items { try? FileManager.default.removeItem(at: u) }
        }
        lock.lock()
        sites.removeAll(); timers.removeAll(); recentEvents.removeAll(); bytesWritten = 0
        lock.unlock()
        if running { start() }
    }

    var lockURL: URL { directory.appendingPathComponent("running.lock") }

    private func writeLock() {
        let info: [String: TelemetryValue] = ["session": .string(sessionID), "started": .string(iso(started)),
                                              "pid": .int(Int(ProcessInfo.processInfo.processIdentifier))]
        if let d = try? JSONEncoder().encode(info) { try? d.write(to: lockURL) }
    }

    /// A lock left behind means the last session never reached `stop()`.
    private func readUncleanSession() -> [String: TelemetryValue]? {
        guard let d = try? Data(contentsOf: lockURL),
              var info = try? JSONDecoder().decode([String: TelemetryValue].self, from: d) else { return nil }
        if case .string(let s)? = info["session"] {
            let log = directory.appendingPathComponent("session-\(s).ndjson")
            if let text = try? String(contentsOf: log, encoding: .utf8) {
                let lines = text.split(separator: "\n").suffix(1)
                if let l = lines.first { info["last_event"] = .string(String(l.prefix(2000))) }
            }
        }
        return info
    }

    /// Keeps the folder under its byte and age budgets (oldest first).
    private func prune() {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]) else { return }
        let cutoff = Date().addingTimeInterval(-Double(keepDays) * 86400)
        var files = items.compactMap { u -> (URL, Date, Int)? in
            guard u.pathExtension == "ndjson" || u.pathExtension == "txt" else { return nil }
            let v = try? u.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            return (u, v?.contentModificationDate ?? .distantPast, v?.fileSize ?? 0)
        }.sorted { $0.1 < $1.1 }
        for f in files where f.1 < cutoff { try? fm.removeItem(at: f.0) }
        files.removeAll { $0.1 < cutoff }
        var total = files.reduce(0) { $0 + $1.2 }
        for f in files where total > maxBytes {
            try? fm.removeItem(at: f.0)
            total -= f.2
        }
    }

    // MARK: DiagnosticsSink

    public func log(_ level: LogLevel, _ message: String, file: String, line: Int) {
        guard level >= traceLevel else { return }
        let site = "\(file):\(line)"
        lock.lock()
        var s = sites[site] ?? LogSite(site: site, level: level, count: 0, last: "", lastAt: Date())
        s.count += 1; s.last = String(message.prefix(500)); s.lastAt = Date(); s.level = max(s.level, level)
        sites[site] = s
        lock.unlock()
        record(["type": "log", "level": .string(level.rawValue), "site": .string(site), "msg": .string(String(message.prefix(4000)))])
    }

    public func event(_ name: String, _ fields: [String: TelemetryValue]) {
        lock.lock()
        recentEvents.append((Date(), name, fields))
        if recentEvents.count > 400 { recentEvents.removeFirst(recentEvents.count - 400) }
        lock.unlock()
        record(["type": "event", "name": .string(name), "fields": .object(fields)])
    }

    public func measure(_ name: String, seconds: Double, fields: [String: TelemetryValue]) {
        lock.lock()
        var t = timers[name] ?? Timer(name: name, count: 0, total: 0, max: 0, samples: [])
        t.count += 1; t.total += seconds; t.max = max(t.max, seconds)
        if t.samples.count < 512 { t.samples.append(seconds) } else { t.samples[Int.random(in: 0..<512)] = seconds }
        timers[name] = t
        lock.unlock()
        var f = fields
        f["s"] = .double(seconds)
        record(["type": "timer", "name": .string(name), "fields": .object(f)])
    }

    // MARK: storage

    private func record(_ obj: [String: TelemetryValue]) {
        var o = obj
        o["ts"] = .string(iso(Date()))
        guard var line = try? JSONEncoder().encode(o) else { return }
        line.append(0x0A)
        lock.lock()
        defer { lock.unlock() }
        guard file != nil else { return }
        pending.append(line)
        bytesWritten += line.count
        if pending.count > 64 << 10 || Date().timeIntervalSince(lastFlush) > 1 { flushLocked() }
        if bytesWritten > maxBytes / 2 { rotateLocked() }
    }

    private func flushLocked() {
        guard !pending.isEmpty, let f = file else { return }
        try? f.write(contentsOf: pending)
        pending.removeAll(keepingCapacity: true)
        lastFlush = Date()
    }

    /// Starts a new file when one session grows past half the budget.
    private func rotateLocked() {
        flushLocked()
        try? file?.close()
        let url = directory.appendingPathComponent("session-\(sessionID)-\(Int(Date().timeIntervalSince1970)).ndjson")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        file = FileHandle(forWritingAtPath: url.path)
        fileURL = url
        bytesWritten = 0
        prune()
    }

    public func flush() { lock.lock(); flushLocked(); lock.unlock() }

    // MARK: sampling

    private func startSampler(interval: TimeInterval) {
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        t.schedule(deadline: .now() + 1, repeating: interval, leeway: .milliseconds(500))
        var lastCPU = SystemInfo.cpuSeconds()
        var lastAt = Date()
        t.setEventHandler { [weak self] in
            guard let self else { return }
            let now = Date()
            let cpu = SystemInfo.cpuSeconds()
            let dt = max(0.001, now.timeIntervalSince(lastAt))
            var s = SystemInfo.sample()
            s["cpu_pct"] = .double((cpu - lastCPU) / dt * 100)
            lastCPU = cpu; lastAt = now
            self.lock.lock()
            if case .double(let rss)? = s["rss_mb"] { self.peakRSS = max(self.peakRSS, rss) }
            s["peak_rss_mb"] = .double(self.peakRSS)
            self.lastSample = s
            self.lock.unlock()
            self.record(["type": "sample", "fields": .object(s)])
        }
        t.resume()
        sampler = t
    }

    // MARK: views for the UI and the report

    public struct Snapshot: Sendable {
        public var sites: [LogSite]
        public var timers: [(name: String, count: Int, mean: Double, p50: Double, p90: Double, max: Double)]
        public var recent: [(Date, String, [String: TelemetryValue])]
        public var sample: [String: TelemetryValue]
        public var bytes: Int
        public var previous: [String: TelemetryValue]?
    }

    public func snapshot() -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        let t = timers.values.sorted { $0.total > $1.total }.map { t -> (String, Int, Double, Double, Double, Double) in
            let s = t.samples.sorted()
            func q(_ p: Double) -> Double { s.isEmpty ? 0 : s[min(s.count - 1, Int(Double(s.count) * p))] }
            return (t.name, t.count, t.total / Double(max(1, t.count)), q(0.5), q(0.9), t.max)
        }
        return Snapshot(sites: sites.values.sorted { ($0.level, $0.count) > ($1.level, $1.count) },
                        timers: t.map { (name: $0.0, count: $0.1, mean: $0.2, p50: $0.3, p90: $0.4, max: $0.5) },
                        recent: recentEvents, sample: lastSample, bytes: folderBytes(), previous: previousSession)
    }

    func folderBytes() -> Int {
        guard let items = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        return items.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }

    func telemetryFiles() -> [URL] {
        flush()
        let items = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return items.filter { ["ndjson", "txt"].contains($0.pathExtension) }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
}

func iso(_ d: Date) -> String {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f.string(from: d)
}
