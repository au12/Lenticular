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
    @Published public var selection: UUID?
    @Published public var importing = false
    @Published public var importStatus = ""
    @Published public var notice: String?
    public var onJobFinished: ((BurstItem, StackJob) -> Void)?
    private var queue: [UUID] = []

    public init() {}

    public var selected: BurstItem? { bursts.first { $0.id == selection } }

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
            let list = files
            DispatchQueue.concurrentPerform(iterations: list.count) { i in
                let info = try? RawDecoder.info(list[i])
                collected.with { $0[i] = info }
            }
            let infos = collected.current
            var ids = [String: URL]()
            for (i, u) in files.enumerated() { if let inf = infos[i] { ids[inf.id] = u } }
            let byID = ids
            let groups = Bursts.group(infos.compactMap { $0 })
            let unreadable = infos.filter { $0 == nil }.count
            Diagnostics.event("import", ["files": .int(found), "bursts": .int(groups.count), "unreadable": .int(unreadable)])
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
                if let n = firstNew { self.selection = n }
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
        selection = burst.id
    }

    public func remove(_ burst: BurstItem) {
        burst.job?.cancel()
        bursts.removeAll { $0.id == burst.id }
        if selection == burst.id { selection = bursts.first?.id }
    }

    public func clearFinished() {
        bursts.removeAll { $0.job?.phase == .done }
        if selected == nil { selection = bursts.first?.id }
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
        settings.verify = prefs.verify
        if let r = burst.referenceID { settings.referenceIndex = frames.firstIndex { $0.id == r } }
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
