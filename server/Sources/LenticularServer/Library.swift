import Foundation
import LenticularCore
import LenticularRaw

// MARK: - what the UI gets

struct FrameDTO: Codable, Sendable {
    var name: String
    var path: String
    var thumb: String?
    var time: Date?
    var clock: String?
    var camera: String
    var lens: String
    var exposure: String
    var width: Int
    var height: Int
    var fullRaw: Bool
    var error: String?
}

struct BurstDTO: Codable, Sendable {
    var id: String
    var folder: String
    var title: String
    var subtitle: String
    var camera: String
    var lens: String
    var exposure: String
    var size: String
    var megapixels: Double
    var ok: Bool
    var verdict: String
    var frames: [FrameDTO]
    var jobs: [JobBrief]
    /// There's a burst before this one in the folder (it can be joined to it).
    var hasPrevious = false
    /// The folder's grouping has the user's splits or joins.
    var regrouped = false
}

struct JobBrief: Codable, Sendable {
    var id: String
    var status: String
    var finished: Date?
}

struct FolderDTO: Codable, Sendable {
    var name: String
    var path: String
    var raws: Int?
    var bursts: Int?
    var thumbs: [String]
}

struct Crumb: Codable, Sendable {
    var name: String
    var path: String
}

struct ScanStateDTO: Codable, Sendable {
    var done: Int
    var total: Int
}

struct BrowseResponse: Codable, Sendable {
    var path: String
    var name: String
    var crumbs: [Crumb]
    var folders: [FolderDTO]
    var bursts: [BurstDTO]
    var singles: Int
    var raws: Int
    var unreadable: [String]
    var scanning: ScanStateDTO?
}

