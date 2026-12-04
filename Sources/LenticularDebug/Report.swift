import Foundation
import LenticularCore

/// What debug mode hands over: a one-page summary to paste into a conversation, and one .zip
/// with the summary, the environment, every telemetry file and macOS crash reports.
public enum DebugReport {
    public static func summary(_ r: DebugRecorder = .shared) -> String {
        let s = r.snapshot()
        var o = "# Lenticular debug summary\n\n"
        let env = SystemInfo.environment().merging(r.environment) { $1 }
        func v(_ k: String) -> String { env[k].map(text) ?? "?" }
        o += "\(iso(Date())) · Lenticular \(v("app_version")) (\(v("app_build"))) · session \(r.sessionID) · up \(hms(Date().timeIntervalSince(r.started)))\n"
        o += "\(v("model")) · \(v("cpu")) · \(v("cores")) cores · \(v("ram_gb")) GB · \(v("os"))"
        if let g = env["gpu"] { o += " · GPU \(text(g))" }
        o += "\n"
        if let p = s.previous {
            o += "\n**The previous session did not end cleanly** (started \(p["started"].map(text) ?? "?")): a crash, a force quit or the system ran out of memory."
            if let last = p["last_event"] { o += " Its last record: `\(text(last).prefix(300))`" }
            o += "\n"
        }
        let crashes = crashFiles(r)
        if !crashes.isEmpty {
            o += "\nCrash records in the bundle: " + crashes.map(\.lastPathComponent).joined(separator: ", ") + "\n"
        }
        if !s.sample.isEmpty {
            o += "\n## Resources (latest sample)\n\n"
            o += "- Memory \(s.sample["rss_mb"].map(text) ?? "?") MB (peak \(s.sample["peak_rss_mb"].map(text) ?? "?") MB) · CPU \(s.sample["cpu_pct"].map { String(format: "%.0f", num($0)) } ?? "?")% · \(s.sample["threads"].map(text) ?? "?") threads"
            if let t = s.sample["thermal"] { o += " · thermal \(text(t))" }
            if let d = s.sample["disk_free_gb"] { o += " · \(text(d)) GB free" }
            o += "\n"
        }
        // stack runs
        let runs = s.recent.filter { $0.1 == "stack.start" || $0.1 == "stack.done" || $0.1 == "stack.failed" || $0.1 == "export.done" || $0.1 == "export.failed" }
        if !runs.isEmpty {
            o += "\n## Recent work\n\n"
            for (d, name, f) in runs.suffix(20) {
                o += "- \(time(d)) \(name): " + f.sorted { $0.key < $1.key }.map { "\($0.key)=\(text($0.value))" }.joined(separator: ", ") + "\n"
            }
        }
        let problems = s.sites.filter { $0.level >= .warning }
        if !problems.isEmpty {
            o += "\n## Warnings and errors (by line of code)\n\n"
            for p in problems.prefix(25) {
                o += "- [\(p.level.rawValue)] \(p.site) ×\(p.count): \(p.last.prefix(240))\n"
            }
        }
        if !s.timers.isEmpty {
            o += "\n## Timings\n\n| what | n | mean | p50 | p90 | max |\n|---|---:|---:|---:|---:|---:|\n"
            for t in s.timers.prefix(30) {
                o += "| \(t.name) | \(t.count) | \(sec(t.mean)) | \(sec(t.p50)) | \(sec(t.p90)) | \(sec(t.max)) |\n"
            }
        }
        let decisions = s.recent.filter { $0.1.hasPrefix("frame.") || $0.1.hasPrefix("align.") || $0.1 == "plan" || $0.1.hasPrefix("verify") || $0.1.hasPrefix("gpu.") }
        if !decisions.isEmpty {
            o += "\n## Engine decisions (latest)\n\n"
            for (d, name, f) in decisions.suffix(30) {
                o += "- \(time(d)) \(name): " + f.sorted { $0.key < $1.key }.map { "\($0.key)=\(text($0.value))" }.joined(separator: ", ") + "\n"
            }
        }
        o += "\nTelemetry folder: \(r.directory.path) (\(s.bytes / 1024) KB)\n"
        return o
    }

    /// Writes the whole bundle to `url` (a .zip).
    public static func export(to url: URL, recorder r: DebugRecorder = .shared) throws {
        var zip = ZipWriter()
        zip.add(name: "summary.md", contents: Data(summary(r).utf8))
        let env = SystemInfo.environment().merging(r.environment) { $1 }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let d = try? enc.encode(env) { zip.add(name: "environment.json", contents: d) }
        var budget = 160 << 20
        for f in r.telemetryFiles().reversed() {
            guard let d = try? Data(contentsOf: f), budget > 0 else { continue }
            let part = d.count > budget ? d.suffix(budget) : d
            budget -= part.count
            zip.add(name: "telemetry/" + f.lastPathComponent, contents: Data(part))
        }
        for c in crashFiles(r) {
            if let d = try? Data(contentsOf: c) { zip.add(name: "crashes/" + c.lastPathComponent, contents: d) }
        }
        try zip.finish().write(to: url, options: .atomic)
    }

    /// Lenticular's own crash notes plus macOS crash reports from the last three weeks.
    static func crashFiles(_ r: DebugRecorder) -> [URL] {
        var out = ((try? FileManager.default.contentsOfDirectory(at: r.directory, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("crash-") }
        #if os(macOS)
        let reports = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Logs/DiagnosticReports")
        let cutoff = Date().addingTimeInterval(-21 * 86400)
        let items = (try? FileManager.default.contentsOfDirectory(at: reports, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        out += items.filter { u in
            let n = u.lastPathComponent
            guard n.hasPrefix("Lenticular") || n.hasPrefix("lenticular") else { return false }
            let d = (try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return d > cutoff
        }
        #endif
        return out
    }

    static func text(_ v: TelemetryValue) -> String {
        switch v {
        case .string(let s): return s
        case .int(let i): return String(i)
        case .double(let d): return abs(d) >= 100 ? String(format: "%.0f", d) : String(format: "%.3g", d)
        case .bool(let b): return b ? "yes" : "no"
        case .array(let a): return "[" + a.map(text).joined(separator: ", ") + "]"
        case .object(let o): return "{" + o.sorted { $0.key < $1.key }.map { "\($0.key): \(text($0.value))" }.joined(separator: ", ") + "}"
        case .null: return "-"
        }
    }

    static func num(_ v: TelemetryValue) -> Double {
        switch v {
        case .int(let i): return Double(i)
        case .double(let d): return d
        default: return 0
        }
    }

    static func sec(_ s: Double) -> String { s >= 1 ? String(format: "%.2f s", s) : String(format: "%.0f ms", s * 1000) }
    static func hms(_ s: Double) -> String { String(format: "%dh%02dm%02ds", Int(s) / 3600, Int(s) / 60 % 60, Int(s) % 60) }
    static func time(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f.string(from: d)
    }
}
