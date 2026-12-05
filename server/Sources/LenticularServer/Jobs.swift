import Foundation
import LenticularCore

/// A merge (or an export of more formats) and how it's going; /config/jobs/<id>/record.json.
struct JobRecord: Codable, Sendable {
    var spec: JobSpec
    /// queued, running, done, failed, cancelled
    var status: String
    var created: Date
    var started: Date?
    var finished: Date?
    var stage = ""
    var fraction = 0.0
    var detail = ""
    var engine: String?
    var error: String?
    var warnings: [String] = []
    /// Per frame: "", decoded, failed, aligned, rejected
    var frameStates: [String]
    var frameNotes: [String?]
    /// The zoomable viewer images are still on disk.
    var viewer = false
    /// Exports of more formats that belong to this merge (running or queued).
    var exporting: [String] = []
    /// Short result facts for lists (from report.json).
    var summary: Summary?

    struct Summary: Codable, Sendable {
        var score: Int
        var headline: String
        var megapixels: Double
        var sourceMegapixels: Double
        var frames: Int
        var outputs: Int
    }

    var id: String { spec.id }
    var isActive: Bool { status == "queued" || status == "running" }
}

/// One job as the API returns it.
struct JobDTO: Codable, Sendable {
    var record: JobRecord
    var report: MergeReport?
}

