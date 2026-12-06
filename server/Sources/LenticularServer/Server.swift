import Foundation
import HTTPTypes
import Hummingbird
import LenticularCore
import LenticularRaw
import Logging

/// The web server: the UI's static files, the JSON API and the event stream.
enum Server {
    static func run() async throws {
        let config = Config.fromEnvironment()
        let logger: Logger = {
            var l = Logger(label: "lenticular")
            l.logLevel = .info
            return l
        }()
        let fm = FileManager.default
        for d in [config.config, config.jobsDir, config.cacheDir, config.thumbsDir, config.libraryCacheDir] {
            try? fm.createDirectory(at: d, withIntermediateDirectories: true)
        }
        if !fm.isWritableFile(atPath: config.config.path) {
            logger.critical("\(config.config.path) isn't writable: settings and merges can't be saved. Check the /config mapping and PUID/PGID.")
        }
        if !fm.fileExists(atPath: config.photos.path) {
            logger.warning("\(config.photos.path) doesn't exist: map your RAW folder to /photos.")
        }
        if !fm.fileExists(atPath: config.web.appendingPathComponent("index.html").path) {
            logger.warning("No web UI at \(config.web.path) (set LENTICULAR_WEB).")
        }

        let events = EventHub()
        let settings = SettingsStore(file: config.settingsFile)
        let library = LibraryService(config: config, events: events)
        let jobs = JobQueue(config: config, events: events, settings: settings)
        let gpu = GPUStatus(config: config, events: events)
        await library.setJobLookup { key in await jobs.briefs(burst: key) }
        await jobs.bootstrap()

        let api = API(config: config, events: events, settings: settings, library: library, jobs: jobs, gpu: gpu)
        let router = Router(context: BasicRequestContext.self)
        router.add(middleware: APIErrorMiddleware(logger: logger))
        api.register(router)
        router.add(middleware: FileMiddleware(config.web.path, cacheControl: .init([(MediaType(type: .any), [.noCache])]), searchForIndexHtml: true))

        let app = Application(
            router: router,
            configuration: .init(address: .hostname(config.host, port: config.port), serverName: "Lenticular"),
            onServerRunning: { _ in
                logger.info("Lenticular \(ServerBuild.version) on http://\(config.host):\(config.port) — photos \(config.photos.path), output \(config.output.path), config \(config.config.path)")
            },
            logger: logger
        )
        // background chores: the GPU check, and keep-alives for the event stream
        Task { await gpu.check() }
        Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                events.heartbeat()
            }
        }
        try await app.runService()
    }
}

extension EventHub {
    /// A comment line, so proxies keep the stream open and dead clients are noticed.
    func heartbeat() { broadcastRaw(": ping\n\n") }
}

/// Turns errors into `{"error": "..."}` with the right status.
struct APIErrorMiddleware<Context: RequestContext>: RouterMiddleware {
    let logger: Logger

    func handle(_ request: Request, context: Context, next: (Request, Context) async throws -> Response) async throws -> Response {
        do {
            return try await next(request, context)
        } catch let e as APIError {
            return API.json(["error": e.description], status: .init(code: e.status))
        } catch let e as HTTPError {
            if !request.uri.path.hasPrefix("/api/") { throw e }
            let message: String
            switch e.status.code {
            case 404: message = e.body ?? "Not found."
            case 413: message = "That request is too large."
            case 400: message = e.body.map { "Bad request: \($0)" } ?? "Bad request."
            default: message = e.body ?? e.status.reasonPhrase
            }
            return API.json(["error": message], status: e.status)
        } catch {
            logger.error("\(request.method) \(request.uri.path): \(error)")
            return API.json(["error": "Something went wrong: \(describe(error))"], status: .internalServerError)
        }
    }
}

struct API: Sendable {
    let config: Config
    let events: EventHub
    let settings: SettingsStore
    let library: LibraryService
    let jobs: JobQueue
    let gpu: GPUStatus
    let fileIO = FileIO()

    // MARK: helpers

    static func json<T: Encodable>(_ value: T, status: HTTPResponse.Status = .ok) -> Response {
        let data = (try? JSON.encode(value)) ?? Data("{}".utf8)
        var headers = HTTPFields()
        headers[.contentType] = "application/json; charset=utf-8"
        headers[.cacheControl] = "no-store"
        return Response(status: status, headers: headers, body: .init(byteBuffer: ByteBuffer(bytes: data)))
    }

