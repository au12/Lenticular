import Foundation
import CoreGraphics
import LenticularCore
import LenticularRaw

/// One RAW file in a burst.
public struct FrameItem: Identifiable, Hashable, Sendable {
    public var id: String { info.id }
    public let url: URL
    public var info: FrameInfo
    public var included: Bool = true

    public init(url: URL, info: FrameInfo) {
        self.url = url
        self.info = info
    }

    public static func == (a: FrameItem, b: FrameItem) -> Bool { a.id == b.id && a.included == b.included }
    public func hash(into h: inout Hasher) { h.combine(id) }
}

/// A burst of frames to merge, with its settings and its job.
@MainActor
public final class BurstItem: ObservableObject, Identifiable {
    public let id = UUID()
    @Published public var frames: [FrameItem]
    /// nil: Lenticular picks the reference.
    @Published public var referenceID: String?
    @Published public var job: StackJob?
    @Published public var thumbnails: [String: CGImage] = [:]
    public let createdAt = Date()

    public init(frames: [FrameItem]) {
        self.frames = frames
    }

    public var included: [FrameItem] { frames.filter(\.included) }

    public var title: String {
        guard let f = frames.first else { return "Empty burst" }
        if let d = f.info.captureTime {
            let df = DateFormatter()
            df.setLocalizedDateFormatFromTemplate("MMMdjmm")
            return df.string(from: d)
        }
        return f.url.deletingLastPathComponent().lastPathComponent
    }

    public var subtitle: String {
        let f = frames.first?.info
        var parts = ["\(included.count) of \(frames.count) frames"]
        if let c = f?.camera, !c.isEmpty { parts.append(c) }
        return parts.joined(separator: " · ")
    }

    public var verdict: (ok: Bool, message: String) {
        Bursts.verdict(Bursts.Burst(frames: included.map(\.info)))
    }

    public var isRunning: Bool {
        guard let j = job else { return false }
        switch j.phase {
        case .decoding, .stacking, .exporting: return true
        default: return false
        }
    }

    public func toggle(_ frame: FrameItem) {
        guard let i = frames.firstIndex(where: { $0.id == frame.id }) else { return }
        frames[i].included.toggle()
        if !frames[i].included && referenceID == frame.id { referenceID = nil }
    }

    func loadThumbnails() {
        let items = frames
        Task.detached(priority: .utility) { [self] in
            for f in items {
                guard let img = Imaging.thumbnail(for: f.url, orientation: f.info.orientation, maxPixel: 360) else { continue }
                await MainActor.run { self.thumbnails[f.id] = img }
            }
        }
    }
}

/// The app's document: every imported burst.
@MainActor
public final class AppModel: ObservableObject {
    @Published public var bursts: [BurstItem] = []
    /// Selected bursts (the sidebar allows several, for merging).
    @Published public var selection: Set<UUID> = []
    @Published public var importing = false
    @Published public var importStatus = ""
    @Published public var notice: String?
    public var onJobFinished: ((BurstItem, StackJob) -> Void)?
    private var queue: [UUID] = []

    public init() {}

    /// The burst shown in detail: the only selected one.
    public var selected: BurstItem? {
        guard selection.count == 1, let id = selection.first else { return nil }
        return bursts.first { $0.id == id }
    }

    /// Selected bursts in sidebar order.
    public var selectedBursts: [BurstItem] { bursts.filter { selection.contains($0.id) } }