/// The merge queue: one worker at a time (merges use a lot of memory), in order.
actor JobQueue {
    private let config: Config
    private let events: EventHub
    private let settings: SettingsStore
    private var records: [String: JobRecord] = [:]
    private var running: (id: String, worker: WorkerProcess)?
    private var cancelling: Set<String> = []
    private var lastPublish: [String: Date] = [:]

    init(config: Config, events: EventHub, settings: SettingsStore) {
        self.config = config
        self.events = events
        self.settings = settings
    }

    /// Loads the jobs on disk. Merges that were running when the server stopped are marked failed.
    func bootstrap() {
        let fm = FileManager.default
        let dirs = (try? fm.contentsOfDirectory(at: config.jobsDir, includingPropertiesForKeys: nil)) ?? []
        for d in dirs {
            guard var r = try? JSON.read(JobRecord.self, from: d.appendingPathComponent("record.json")), r.id == d.lastPathComponent else { continue }
            if r.status == "running" {
                r.status = "failed"
                r.error = "Lenticular restarted while this was running. Retry it to merge again."
                r.finished = Date()
                save(r)
            }
            if r.spec.kind == "export", !r.isActive { continue }
            records[r.id] = r
        }
        for (id, r) in records where r.spec.kind == "export" && r.status == "queued" {
            if let p = r.spec.parent, records[p] != nil, records[p]?.exporting.contains(id) == false { records[p]?.exporting.append(id) }
        }
        startNext()
    }

    // MARK: queries

    func list() -> [JobRecord] {
        records.values.filter { $0.spec.kind == "merge" }.sorted { $0.created > $1.created }
    }

    func get(_ id: String) -> JobDTO? {
        guard let r = records[id] else { return nil }
        return JobDTO(record: r, report: report(id))
    }

    func record(_ id: String) -> JobRecord? { records[id] }

    func briefs(burst: String) -> [JobBrief] {
        records.values.filter { $0.spec.kind == "merge" && $0.spec.burstKey == burst }
            .sorted { $0.created > $1.created }
            .map { JobBrief(id: $0.id, status: $0.status, finished: $0.finished) }
    }

    func counts() -> (queued: Int, running: Int, done: Int, failed: Int) {
        let merges = records.values.filter { $0.spec.kind == "merge" }
        return (merges.filter { $0.status == "queued" }.count, merges.filter { $0.status == "running" }.count,
                merges.filter { $0.status == "done" }.count, merges.filter { $0.status == "failed" }.count)
    }

    func report(_ id: String) -> MergeReport? {
        try? JSON.read(MergeReport.self, from: dir(id).appendingPathComponent("report.json"))
    }

    nonisolated func dir(_ id: String) -> URL { config.jobsDir.appendingPathComponent(id, isDirectory: true) }

    // MARK: changes

    func submit(_ spec: JobSpec) throws -> JobRecord {
        try FileManager.default.createDirectory(at: dir(spec.id), withIntermediateDirectories: true)
        try JSON.write(spec, to: dir(spec.id).appendingPathComponent("job.json"))
        let r = JobRecord(spec: spec, status: "queued", created: Date(),
                          frameStates: Array(repeating: "", count: spec.files.count),
                          frameNotes: Array(repeating: nil, count: spec.files.count))
        records[r.id] = r
        if spec.kind == "export", let p = spec.parent { records[p]?.exporting.append(r.id); publish(p, force: true) }
        save(r)
        publish(r.id, force: true)
        startNext()
        return r
    }

    func cancel(_ id: String) throws {
        guard var r = records[id] else { throw APIError.notFound("No such job.") }
        switch r.status {
        case "queued":
            r.status = "cancelled"
            r.finished = Date()
            records[id] = r
            save(r)
            detachExport(r)
            publish(id, force: true)
        case "running":
            cancelling.insert(id)
            records[id]?.detail = "Cancelling…"
            publish(id, force: true)
            running?.worker.terminate()
        default:
            break
        }
    }

    /// A finished, failed or cancelled job (not its exported files) goes away.
    func remove(_ id: String) throws {
        guard let r = records[id] else { throw APIError.notFound("No such job.") }
        guard !r.isActive else { throw APIError.conflict("Cancel it first.") }
        for e in r.exporting { try? cancel(e) }
        records[id] = nil
        try? FileManager.default.removeItem(at: dir(id))
        events.publish("removed", ["id": id])
    }

    /// Removes every finished, failed and cancelled merge.
    func clearFinished() -> Int {
        let gone = records.values.filter { $0.spec.kind == "merge" && !$0.isActive && $0.exporting.isEmpty }.map(\.id)
        for id in gone {
            records[id] = nil
            try? FileManager.default.removeItem(at: dir(id))
        }
        if !gone.isEmpty { events.publish("removed", ["ids": gone.joined(separator: ",")]) }
        return gone.count
    }

    // MARK: running

    private func startNext() {
        guard running == nil else { return }
        guard let next = records.values.filter({ $0.status == "queued" }).min(by: { $0.created < $1.created }) else { return }
        var r = next
        r.status = "running"
        r.started = Date()
        r.stage = r.spec.kind == "export" ? "Exporting" : "Starting"
        r.fraction = 0
        records[r.id] = r
        save(r)
        publish(r.id, force: true)
        let worker = WorkerProcess(executable: config.executable, arguments: ["stack", dir(r.id).path])
        running = (r.id, worker)
        let id = r.id
        Task { [weak self] in
            var lastError: String?
            for await event in worker.run() {
                guard let self else { continue }
                switch event {
                case .message(let m):
                    if m.t == "error" { lastError = m.msg }
                    await self.handle(id, m)
                case .exit(let e):
                    await self.finished(id, exit: e, error: lastError)
                }
            }
        }
    }

    private func handle(_ id: String, _ m: WorkerMessage) {
        guard var r = records[id] else { return }
        var force = false
        switch m.t {
        case "progress":
            if let s = m.stage, s != r.stage { r.stage = s; force = true }
            if let f = m.f { r.fraction = f }
            if let d = m.d, !cancelling.contains(id) { r.detail = d }
        case "frame":
            if let i = m.i, i >= 0, i < r.frameStates.count {
                r.frameStates[i] = m.state ?? ""
                r.frameNotes[i] = m.msg
            }
        case "engine":
            r.engine = m.msg
        case "warning":
            if let w = m.msg, !r.warnings.contains(w) { r.warnings.append(w); force = true }
        default:
            return
        }
        records[id] = r
        publish(id, force: force)
    }

    private func finished(_ id: String, exit: WorkerExit, error: String?) {
        running = nil
        defer { startNext() }
        guard var r = records[id] else { return }
        r.finished = Date()
        if cancelling.remove(id) != nil || (exit.status == 3 && !exit.signalled) {
            r.status = "cancelled"
            r.detail = ""
        } else if exit.status == 0 && !exit.signalled {
            r.status = "done"
            r.fraction = 1
            r.stage = "Done"
            r.detail = ""
            if r.spec.kind == "merge", let rep = report(id) {
                r.viewer = rep.tiles != nil
                r.summary = JobRecord.Summary(score: rep.quality.score, headline: rep.quality.summary,
                                              megapixels: Double(rep.width * rep.height) / 1e6,
                                              sourceMegapixels: Double(rep.sourceWidth * rep.sourceHeight) / 1e6,
                                              frames: rep.mergedFrameCount, outputs: rep.outputs.count)
            }
        } else {
            r.status = "failed"
            r.error = error ?? exit.crashDescription
        }
        records[id] = r
        save(r)
        if r.spec.kind == "export" {
            completeExport(r)
        } else {
            publish(id, force: true)
            pruneViewers()
        }
    }

    /// Adds an export's files to its merge's report, then forgets the export job.
    private func completeExport(_ r: JobRecord) {
        defer {
            records[r.id] = nil
            try? FileManager.default.removeItem(at: dir(r.id))
        }
        guard let parent = r.spec.parent, var p = records[parent] else { return }
        p.exporting.removeAll { $0 == r.id }
        if r.status == "done", let files = try? JSON.read([OutputFile].self, from: dir(r.id).appendingPathComponent("exports.json")),
           var rep = report(parent) {
            rep.outputs += files
            try? JSON.write(rep, to: dir(parent).appendingPathComponent("report.json"))
            p.summary?.outputs = rep.outputs.count
        } else if r.status == "failed" {
            p.warnings.append("Export failed: \(r.error ?? "unknown error")")
        }
        records[parent] = p
        save(p)
        publish(parent, force: true)
    }

    private func detachExport(_ r: JobRecord) {
        guard r.spec.kind == "export" else { return }
        completeExport(r)
    }

    /// Keeps the zoomable images of the newest merges only (they take tens of MB each).
    private func pruneViewers() {
        Task {
            let keep = await settings.current.keepViewers
            let done = records.values.filter { $0.spec.kind == "merge" && $0.status == "done" && $0.viewer }.sorted { $0.created > $1.created }
            for r in done.dropFirst(keep) {
                try? FileManager.default.removeItem(at: dir(r.id).appendingPathComponent("tiles"))
                records[r.id]?.viewer = false
                if let updated = records[r.id] { save(updated) }
            }
        }
    }

    private func save(_ r: JobRecord) {
        try? JSON.write(r, to: dir(r.id).appendingPathComponent("record.json"))
    }

    private func publish(_ id: String, force: Bool) {
        guard let r = records[id] else { return }
        let now = Date()
        if !force, let last = lastPublish[id], now.timeIntervalSince(last) < 0.25 { return }
        lastPublish[id] = now
        events.publish("job", r)
    }
}

extension JobSpec {
    /// Which library burst a merge came from ("folder/first frame").
    var burstKey: String { burst ?? LibraryPath.join(folder, files.first.map(LibraryPath.name) ?? "") }
}