    /// JSON bodies only: a cross-site page can't send those without the browser asking first.
    func body<T: Decodable>(_ type: T.Type, _ request: Request, _ context: BasicRequestContext) async throws -> T {
        guard let ct = request.headers[.contentType], ct.lowercased().hasPrefix("application/json") else {
            throw APIError(status: 415, description: "Send JSON (Content-Type: application/json).")
        }
        var req = request
        let buffer = try await req.collectBody(upTo: 1_048_576)
        do {
            return try JSON.decoder.decode(type, from: Data(buffer: buffer))
        } catch {
            throw APIError.bad("That request isn't valid JSON for this call.")
        }
    }

    static func query(_ request: Request, _ name: String) -> String? {
        request.uri.queryParameters[name[...]].map(String.init)
    }

    static func validID(_ s: String) -> Bool {
        !s.isEmpty && s.count <= 64 && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }

    func jobID(_ context: BasicRequestContext) throws -> String {
        let id = try context.parameters.require("id")
        guard API.validID(id) else { throw APIError.notFound("No such job.") }
        return id
    }

    func file(_ url: URL, _ context: BasicRequestContext, type: String, cache: String) async throws -> Response {
        guard FileManager.default.fileExists(atPath: url.path) else { throw APIError.notFound() }
        let body = try await fileIO.loadFile(path: url.path, context: context)
        var headers = HTTPFields()
        headers[.contentType] = type
        headers[.cacheControl] = cache
        return Response(status: .ok, headers: headers, body: body)
    }

    // MARK: routes

    func register(_ router: Router<BasicRequestContext>) {
        router.get("/api/status") { _, _ in await self.status() }
        router.get("/api/events") { _, _ in self.eventStream() }

        // library
        router.get("/api/browse") { request, _ in
            API.json(try await library.browse(API.query(request, "path") ?? ""))
        }
        router.post("/api/rescan") { request, context in
            struct B: Decodable { var path: String }
            try await library.rescan(folder: try await body(B.self, request, context).path)
            return API.json(["ok": true])
        }
        router.get("/api/thumbs/:key") { _, context in
            guard let url = await library.thumbURL(try context.parameters.require("key")) else { throw APIError.notFound() }
            return try await file(url, context, type: "image/jpeg", cache: "public, max-age=31536000, immutable")
        }
        router.get("/api/burst") { request, _ in
            guard let first = API.query(request, "first") else { throw APIError.bad("Which burst?") }
            return API.json(try await library.burst(folder: API.query(request, "folder") ?? "", first: first))
        }
        router.post("/api/burst/split") { request, context in
            struct B: Decodable { var folder: String; var file: String }
            let b = try await body(B.self, request, context)
            return API.json(["first": try await library.split(folder: b.folder, file: b.file)])
        }
        router.post("/api/burst/join") { request, context in
            struct B: Decodable { var folder: String; var file: String }
            let b = try await body(B.self, request, context)
            return API.json(["first": try await library.join(folder: b.folder, file: b.file)])
        }
        router.post("/api/burst/reset") { request, context in
            struct B: Decodable { var folder: String }
            try await library.resetGrouping(folder: try await body(B.self, request, context).folder)
            return API.json(["ok": true])
        }
        router.post("/api/frames") { request, context in
            struct B: Decodable { var files: [String] }
            return API.json(try await self.frames(try await body(B.self, request, context).files))
        }

        // jobs
        router.get("/api/jobs") { _, _ in API.json(await jobs.list()) }
        router.post("/api/jobs") { request, context in
            API.json(try await self.submit(try await body(NewJob.self, request, context)), status: .created)
        }
        router.post("/api/jobs/clear") { _, _ in
            API.json(["removed": await jobs.clearFinished()])
        }
        router.get("/api/jobs/:id") { _, context in
            guard let j = await jobs.get(try jobID(context)) else { throw APIError.notFound("No such job.") }
            return API.json(j)
        }
        router.delete("/api/jobs/:id") { _, context in
            try await jobs.remove(try jobID(context))
            return API.json(["ok": true])
        }
        router.post("/api/jobs/:id/cancel") { _, context in
            try await jobs.cancel(try jobID(context))
            return API.json(["ok": true])
        }
        router.post("/api/jobs/:id/retry") { _, context in
            API.json(try await self.retry(try jobID(context)), status: .created)
        }
        router.post("/api/jobs/:id/export") { request, context in
            struct B: Decodable { var formats: [String] }
            let id = try jobID(context)
            return API.json(try await self.export(id, formats: try await body(B.self, request, context).formats), status: .created)
        }
        router.get("/api/jobs/:id/tiles/:kind/:level/:tile") { _, context in
            let id = try jobID(context)
            let kind = try context.parameters.require("kind"), level = try context.parameters.require("level")
            let tile = try context.parameters.require("tile")
            guard ["merged", "before"].contains(kind), let l = Int(level), (0...30).contains(l), API.validTile(tile) else { throw APIError.notFound() }
            let url = jobs.dir(id).appendingPathComponent("tiles/\(kind)/\(l)/\(tile)")
            return try await file(url, context, type: "image/jpeg", cache: "private, max-age=31536000, immutable")
        }
        for name in ["preview.jpg", "thumb.jpg", "trust.jpg"] {
            router.get("/api/jobs/:id/\(name)") { _, context in
                try await file(jobs.dir(try jobID(context)).appendingPathComponent(name), context, type: "image/jpeg", cache: "private, max-age=3600")
            }
        }
        router.get("/api/jobs/:id/files/:index") { request, context in
            try await self.download(try jobID(context), index: try context.parameters.require("index"), request: request, context: context)
        }

        // settings, GPU, maintenance
        router.get("/api/settings") { _, _ in API.json(await settings.current) }
        router.put("/api/settings") { request, context in
            let s = try await body(ServerSettings.self, request, context)
            if let p = s.problem { throw APIError.bad(p) }
            if s.output == "beside", !FileManager.default.isWritableFile(atPath: config.photos.path) {
                throw APIError.bad("The library (\(config.photos.path)) is mounted read-only, so merges can't be saved next to the RAW files. Map it read-write, or keep saving to the output folder.")
            }
            try await settings.update(s)
            events.publish("settings", s)
            return API.json(s)
        }
        router.post("/api/gpu/check") { _, _ in
            Task { await gpu.check() }
            return API.json(["ok": true], status: .accepted)
        }
        router.post("/api/cache/clear") { _, _ in
            try await library.clearCache()
            return API.json(["ok": true])
        }
        router.get("/api/**") { _, _ -> Response in throw APIError.notFound("No such API call.") }
    }