    /// Files and folders (searched one level deep) → bursts.
    public func open(_ urls: [URL]) {
        let known = Set(bursts.flatMap { $0.frames.map { $0.url.standardizedFileURL.path } })
        importing = true
        importStatus = "Reading files…"
        Task.detached(priority: .userInitiated) { [self] in
            var files = [URL]()
            for u in urls {
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir) else { continue }
                if isDir.boolValue {
                    let items = (try? FileManager.default.contentsOfDirectory(at: u, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
                    files += items.filter { RawDecoder.extensions.contains($0.pathExtension.lowercased()) }
                } else if RawDecoder.extensions.contains(u.pathExtension.lowercased()) {
                    files.append(u)
                }
            }
            files = files.filter { !known.contains($0.standardizedFileURL.path) }
            let found = files.count
            let collected = Locked([FrameInfo?](repeating: nil, count: files.count))
            let fingerprints = Locked([SceneSignature?](repeating: nil, count: files.count))
            let list = files
            DispatchQueue.concurrentPerform(iterations: list.count) { i in
                let info = try? RawDecoder.info(list[i])
                // a thumbnail-sized look at the scene lets a pause between shots be bridged
                let sig = info == nil ? nil : Imaging.signature(for: list[i])
                collected.with { $0[i] = info }
                fingerprints.with { $0[i] = sig }
            }
            let infos = collected.current
            var ids = [String: URL]()
            var signatures = [String: SceneSignature]()
            for (i, u) in files.enumerated() {
                guard let inf = infos[i] else { continue }
                ids[inf.id] = u
                if let s = fingerprints.current[i] { signatures[inf.id] = s }
            }
            let byID = ids
            let groups = Bursts.group(infos.compactMap { $0 }, signatures: signatures)
            let unreadable = infos.filter { $0 == nil }.count
            // why each burst ended (for the diagnostics bundle when grouping looks wrong)
            var splits = [String]()
            for k in 0..<max(0, groups.count - 1) {
                if let a = groups[k].frames.last, let b = groups[k + 1].frames.first, let why = Bursts.split(a, b, signatures: signatures) {
                    var gap = ""
                    if let ta = a.captureTime, let tb = b.captureTime { gap = String(format: " %.1fs", tb.timeIntervalSince(ta)) }
                    splits.append("\(a.fileName)→\(b.fileName): \(why)\(gap)")
                }
            }
            Diagnostics.event("import", ["files": .int(found), "bursts": .int(groups.count), "unreadable": .int(unreadable),
                                         "fingerprints": .int(signatures.count), "splits": .string(splits.prefix(40).joined(separator: "; "))])
            await MainActor.run {
                var firstNew: UUID?
                for g in groups {
                    let items = g.frames.compactMap { inf -> FrameItem? in byID[inf.id].map { FrameItem(url: $0, info: inf) } }
                    guard !items.isEmpty else { continue }
                    let b = BurstItem(frames: items)
                    self.bursts.append(b)
                    b.loadThumbnails()
                    if firstNew == nil { firstNew = b.id }
                }
                if let n = firstNew { self.selection = [n] }
                self.importing = false
                if found == 0 {
                    self.notice = urls.isEmpty ? nil : "No new RAW files there."
                } else if unreadable > 0 {
                    self.notice = "\(unreadable) file\(unreadable == 1 ? "" : "s") couldn't be read and were skipped."
                }
            }
        }
    }

    /// Adds an in-memory burst (demo mode).
    public func add(_ burst: BurstItem) {
        bursts.append(burst)
        selection = [burst.id]
    }

    public func remove(_ burst: BurstItem) {
        remove(ids: [burst.id])
    }

    public func remove(ids: Set<UUID>) {
        for b in bursts where ids.contains(b.id) { b.job?.cancel(); b.job?.result?.releaseFullImage() }
        queue.removeAll { ids.contains($0) }
        let first = bursts.firstIndex { ids.contains($0.id) } ?? 0
        bursts.removeAll { ids.contains($0.id) }
        selection.subtract(ids)
        if selection.isEmpty, !bursts.isEmpty { selection = [bursts[min(first, bursts.count - 1)].id] }
    }

    public func clearFinished() {
        let done = Set(bursts.filter { $0.job?.phase == .done }.map(\.id))
        for b in bursts where done.contains(b.id) { b.job?.result?.releaseFullImage() }
        bursts.removeAll { done.contains($0.id) }
        selection.subtract(done)
        if selection.isEmpty, let f = bursts.first { selection = [f.id] }
    }

    // MARK: merging and splitting

    /// Why these bursts can't become one (nil when they can).
    public func mergeProblem(_ ids: Set<UUID>) -> String? {
        let parts = bursts.filter { ids.contains($0.id) }
        if parts.count < 2 { return "Select two or more bursts to merge." }
        if parts.contains(where: { $0.isRunning || isQueued($0) }) { return "One of them is being stacked; wait for it or cancel it first." }
        return Bursts.mergeProblem(parts.flatMap { $0.frames.map(\.info) })
    }

    /// Combines bursts into one, in capture order, before stacking. Left-out frames stay left out;
    /// finished results stay on disk but the new burst starts fresh.
    public func merge(_ ids: Set<UUID>) {
        if let p = mergeProblem(ids) { notice = p; return }
        let parts = bursts.filter { ids.contains($0.id) }
        var seen = Set<String>()
        let all = parts.flatMap(\.frames).filter { seen.insert($0.id).inserted }
        let order = Bursts.ordered(all.map(\.info)).map(\.id)
        let rank = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0) })
        let frames = all.sorted { (rank[$0.id] ?? 0) < (rank[$1.id] ?? 0) }
        let merged = BurstItem(frames: frames)
        for p in parts { merged.thumbnails.merge(p.thumbnails) { a, _ in a } }
        merged.referenceID = parts.compactMap(\.referenceID).first
        let at = bursts.firstIndex { ids.contains($0.id) } ?? bursts.count
        for p in parts { p.job?.result?.releaseFullImage() }
        bursts.removeAll { ids.contains($0.id) }
        bursts.insert(merged, at: min(at, bursts.count))
        selection = [merged.id]
        if merged.thumbnails.count < frames.count { merged.loadThumbnails() }
        Diagnostics.event("merge-bursts", ["bursts": .int(parts.count), "frames": .int(frames.count)])
    }

    /// Splits a burst in two: frames before `frameID` stay, the rest become a new burst after it.
    public func split(_ burst: BurstItem, at frameID: String) {
        guard !burst.isRunning, !isQueued(burst), let k = burst.frames.firstIndex(where: { $0.id == frameID }), k > 0 else { return }
        let tail = Array(burst.frames[k...])
        let rest = BurstItem(frames: tail)
        for f in tail { rest.thumbnails[f.id] = burst.thumbnails[f.id] }
        if let r = burst.referenceID, tail.contains(where: { $0.id == r }) { rest.referenceID = r; burst.referenceID = nil }
        burst.frames.removeSubrange(k...)
        burst.job?.result?.releaseFullImage()
        burst.job = nil
        let at = (bursts.firstIndex { $0.id == burst.id } ?? bursts.count - 1) + 1
        bursts.insert(rest, at: min(at, bursts.count))
        Diagnostics.event("split-burst", ["kept": .int(burst.frames.count), "split": .int(tail.count)])
    }

    // MARK: stacking

    public func stack(_ burst: BurstItem) {
        guard !burst.isRunning else { return }
        if bursts.contains(where: { $0.isRunning }) {
            if !queue.contains(burst.id) { queue.append(burst.id) }
            notice = "Queued: it starts when the current burst finishes."
            return
        }
        start(burst)
    }

    public func stackAll() {
        for b in bursts where b.job == nil || b.job?.phase != .done { stack(b) }
    }

    /// Stacks every selected burst, one after another.
    public func stackSelected() {
        for b in selectedBursts { stack(b) }
    }

    public var queuedCount: Int { queue.count }
    public func isQueued(_ b: BurstItem) -> Bool { queue.contains(b.id) }

    private func start(_ burst: BurstItem) {
        let prefs = Preferences.shared
        let frames = burst.included
        guard frames.count >= 3 else { notice = "A burst needs at least 3 frames."; return }
        var settings = StackSettings()
        settings.scale = prefs.scale.value
        if let first = frames.first?.info, first.width > 0, first.height > 0 {
            settings.aspectLock = prefs.aspect.ratio(frameAspect: Double(first.width) / Double(first.height))
        }
        settings.dropBlurryFrames = prefs.dropBlurry
        settings.removeMovingObjects = prefs.removeMoving
        settings.smoothMotion = prefs.smoothMotion
        settings.verify = prefs.verify
        settings.sharpen = prefs.sharpen.strength
        if let r = burst.referenceID { settings.referenceIndex = frames.firstIndex { $0.id == r } }
        // A merge needs the memory: earlier merges (this burst's included) keep their previews but
        // give back their full-size pixels now, not when this one is done.
        for b in bursts { b.job?.result?.releaseFullImage() }
        let job = StackJob(frames: frames)
        burst.job = job
        job.onFinish = { [weak self, weak burst] j in
            guard let self, let burst else { return }
            // only the newest merge keeps its full-size pixels for the loupe
            for other in self.bursts where other.id != burst.id { other.job?.result?.releaseFullImage() }
            self.onJobFinished?(burst, j)
            self.startNext()
        }
        job.start(settings: settings, formats: prefs.orderedFormats, outputFolder: prefs.folder(for: frames[0].url), allowGPU: prefs.useGPU)
    }

    private func startNext() {
        while let id = queue.first {
            queue.removeFirst()
            if let b = bursts.first(where: { $0.id == id }) { start(b); return }
        }
    }

    public func cancel(_ burst: BurstItem) {
        queue.removeAll { $0 == burst.id }
        burst.job?.cancel()
    }
}