/// The RAW library: folder listings, scans (in workers, cached in /config), bursts and the
/// user's corrections to how frames were grouped.
actor LibraryService {
    private let config: Config
    private let events: EventHub
    private var folders: [String: [String: ScannedFile]] = [:]
    private var scans: [String: Task<Void, Never>] = [:]
    private var progress: [String: ScanStateDTO] = [:]
    private var overrides: [String: FolderOverride]
    private var index: [String: FolderIndex]
    private var groupsCache: [String: [Bursts.Burst]] = [:]
    /// Jobs per burst, filled in by the server.
    var jobLookup: (@Sendable (String) async -> [JobBrief])?

    struct FolderOverride: Codable, Sendable {
        var splits: Set<String> = []
        var joins: Set<String> = []
    }

    struct FolderIndex: Codable, Sendable {
        var raws: Int
        var bursts: Int
        var thumbs: [String]
    }

    init(config: Config, events: EventHub) {
        self.config = config
        self.events = events
        overrides = (try? JSON.read([String: FolderOverride].self, from: config.burstsFile)) ?? [:]
        index = (try? JSON.read([String: FolderIndex].self, from: config.libraryCacheDir.appendingPathComponent("index.json"))) ?? [:]
    }

    func setJobLookup(_ f: @escaping @Sendable (String) async -> [JobBrief]) { jobLookup = f }

    // MARK: listing

    struct Listing {
        var folders: [String]
        var raws: [(name: String, size: Int64, mtime: Double)]
    }

    private func list(_ rel: String) throws -> Listing {
        guard let url = LibraryPath.resolve(rel, root: config.photos) else { throw APIError.bad("That path is outside the library.") }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw APIError.notFound(rel.isEmpty ? "The library folder (\(config.photos.path)) doesn't exist. Check the container's /photos mapping." : "No such folder.")
        }
        guard isDir.boolValue else { throw APIError.bad("That's a file, not a folder.") }
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .isSymbolicLinkKey]
        let items: [URL]
        do {
            items = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
        } catch {
            throw APIError(status: 403, description: "Can't read this folder: \(describe(error))")
        }
        var folders = [String](), raws = [(name: String, size: Int64, mtime: Double)]()
        for item in items {
            let name = item.lastPathComponent
            guard !name.hasPrefix("."), !name.hasPrefix("@"), name != "#recycle" else { continue }
            let v = try? item.resourceValues(forKeys: Set(keys))
            var directory = v?.isDirectory ?? false
            if v?.isSymbolicLink == true {
                // symlinks count only when they stay inside the library
                guard LibraryPath.resolve(LibraryPath.join(rel, name), root: config.photos) != nil else { continue }
                var d: ObjCBool = false
                guard FileManager.default.fileExists(atPath: item.path, isDirectory: &d) else { continue }
                directory = d.boolValue
            }
            if directory {
                folders.append(name)
            } else if RawDecoder.extensions.contains(item.pathExtension.lowercased()) {
                let size = Int64(v?.fileSize ?? 0)
                let mtime = v?.contentModificationDate?.timeIntervalSince1970 ?? 0
                raws.append((name, size, mtime))
            }
        }
        folders.sort { $0.localizedStandardCompare($1) == .orderedAscending }
        return Listing(folders: folders, raws: raws)
    }

    // MARK: browse

    func browse(_ raw: String) async throws -> BrowseResponse {
        guard let rel = LibraryPath.normalize(raw) else { throw APIError.bad("That path is outside the library.") }
        let listing = try list(rel)
        let cached = loadFolder(rel)
        let present = Set(listing.raws.map(\.name))
        let stale = listing.raws.filter { f in
            guard let c = cached[f.name] else { return true }
            return c.size != f.size || abs(c.mtime - f.mtime) > 1
        }
        if cached.keys.contains(where: { !present.contains($0) }) {
            // files that went away
            var kept = cached
            for k in cached.keys where !present.contains(k) { kept.removeValue(forKey: k) }
            folders[rel] = kept
            groupsCache[rel] = nil
            saveFolder(rel)
        }
        if !stale.isEmpty, scans[rel] == nil {
            startScan(rel, files: stale)
        }
        var response = BrowseResponse(path: rel, name: rel.isEmpty ? "Library" : LibraryPath.name(rel), crumbs: crumbs(rel),
                                      folders: listing.folders.map { name in
                                          let p = LibraryPath.join(rel, name)
                                          let i = index[p]
                                          return FolderDTO(name: name, path: p, raws: i?.raws, bursts: i?.bursts, thumbs: i?.thumbs ?? [])
                                      },
                                      bursts: [], singles: 0, raws: listing.raws.count, unreadable: [], scanning: nil)
        if scans[rel] != nil {
            response.scanning = progress[rel] ?? ScanStateDTO(done: 0, total: stale.count)
            return response
        }
        let groups = groupsFor(rel)
        var bursts = [BurstDTO]()
        var singles = 0
        for g in groups {
            if g.frames.count < 2 { singles += 1; continue }
            bursts.append(await dto(g, folder: rel))
        }
        response.bursts = bursts
        response.singles = singles
        response.unreadable = loadFolder(rel).values.filter { $0.info == nil }.map(\.name).sorted()
        return response
    }

    private func crumbs(_ rel: String) -> [Crumb] {
        var out = [Crumb(name: "Library", path: "")]
        var acc = ""
        for part in rel.split(separator: "/") {
            acc = LibraryPath.join(acc, String(part))
            out.append(Crumb(name: String(part), path: acc))
        }
        return out
    }

    // MARK: bursts

    /// The burst whose first frame is `first` (after the user's splits and joins).
    func burst(folder raw: String, first: String) async throws -> BurstDTO {
        guard let rel = LibraryPath.normalize(raw) else { throw APIError.bad("That path is outside the library.") }
        if loadFolder(rel).isEmpty || scans[rel] != nil {
            _ = try await browse(rel)
            await scans[rel]?.value
        }
        let groups = groupsFor(rel)
        guard let k = groups.firstIndex(where: { $0.frames.first?.fileName == first }) else {
            throw APIError.notFound("That burst isn't there any more (its folder changed, or it was split or joined).")
        }
        var d = await dto(groups[k], folder: rel)
        d.hasPrevious = k > 0
        d.regrouped = overrides[rel].map { !($0.splits.isEmpty && $0.joins.isEmpty) } ?? false
        return d
    }

    /// Starts a new burst at `file`.
    func split(folder raw: String, file: String) throws -> String {
        guard let rel = LibraryPath.normalize(raw) else { throw APIError.bad("That path is outside the library.") }
        let groups = groupsFor(rel)
        guard let g = groups.first(where: { $0.frames.contains { $0.fileName == file } }) else { throw APIError.notFound("No such frame.") }
        guard g.frames.first?.fileName != file else { throw APIError.bad("That's already the first frame of its burst.") }
        var o = overrides[rel] ?? FolderOverride()
        o.joins.remove(file)
        o.splits.insert(file)
        overrides[rel] = o
        saveOverrides(rel)
        return file
    }

    /// Joins the burst starting at `file` to the one before it; returns the joined burst's first frame.
    func join(folder raw: String, file: String) throws -> String {
        guard let rel = LibraryPath.normalize(raw) else { throw APIError.bad("That path is outside the library.") }
        let groups = groupsFor(rel)
        guard let k = groups.firstIndex(where: { $0.frames.first?.fileName == file }) else { throw APIError.notFound("No burst starts there.") }
        guard k > 0 else { throw APIError.bad("There's no burst before this one.") }
        if let problem = Bursts.mergeProblem(groups[k - 1].frames + groups[k].frames) { throw APIError.bad(problem) }
        var o = overrides[rel] ?? FolderOverride()
        o.splits.remove(file)
        o.joins.insert(file)
        overrides[rel] = o
        saveOverrides(rel)
        return groups[k - 1].frames.first?.fileName ?? file
    }

    func resetGrouping(folder raw: String) throws {
        guard let rel = LibraryPath.normalize(raw) else { throw APIError.bad("That path is outside the library.") }
        overrides[rel] = nil
        saveOverrides(rel)
    }

    /// Forget the cached scan of a folder and read it again.
    func rescan(folder raw: String) throws {
        guard let rel = LibraryPath.normalize(raw) else { throw APIError.bad("That path is outside the library.") }
        guard scans[rel] == nil else { return }
        folders[rel] = [:]
        groupsCache[rel] = nil
        saveFolder(rel)
    }

    /// Frames for paths another app sent (Hyperfocal's "Send to Lenticular"), scanned if needed.
    func frames(for raws: [String]) async throws -> (folder: String, frames: [FrameDTO], infos: [FrameInfo]) {
        var rels = [String]()
        for r in raws {
            guard let rel = LibraryPath.fromExternal(r, root: config.photos) else {
                throw APIError.bad("\(r) isn't in Lenticular's library (\(config.photos.path)). Map the same photo share into both containers.")
            }
            if !rels.contains(rel) { rels.append(rel) }
        }
        guard !rels.isEmpty else { throw APIError.bad("No files.") }
        guard rels.count <= 200 else { throw APIError.bad("That's too many files for one merge (200 at most).") }
        let folder = LibraryPath.parent(rels[0])
        guard rels.allSatisfy({ LibraryPath.parent($0) == folder }) else {
            throw APIError.bad("All frames of a burst must be in the same folder.")
        }
        let names = rels.map(LibraryPath.name)
        let listing = try list(folder)
        let present = Dictionary(listing.raws.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        for n in names where present[n] == nil { throw APIError.notFound("\(LibraryPath.join(folder, n)) isn't there (or isn't a RAW file).") }
        let cached = loadFolder(folder)
        let missing = names.compactMap { n -> (name: String, size: Int64, mtime: Double)? in
            guard let p = present[n] else { return nil }
            if let c = cached[n], c.size == p.size, abs(c.mtime - p.mtime) <= 1 { return nil }
            return p
        }
        if let running = scans[folder] { await running.value }
        if !missing.isEmpty {
            startScan(folder, files: missing)
            await scans[folder]?.value
        }
        let files = loadFolder(folder)
        var frames = [FrameDTO](), infos = [FrameInfo]()
        for n in names {
            guard let f = files[n] else { continue }
            frames.append(frameDTO(f, folder: folder))
            if let i = f.info { infos.append(i) }
        }
        let order = Bursts.ordered(infos).map(\.fileName)
        let rank = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        frames.sort { (rank[$0.name] ?? Int.max, $0.name) < (rank[$1.name] ?? Int.max, $1.name) }
        return (folder, frames, Bursts.ordered(infos))
    }

    /// The cached thumbnail of a file, if it has been scanned.
    func thumb(folder: String, name: String) -> String? { loadFolder(folder)[name]?.thumb }

    /// Scanned metadata for library-relative files (job submission checks them).
    func infos(folder: String, names: [String]) -> [String: FrameInfo] {
        let files = loadFolder(folder)
        var out = [String: FrameInfo]()
        for n in names { if let i = files[n]?.info { out[n] = i } }
        return out
    }

    // MARK: scanning

    private func startScan(_ rel: String, files: [(name: String, size: Int64, mtime: Double)]) {
        guard let folderURL = LibraryPath.resolve(rel, root: config.photos) else { return }
        progress[rel] = ScanStateDTO(done: 0, total: files.count)
        events.publish("scan", ["path": rel, "done": "0", "total": String(files.count)])
        let request: [String: Any] = [
            "folder": folderURL.path,
            "thumbDir": config.thumbsDir.path,
            "files": files.map { ["name": $0.name, "key": thumbKey(rel, $0.name, size: $0.size, mtime: $0.mtime)] },
        ]
        let input = (try? JSONSerialization.data(withJSONObject: request)) ?? Data()
        let total = files.count
        scans[rel] = Task { [weak self] in
            // a few folders at a time: spinning disks don't like many readers
            await self?.acquireScanSlot()
            let worker = WorkerProcess(executable: self?.config.executable ?? "", arguments: ["scan"])
            var batch = [ScannedFile]()
            var lastSave = Date()
            for await event in worker.run(stdin: input) {
                guard let self else { continue }
                switch event {
                case .message(let m):
                    if let f = m.file { batch.append(f) }
                    if m.t == "progress", let fr = m.f {
                        await self.scanProgress(rel, done: Int((fr * Double(total)).rounded()), total: total)
                    }
                    if batch.count >= 50 || Date().timeIntervalSince(lastSave) > 5 {
                        await self.store(rel, batch)
                        batch.removeAll()
                        lastSave = Date()
                    }
                case .exit:
                    await self.store(rel, batch)
                    batch.removeAll()
                }
            }
            await self?.releaseScanSlot()
            await self?.scanFinished(rel)
        }
    }

    private var activeScans = 0
    private var scanWaiters: [CheckedContinuation<Void, Never>] = []
    private static let maxScans = 2

    private func acquireScanSlot() async {
        if activeScans < Self.maxScans { activeScans += 1; return }
        await withCheckedContinuation { scanWaiters.append($0) }
    }

    private func releaseScanSlot() {
        if scanWaiters.isEmpty { activeScans -= 1 } else { scanWaiters.removeFirst().resume() }
    }

    private func scanProgress(_ rel: String, done: Int, total: Int) {
        let previous = progress[rel]?.done ?? -1
        progress[rel] = ScanStateDTO(done: done, total: total)
        if done != previous { events.publish("scan", ["path": rel, "done": String(done), "total": String(total)]) }
    }

    private func store(_ rel: String, _ files: [ScannedFile]) {
        guard !files.isEmpty else { return }
        var folder = loadFolder(rel)
        for f in files { folder[f.name] = f }
        folders[rel] = folder
        groupsCache[rel] = nil
        saveFolder(rel)
    }

    private func scanFinished(_ rel: String) {
        scans[rel] = nil
        progress[rel] = nil
        groupsCache[rel] = nil
        let groups = groupsFor(rel)
        let bursts = groups.filter { $0.frames.count >= 2 }
        let files = loadFolder(rel)
        index[rel] = FolderIndex(raws: files.count, bursts: bursts.count,
                                 thumbs: bursts.prefix(3).compactMap { $0.frames.first.flatMap { files[$0.fileName]?.thumb } })
        try? JSON.write(index, to: config.libraryCacheDir.appendingPathComponent("index.json"))
        events.publish("library", ["path": rel])
    }

    private func thumbKey(_ rel: String, _ name: String, size: Int64, mtime: Double) -> String {
        stableHash(LibraryPath.join(rel, name)) + stableHash("\(name)|\(size)|\(Int64(mtime))")
    }

    // MARK: grouping

    private func groupsFor(_ rel: String) -> [Bursts.Burst] {
        if let g = groupsCache[rel] { return g }
        let files = loadFolder(rel)
        var infos = [FrameInfo]()
        var sigs = [String: SceneSignature]()
        for f in files.values {
            guard var info = f.info else { continue }
            info.id = f.name
            infos.append(info)
            if let s = f.sig.flatMap(SignatureCoding.decode) { sigs[f.name] = s }
        }
        var groups = Bursts.group(infos, signatures: sigs)
        if let o = overrides[rel], !(o.splits.isEmpty && o.joins.isEmpty) {
            let flat = groups.flatMap(\.frames)
            var starts = Set(groups.dropFirst().compactMap { $0.frames.first?.fileName })
            starts.subtract(o.joins)
            starts.formUnion(o.splits)
            var rebuilt = [Bursts.Burst]()
            var current = [FrameInfo]()
            for f in flat {
                if starts.contains(f.fileName), !current.isEmpty {
                    rebuilt.append(Bursts.Burst(frames: current))
                    current = []
                }
                current.append(f)
            }
            if !current.isEmpty { rebuilt.append(Bursts.Burst(frames: current)) }
            groups = rebuilt
        }
        groupsCache[rel] = groups
        return groups
    }

    private func dto(_ g: Bursts.Burst, folder: String) async -> BurstDTO {
        let files = loadFolder(folder)
        let first = g.frames[0]
        let verdict = Bursts.verdict(g)
        let title = first.captureTime.map(DateLabels.label) ?? (folder.isEmpty ? "Library" : LibraryPath.name(folder))
        var subtitle = ["\(g.frames.count) frames"]
        if !first.camera.isEmpty { subtitle.append(first.camera) }
        let id = first.fileName
        let jobs = await jobLookup?(LibraryPath.join(folder, id)) ?? []
        return BurstDTO(id: id, folder: folder, title: title, subtitle: subtitle.joined(separator: " · "),
                        camera: first.camera, lens: first.lens, exposure: first.exposureLabel,
                        size: "\(first.width)×\(first.height)", megapixels: Double(first.width * first.height) / 1e6,
                        ok: verdict.ok, verdict: verdict.message,
                        frames: g.frames.compactMap { i in files[i.fileName].map { frameDTO($0, folder: folder) } },
                        jobs: jobs)
    }

    private func frameDTO(_ f: ScannedFile, folder: String) -> FrameDTO {
        let i = f.info
        return FrameDTO(name: f.name, path: LibraryPath.join(folder, f.name), thumb: f.thumb, time: i?.captureTime,
                        clock: i?.captureTime.map(DateLabels.clock), camera: i?.camera ?? "", lens: i?.lens ?? "",
                        exposure: i?.exposureLabel ?? "", width: i?.width ?? 0, height: i?.height ?? 0,
                        fullRaw: i?.isFullRaw ?? false, error: f.error)
    }

    // MARK: storage

    private func cacheFile(_ rel: String) -> URL {
        config.libraryCacheDir.appendingPathComponent(stableHash("folder:" + rel) + ".json")
    }

    private func loadFolder(_ rel: String) -> [String: ScannedFile] {
        if let f = folders[rel] { return f }
        let files = (try? JSON.read([String: ScannedFile].self, from: cacheFile(rel))) ?? [:]
        folders[rel] = files
        return files
    }

    private func saveFolder(_ rel: String) {
        try? JSON.write(folders[rel] ?? [:], to: cacheFile(rel))
    }

    private func saveOverrides(_ rel: String) {
        groupsCache[rel] = nil
        try? JSON.write(overrides, to: config.burstsFile)
        events.publish("library", ["path": rel])
    }

    /// Drops cached scans and thumbnails (they come back as folders are opened).
    func clearCache() throws {
        guard scans.isEmpty else { throw APIError.conflict("A folder is being scanned; try again in a moment.") }
        folders = [:]
        groupsCache = [:]
        index = [:]
        try? FileManager.default.removeItem(at: config.libraryCacheDir)
        try? FileManager.default.removeItem(at: config.thumbsDir)
    }

    func thumbURL(_ key: String) -> URL? {
        guard key.count <= 80, key.hasSuffix(".jpg"), key.dropLast(4).allSatisfy({ $0.isHexDigit }) else { return nil }
        return config.thumbsDir.appendingPathComponent(key)
    }
}