    static func validTile(_ t: String) -> Bool {
        guard t.hasSuffix(".jpg"), t.count <= 20 else { return false }
        let parts = t.dropLast(4).split(separator: "_", omittingEmptySubsequences: false)
        return parts.count == 2 && parts.allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isNumber) }
    }

    // MARK: status

    struct Status: Codable, Sendable {
        var version: String
        var photos: String
        var output: String
        var photosReadable: Bool
        var outputWritable: Bool
        var configWritable: Bool
        var libraryWritable: Bool
        var gpu: GPUStatus.Snapshot
        var queued: Int
        var running: Int
        var settings: ServerSettings
        var formats: [FormatInfo]
        var cores: Int
        var memoryGB: Double
    }

    struct FormatInfo: Codable, Sendable {
        var id: String
        var title: String
        var subtitle: String
    }

    func status() async -> Response {
        let fm = FileManager.default
        let c = await jobs.counts()
        let formats = Formats.available.map { FormatInfo(id: $0.rawValue, title: $0.title, subtitle: $0.subtitle) }
        return API.json(Status(version: ServerBuild.version, photos: config.photos.path, output: config.output.path,
                               photosReadable: fm.isReadableFile(atPath: config.photos.path),
                               outputWritable: fm.isWritableFile(atPath: config.output.path),
                               configWritable: fm.isWritableFile(atPath: config.config.path),
                               libraryWritable: fm.isWritableFile(atPath: config.photos.path),
                               gpu: await gpu.snapshot, queued: c.queued, running: c.running,
                               settings: await settings.current, formats: formats,
                               cores: ProcessInfo.processInfo.activeProcessorCount,
                               memoryGB: (Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824 * 10).rounded() / 10))
    }

    func eventStream() -> Response {
        let (id, stream) = events.subscribe()
        let events = self.events
        var headers = HTTPFields()
        headers[.contentType] = "text/event-stream"
        headers[.cacheControl] = "no-cache"
        headers[HTTPField.Name("X-Accel-Buffering")!] = "no"
        return Response(status: .ok, headers: headers, body: .init { writer in
            defer { events.unsubscribe(id) }
            try await writer.write(ByteBuffer(string: "retry: 3000\n: hello\n\n"))
            for await message in stream {
                try await writer.write(ByteBuffer(string: message))
            }
            try await writer.finish(nil)
        })
    }

    // MARK: frames from another app

    struct FramesResponse: Codable, Sendable {
        var burst: BurstDTO
    }

    func frames(_ files: [String]) async throws -> FramesResponse {
        let (folder, frames, infos) = try await library.frames(for: files)
        guard let first = frames.first else { throw APIError.bad("None of those files could be read.") }
        let verdict = Bursts.verdict(Bursts.Burst(frames: infos))
        let i = infos.first
        let title = i?.captureTime.map(DateLabels.label) ?? (folder.isEmpty ? "Library" : LibraryPath.name(folder))
        let key = LibraryPath.join(folder, first.name)
        let burst = BurstDTO(id: first.name, folder: folder, title: title,
                             subtitle: ["\(frames.count) frames", i?.camera ?? ""].filter { !$0.isEmpty }.joined(separator: " · "),
                             camera: i?.camera ?? "", lens: i?.lens ?? "", exposure: i?.exposureLabel ?? "",
                             size: i.map { "\($0.width)×\($0.height)" } ?? "", megapixels: i.map { Double($0.width * $0.height) / 1e6 } ?? 0,
                             ok: verdict.ok, verdict: verdict.message, frames: frames, jobs: await jobs.briefs(burst: key))
        return FramesResponse(burst: burst)
    }

    // MARK: submitting

    struct NewJob: Decodable {
        var files: [String]
        var reference: String?
        var options: MergeOptions?
        var formats: [String]?
        var burst: String?
        var title: String?
    }

    func submit(_ req: NewJob) async throws -> JobRecord {
        guard req.files.count >= 3 else { throw APIError.bad("A merge needs at least 3 frames.") }
        guard req.files.count <= 200 else { throw APIError.bad("That's too many frames for one merge (200 at most).") }
        var rels = [String]()
        for f in req.files {
            guard let rel = LibraryPath.fromExternal(f, root: config.photos), !rel.isEmpty else {
                throw APIError.bad("\(f) isn't in the library.")
            }
            guard !rels.contains(rel) else { continue }
            rels.append(rel)
        }
        guard rels.count >= 3 else { throw APIError.bad("A merge needs at least 3 different frames.") }
        let folder = LibraryPath.parent(rels[0])
        guard rels.allSatisfy({ LibraryPath.parent($0) == folder }) else { throw APIError.bad("All frames must be in the same folder.") }
        var sources = [String]()
        for rel in rels {
            guard RawDecoder.extensions.contains((rel as NSString).pathExtension.lowercased()) else { throw APIError.bad("\(rel) isn't a RAW file.") }
            guard let url = LibraryPath.resolve(rel, root: config.photos), FileManager.default.isReadableFile(atPath: url.path) else {
                throw APIError.notFound("\(rel) isn't there.")
            }
            sources.append(url.path)
        }
        var reference: String?
        if let r = req.reference {
            guard let rr = LibraryPath.fromExternal(r, root: config.photos), rels.contains(rr) else {
                throw APIError.bad("The reference must be one of the frames.")
            }
            reference = rr
        }
        let current = await settings.current
        let options = req.options ?? current.options
        if let p = options.problem { throw APIError.bad(p) }
        let formatNames = req.formats ?? current.formats
        guard let formats = Formats.parse(formatNames) else { throw APIError.bad("Unknown export format.") }
        guard !formats.isEmpty else { throw APIError.bad("Choose at least one format to save.") }

        // capture order, and a title, from the scan when there is one
        let names = rels.map(LibraryPath.name)
        let infos = await library.infos(folder: folder, names: names)
        if infos.count == names.count {
            if let problem = Bursts.mergeProblem(names.compactMap { infos[$0] }) { throw APIError.bad(problem) }
        }
        let order = Bursts.ordered(names.compactMap { infos[$0] }).map(\.fileName)
        let rank = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        let sorted = zip(rels, sources).sorted {
            (rank[LibraryPath.name($0.0)] ?? Int.max, $0.0) < (rank[LibraryPath.name($1.0)] ?? Int.max, $1.0)
        }
        let first = infos[LibraryPath.name(sorted[0].0)]
        let title = req.title.map { String($0.prefix(120)) }
            ?? first?.captureTime.map(DateLabels.label)
            ?? (folder.isEmpty ? "Library" : LibraryPath.name(folder))
        let coverName = LibraryPath.name(reference ?? sorted[0].0)
        let spec = JobSpec(id: API.newID(), kind: "merge", parent: nil, title: title,
                           burst: req.burst.flatMap(LibraryPath.normalize),
                           cover: await library.thumb(folder: folder, name: coverName),
                           folder: folder, files: sorted.map(\.0), sources: sorted.map(\.1),
                           reference: reference, options: options, formats: formats.map(\.rawValue),
                           outputDir: try outputDir(folder: folder, mode: current.output).path,
                           useGPU: current.useGPU, previews: true)
        return try await jobs.submit(spec)
    }

    func outputDir(folder: String, mode: String) throws -> URL {
        switch mode {
        case "flat": return config.output
        case "beside":
            guard let u = LibraryPath.resolve(folder, root: config.photos) else { throw APIError.bad("That path is outside the library.") }
            return u
        default:
            return folder.isEmpty ? config.output : config.output.appendingPathComponent(folder, isDirectory: true)
        }
    }

    static func newID() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f.string(from: Date()) + "-" + String(UInt32.random(in: 0...UInt32.max), radix: 16)
    }

    func retry(_ id: String) async throws -> JobRecord {
        guard let r = await jobs.record(id), r.spec.kind == "merge" else { throw APIError.notFound("No such job.") }
        guard !r.isActive else { throw APIError.conflict("It's still running.") }
        var spec = r.spec
        spec.id = API.newID()
        spec.useGPU = await settings.current.useGPU
        return try await jobs.submit(spec)
    }

    func export(_ id: String, formats names: [String]) async throws -> JobRecord {
        guard let r = await jobs.record(id), r.spec.kind == "merge" else { throw APIError.notFound("No such job.") }
        guard r.status == "done" else { throw APIError.conflict("Only a finished merge can be exported again.") }
        guard let formats = Formats.parse(names), !formats.isEmpty else { throw APIError.bad("Choose a format to export.") }
        var spec = r.spec
        spec.id = API.newID()
        spec.kind = "export"
        spec.parent = id
        spec.formats = formats.map(\.rawValue)
        spec.previews = false
        spec.useGPU = await settings.current.useGPU
        return try await jobs.submit(spec)
    }

    // MARK: downloads

    func download(_ id: String, index: String, request: Request, context: BasicRequestContext) async throws -> Response {
        guard let k = Int(index), k >= 0, let report = await jobs.report(id), k < report.outputs.count else {
            throw APIError.notFound("No such file.")
        }
        let path = report.outputs[k].path
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path), let size = (attrs[.size] as? NSNumber)?.intValue else {
            throw APIError.notFound("\(report.outputs[k].name) isn't there any more.")
        }
        let name = report.outputs[k].name
        var headers = HTTPFields()
        headers[.contentType] = API.mimeType(name)
        headers[.cacheControl] = "private, no-cache"
        headers[.acceptRanges] = "bytes"
        let ascii = String(name.map { $0.isASCII && $0 != "\"" && $0 != "\\" ? $0 : "_" })
        let encoded = name.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? ascii
        headers[.contentDisposition] = "attachment; filename=\"\(ascii)\"; filename*=UTF-8''\(encoded)"
        // behind nginx (Nginx Proxy Manager, SWAG): stream these hundreds of megabytes straight
        // through rather than spooling them to the proxy's disk first
        headers[HTTPField.Name("X-Accel-Buffering")!] = "no"
        if let range = request.headers[.range], let r = API.parseRange(range, size: size) {
            headers[.contentRange] = "bytes \(r.lowerBound)-\(r.upperBound)/\(size)"
            headers[.contentLength] = String(r.count)
            let body = try await fileIO.loadFile(path: path, range: r, context: context)
            return Response(status: .partialContent, headers: headers, body: body)
        }
        headers[.contentLength] = String(size)
        let body = try await fileIO.loadFile(path: path, context: context)
        return Response(status: .ok, headers: headers, body: body)
    }

    /// One "bytes=a-b" range (open ends allowed); nil when absent, multiple or unsatisfiable.
    static func parseRange(_ header: String, size: Int) -> ClosedRange<Int>? {
        guard size > 0, header.hasPrefix("bytes="), !header.contains(",") else { return nil }
        let spec = header.dropFirst(6).trimmingCharacters(in: .whitespaces)
        let parts = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        if parts[0].isEmpty {
            guard let n = Int(parts[1]), n > 0 else { return nil }
            return max(0, size - n)...(size - 1)
        }
        guard let a = Int(parts[0]), a >= 0, a < size else { return nil }
        let b = parts[1].isEmpty ? size - 1 : min(size - 1, Int(parts[1]) ?? -1)
        guard b >= a else { return nil }
        return a...b
    }

    static func mimeType(_ name: String) -> String {
        switch (name as NSString).pathExtension.lowercased() {
        case "jpg", "jpeg": return "image/jpeg"
        case "tif", "tiff": return "image/tiff"
        case "dng": return "image/x-adobe-dng"
        case "exr": return "image/x-exr"
        default: return "application/octet-stream"
        }
    }
}
