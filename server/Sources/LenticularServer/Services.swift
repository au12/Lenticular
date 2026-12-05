import Foundation
import LenticularCore

/// Server-sent events: every open page gets job progress, scan progress and settings changes.
final class EventHub: @unchecked Sendable {
    private let lock = NSLock()
    private var clients: [UUID: AsyncStream<String>.Continuation] = [:]

    func subscribe() -> (UUID, AsyncStream<String>) {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: String.self, bufferingPolicy: .bufferingNewest(256))
        lock.lock(); clients[id] = continuation; lock.unlock()
        continuation.onTermination = { [weak self] _ in self?.unsubscribe(id) }
        return (id, stream)
    }

    func unsubscribe(_ id: UUID) {
        lock.lock(); let c = clients.removeValue(forKey: id); lock.unlock()
        c?.finish()
    }

    var clientCount: Int { lock.lock(); defer { lock.unlock() }; return clients.count }

    func publish<T: Encodable>(_ event: String, _ payload: T) {
        guard let data = try? JSON.encode(payload), let json = String(data: data, encoding: .utf8) else { return }
        broadcastRaw("event: \(event)\ndata: \(json)\n\n")
    }

    func broadcastRaw(_ message: String) {
        lock.lock(); let targets = Array(clients.values); lock.unlock()
        for c in targets { c.yield(message) }
    }
}

/// Defaults for new merges and how the server behaves; /config/settings.json.
struct ServerSettings: Codable, Equatable, Sendable {
    static let outputModes = ["mirror", "flat", "beside"]

    var options = MergeOptions()
    var formats = ["dng", "jpeg"]
    /// mirror: /output/<folder of the burst>; flat: /output; beside: next to the RAW files.
    var output = "mirror"
    var useGPU = true
    /// Finished merges that keep their zoomable viewer images (older ones keep a preview).
    var keepViewers = 25

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        options = try c.decodeIfPresent(MergeOptions.self, forKey: .options) ?? options
        formats = try c.decodeIfPresent([String].self, forKey: .formats) ?? formats
        output = try c.decodeIfPresent(String.self, forKey: .output) ?? output
        useGPU = try c.decodeIfPresent(Bool.self, forKey: .useGPU) ?? useGPU
        keepViewers = try c.decodeIfPresent(Int.self, forKey: .keepViewers) ?? keepViewers
    }

    var problem: String? {
        if let p = options.problem { return p }
        if Formats.parse(formats) == nil { return "Unknown export format." }
        if !Self.outputModes.contains(output) { return "Unknown output location “\(output)”." }
        if keepViewers < 1 || keepViewers > 1000 { return "Keep viewers for 1 to 1000 merges." }
        return nil
    }
}

actor SettingsStore {
    private let file: URL
    private(set) var current: ServerSettings

    init(file: URL) {
        self.file = file
        current = (try? JSON.read(ServerSettings.self, from: file)) ?? ServerSettings()
        if current.problem != nil { current = ServerSettings() }
    }

    func update(_ s: ServerSettings) throws {
        current = s
        try JSON.write(s, to: file)
    }
}

/// The GPU check, run by a worker at startup and on request.
actor GPUStatus {
    private let config: Config
    private let events: EventHub
    private(set) var report: GPUReport?
    private(set) var checking = false

    init(config: Config, events: EventHub) {
        self.config = config
        self.events = events
        report = try? JSON.read(GPUReport.self, from: config.gpuFile)
    }

    struct Snapshot: Codable, Sendable {
        var checking: Bool
        var report: GPUReport?
    }

    var snapshot: Snapshot { Snapshot(checking: checking, report: report) }

    func check() async {
        guard !checking else { return }
        checking = true
        events.publish("gpu", snapshot)
        let worker = WorkerProcess(executable: config.executable, arguments: ["selftest", "--cache", config.cudaCacheDir.path])
        var result: GPUReport?
        var crash: String?
        for await event in worker.run() {
            switch event {
            case .message(let m): if let g = m.gpu { result = g }
            case .exit(let e): if result == nil { crash = e.crashDescription }
            }
        }
        if result == nil {
            var r = GPUReport()
            r.detail = "The GPU check crashed: \(crash ?? "no answer"); merging on the CPU."
            result = r
        }
        report = result
        checking = false
        try? JSON.write(result, to: config.gpuFile)
        events.publish("gpu", snapshot)
    }
}

/// HTTP-facing errors with a message the UI shows as is.
struct APIError: Error, CustomStringConvertible {
    var status: Int
    var description: String
    static func bad(_ m: String) -> APIError { APIError(status: 400, description: m) }
    static func notFound(_ m: String = "Not found.") -> APIError { APIError(status: 404, description: m) }
    static func conflict(_ m: String) -> APIError { APIError(status: 409, description: m) }
}

/// Dates as people read them, in the container's time zone (the camera's local time, as parsed).
enum DateLabels {
    private static let lock = NSLock()
    private static let sameYear: DateFormatter = make("MMM d 'at' h:mm a")
    private static let otherYear: DateFormatter = make("MMM d, yyyy 'at' h:mm a")
    private static let time: DateFormatter = make("h:mm:ss a")

    private static func make(_ format: String) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = format
        return f
    }

    static func label(_ d: Date) -> String {
        lock.lock(); defer { lock.unlock() }
        let y = Calendar.current.component(.year, from: d), now = Calendar.current.component(.year, from: Date())
        return (y == now ? sameYear : otherYear).string(from: d)
    }

    static func clock(_ d: Date) -> String {
        lock.lock(); defer { lock.unlock() }
        return time.string(from: d)
    }
}
