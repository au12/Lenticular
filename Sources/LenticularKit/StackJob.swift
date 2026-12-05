import Foundation
import CoreGraphics
import LenticularCore
import LenticularRaw

/// What a finished merge leaves behind for the result view. A class, so the big image is shared.
public final class JobResult: @unchecked Sendable {
    public let stack: StackResult
    public let merged: CGImage
    public let before: CGImage
    public let trust: CGImage?
    public let outputs: [URL]
    public let exposure: Float
    public let orientation: Int
    public let elapsed: TimeInterval
    /// Size of the merged image (it may already have been released from memory).
    public let width: Int
    public let height: Int
    public let sourceWidth: Int
    public let sourceHeight: Int
    /// The most detailed spot, in normalised upright display coordinates.
    public let bestLoupePoint: CGPoint
    private let lock = NSLock()
    private var full: RGBImage?
    private var referenceMosaic: Mosaic?

    init(stack: StackResult, merged: CGImage, before: CGImage, trust: CGImage?, outputs: [URL], exposure: Float,
         orientation: Int, elapsed: TimeInterval, referenceMosaic: Mosaic) {
        // keep the big pixels in one place only, so releasing them really frees the memory (and
        // drop what only the merge needed: every frame's motion field is a few hundred megabytes)
        var light = stack
        light.image = RGBImage(width: 1, height: 1)
        light.flows = [:]
        light.transforms = [:]
        self.stack = light
        self.merged = merged
        self.before = before
        self.trust = trust
        self.outputs = outputs
        self.exposure = exposure
        self.orientation = orientation
        self.elapsed = elapsed
        self.width = stack.image.width
        self.height = stack.image.height
        self.sourceWidth = referenceMosaic.width
        self.sourceHeight = referenceMosaic.height
        self.referenceMosaic = referenceMosaic
        self.full = stack.image
        let (su, sv) = Imaging.mostDetailed(stack.image)
        let (u, v) = Imaging.displayPoint(su, sv, orientation: orientation)
        self.bestLoupePoint = CGPoint(x: u, y: v)
    }

    public var megapixels: Double { Double(width * height) / 1e6 }
    public var sourceMegapixels: Double { Double(sourceWidth * sourceHeight) / 1e6 }

    /// Whether 100% crops are still available (the pixels of older merges are released).
    public var hasFullImage: Bool { lock.lock(); defer { lock.unlock() }; return full != nil }

    /// The merged image's size as displayed (after the camera's orientation).
    public var displaySize: (width: Int, height: Int) { orientation >= 5 ? (height, width) : (width, height) }

    /// 100% crops of the merge and of the reference frame around a normalised display point.
    public func loupe(u: Double, v: Double, size: Int) -> (merged: CGImage?, before: CGImage?) {
        loupe(u: u, v: v, width: size, height: size)
    }

    /// 100% crops of `width` × `height` display pixels around a normalised display point.
    public func loupe(u: Double, v: Double, width dw: Int, height dh: Int) -> (merged: CGImage?, before: CGImage?) {
        lock.lock()
        defer { lock.unlock() }
        guard let img = full, let mosaic = referenceMosaic else { return (nil, nil) }
        let (su, sv) = Imaging.sensorPoint(u, v, orientation: orientation)
        let sw = orientation >= 5 ? dh : dw, sh = orientation >= 5 ? dw : dh
        let w = max(1, min(sw, img.width)), h = max(1, min(sh, img.height))
        let cx = Int(su * Double(img.width)) - w / 2, cy = Int(sv * Double(img.height)) - h / 2
        let r = PixelRect(x: max(0, min(img.width - w, cx)), y: max(0, min(img.height - h, cy)), width: w, height: h)
        let crop = img.cropped(r)
        let o = stack.outputRect
        let ref: RGBImage
        if let sp = stack.sharpening {
            // the single frame gets the same capture sharpening, so the comparison is like for like
            let m = 24
            var b = Demosaic.render(mosaic, scale: stack.scale, rect: PixelRect(x: o.x + r.x - m, y: o.y + r.y - m, width: w + 2 * m, height: h + 2 * m))
            CaptureSharpen.apply(&b, parameters: sp, wb: stack.color.whiteBalance)
            ref = b.cropped(PixelRect(x: m, y: m, width: w, height: h))
        } else {
            ref = Demosaic.render(mosaic, scale: stack.scale, rect: PixelRect(x: o.x + r.x, y: o.y + r.y, width: w, height: h))
        }
        return (Imaging.render(crop, color: stack.color, exposure: exposure, orientation: orientation),
                Imaging.render(ref, color: stack.color, exposure: exposure, orientation: orientation))
    }

    /// Frees the full-resolution pixels (previews stay).
    public func releaseFullImage() {
        lock.lock(); full = nil; referenceMosaic = nil; lock.unlock()
    }
}

/// One merge: decode → stack → export, observable by the UI.
@MainActor
public final class StackJob: ObservableObject, Identifiable {
    public enum Phase: Equatable {
        case decoding, stacking, exporting, done, failed(String), cancelled
    }
    public enum FrameState: Equatable {
        case waiting, decoded, aligned, rejected(String), failed(String)
    }

    public let id = UUID()
    public let frames: [FrameItem]
    @Published public private(set) var phase: Phase = .decoding
    @Published public private(set) var stage: StackProgress.Stage = .preparing
    @Published public private(set) var fraction: Double = 0
    @Published public private(set) var detail = "Reading RAW files"
    @Published public private(set) var frameStates: [FrameState]
    @Published public private(set) var result: JobResult?
    @Published public private(set) var engineName = ""
    @Published public private(set) var started = Date()
    @Published public private(set) var finished: Date?
    public var onFinish: ((StackJob) -> Void)?
    /// Where the result view's loupe should start (nil: the most detailed spot).
    public var preferredLoupe: CGPoint?
    let cancelToken = CancelToken()

    public init(frames: [FrameItem]) {
        self.frames = frames
        self.frameStates = Array(repeating: .waiting, count: frames.count)
    }

    public var isActive: Bool { phase == .decoding || phase == .stacking || phase == .exporting }

    public var elapsed: TimeInterval { (finished ?? Date()).timeIntervalSince(started) }

    /// Rough time left, from progress so far (nil until there is enough to go on).
    public var remaining: TimeInterval? {
        guard isActive, fraction > 0.08 else { return nil }
        let e = Date().timeIntervalSince(started)
        return max(0, e / fraction - e)
    }

    public func cancel() {
        guard isActive else { return }
        cancelToken.cancel()
    }

    // MARK: running

    public func start(settings: StackSettings, formats: [ExportFormat], outputFolder: URL, allowGPU: Bool) {
        let frames = self.frames
        let token = cancelToken
        let startedAt = started
        Diagnostics.event("job.start", ["frames": .int(frames.count), "formats": .string(formats.map(\.rawValue).joined(separator: ","))])
        Task.detached(priority: .userInitiated) { [self] in
            let throttle = Throttle()
            do {
                // 1. decode, a few files at a time
                let decoded = StackJob.decodeAll(frames, token: token) { i, state, n in
                    Task { @MainActor in
                        self.frameStates[i] = state
                        self.fraction = 0.15 * Double(n) / Double(frames.count)
                        self.detail = "Read \(n) of \(frames.count) RAW files"
                    }
                }
                if token.isCancelled { throw StackError.cancelled }
                let order = (0..<frames.count).filter { decoded[$0] != nil }
                let inputs = order.map { decoded[$0]! }

                // 2. stack
                let engine = Engines.best(allowGPU: allowGPU)
                await MainActor.run {
                    self.phase = .stacking
                    self.engineName = engine.name
                }
                let pipeline = StackPipeline(engine: engine)
                var s = settings
                if let r = settings.referenceIndex { s.referenceIndex = order.firstIndex(of: r) }
                let result = try pipeline.run(inputs, settings: s, cancel: token) { p in
                    guard throttle.ready(p.stage == .done) else { return }
                    Task { @MainActor in
                        self.stage = p.stage
                        self.fraction = 0.15 + 0.75 * p.fraction
                        self.detail = p.detail
                    }
                }
                let engineUsed = engine.name
                await MainActor.run {
                    self.engineName = engineUsed
                    for f in result.frames where f.index < order.count {
                        self.frameStates[order[f.index]] = f.kept ? .aligned : .rejected(f.reason ?? "Left out")
                    }
                    self.phase = .exporting
                    self.detail = "Writing files"
                }

                // 3. export
                let refInput = inputs[result.referenceIndex]
                let ctx = ExportContext(result: result, software: "Lenticular \(BuildInfo.version)",
                                        sourceFiles: inputs.map(\.info.fileName))
                try FileManager.default.createDirectory(at: outputFolder, withIntermediateDirectories: true)
                let base = (refInput.info.fileName as NSString).deletingPathExtension
                var outputs = [URL]()
                for (k, f) in formats.enumerated() {
                    if token.isCancelled { throw StackError.cancelled }
                    let url = StackJob.unique(outputFolder.appendingPathComponent(Exporter.fileName(base: base, scale: result.scale, format: f)))
                    await MainActor.run { self.detail = "Writing \(url.lastPathComponent)" }
                    do {
                        if f.needsPlatformEncoder {
                            try Imaging.write(result.image, format: f, context: ctx, to: url)
                        } else {
                            try Exporter.write(result.image, format: f, context: ctx, to: url)
                        }
                        outputs.append(url)
                        Diagnostics.event("export.done", ["format": .string(f.rawValue), "file": .string(url.lastPathComponent)])
                    } catch {
                        Diagnostics.event("export.failed", ["format": .string(f.rawValue), "error": .string(error.localizedDescription)])
                        throw error
                    }
                    let frac = 0.9 + 0.08 * Double(k + 1) / Double(max(1, formats.count))
                    await MainActor.run { self.fraction = frac }
                }

                // 4. previews
                let jr = StackJob.makeResult(result, reference: refInput, outputs: outputs, elapsed: Date().timeIntervalSince(startedAt))
                await MainActor.run {
                    self.result = jr
                    self.fraction = 1
                    self.stage = .done
                    self.phase = .done
                    self.finished = Date()
                    self.detail = "Done"
                    self.onFinish?(self)
                }
            } catch {
                let cancelled = (error as? StackError) == .cancelled || token.isCancelled
                Diagnostics.event(cancelled ? "job.cancelled" : "stack.failed", ["error": .string(error.localizedDescription)])
                let message = error.localizedDescription
                await MainActor.run {
                    self.phase = cancelled ? .cancelled : .failed(message)
                    self.finished = Date()
                    self.onFinish?(self)
                }
            }
        }
    }

    /// A merge of in-memory frames (demo mode, the GPU check) without export.
    public func startInMemory(_ inputs: [StackInput], settings: StackSettings, allowGPU: Bool) {
        let token = cancelToken
        let startedAt = started
        Task.detached(priority: .userInitiated) { [self] in
            let throttle = Throttle()
            do {
                let engine = Engines.best(allowGPU: allowGPU)
                await MainActor.run {
                    self.phase = .stacking
                    self.engineName = engine.name
                    self.frameStates = Array(repeating: .decoded, count: inputs.count)
                }
                let result = try StackPipeline(engine: engine).run(inputs, settings: settings, cancel: token) { p in
                    guard throttle.ready(p.stage == .done) else { return }
                    Task { @MainActor in
                        self.stage = p.stage
                        self.fraction = 0.1 + 0.9 * p.fraction
                        self.detail = p.detail
                    }
                }
                let jr = StackJob.makeResult(result, reference: inputs[result.referenceIndex], outputs: [], elapsed: Date().timeIntervalSince(startedAt))
                let engineUsed = engine.name
                await MainActor.run {
                    self.engineName = engineUsed
                    for f in result.frames where f.index < self.frameStates.count {
                        self.frameStates[f.index] = f.kept ? .aligned : .rejected(f.reason ?? "Left out")
                    }
                    self.result = jr
                    self.fraction = 1
                    self.stage = .done
                    self.phase = .done
                    self.finished = Date()
                    self.onFinish?(self)
                }
            } catch {
                let message = error.localizedDescription
                await MainActor.run {
                    self.phase = .failed(message)
                    self.finished = Date()
                }
            }
        }
    }

    /// Freezes the job mid-merge (demo screenshots).
    public func freeze(stage: StackProgress.Stage, fraction: Double, states: [FrameState], detail: String) {
        self.started = Date().addingTimeInterval(-19)
        self.phase = .stacking
        self.stage = stage
        self.fraction = fraction
        self.frameStates = states
        self.detail = detail
        self.engineName = Engines.gpu().status.available ? "GPU (\(Engines.gpu().status.name))" : "CPU"
    }

    /// Decodes every frame, a few at a time (each decode is itself multithreaded).
    nonisolated static func decodeAll(_ frames: [FrameItem], token: CancelToken,
                                      progress: @escaping @Sendable (Int, FrameState, Int) -> Void) -> [Int: StackInput] {
        let decoded = Locked([Int: StackInput]())
        let done = Locked(0)
        let group = DispatchGroup()
        let gate = DispatchSemaphore(value: max(1, min(3, ProcessInfo.processInfo.activeProcessorCount / 3)))
        for (i, f) in frames.enumerated() {
            gate.wait()
            if token.isCancelled { gate.signal(); break }
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { gate.signal(); group.leave() }
                let state: FrameState
                do {
                    let d = try Diagnostics.time("decode", ["file": .string(f.url.lastPathComponent)]) { try RawDecoder.decode(f.url) }
                    decoded.with { $0[i] = StackInput(mosaic: d.mosaic, info: d.info) }
                    state = .decoded
                } catch {
                    Diagnostics.log(.warning, "decode failed: \(error.localizedDescription)")
                    state = .failed(error.localizedDescription)
                }
                let n = done.with { v -> Int in v += 1; return v }
                progress(i, state, n)
            }
        }
        group.wait()
        return decoded.current
    }

    nonisolated static func makeResult(_ result: StackResult, reference: StackInput, outputs: [URL], elapsed: TimeInterval) -> JobResult {
        let preview = result.image.fitted(longSide: 2400)
        let exposure = ToneMap.autoExposure(preview, wb: result.color.whiteBalance)
        let orientation = reference.info.orientation
        let merged = Imaging.render(preview, color: result.color, exposure: exposure, orientation: orientation)
        // the reference frame in the same geometry as the preview
        let ps = Double(preview.width) / Double(result.image.width)
        let o = result.outputRect
        let beforeImg = Demosaic.render(reference.mosaic, scale: result.scale * ps,
                                        rect: PixelRect(x: Int(Double(o.x) * ps), y: Int(Double(o.y) * ps), width: preview.width, height: preview.height))
        let before = Imaging.render(beforeImg, color: result.color, exposure: exposure, orientation: orientation)
        // trust overlay cropped to the output area (trust map cells are 8 proxy px = 16 raw px)
        var trust: CGImage? = nil
        let tm = result.trustMap
        let cell = 16.0 * result.scale
        let x0 = Int(Double(o.x) / cell), y0 = Int(Double(o.y) / cell)
        let tw = max(1, min(tm.width - x0, Int(ceil(Double(o.width) / cell)))), th = max(1, min(tm.height - y0, Int(ceil(Double(o.height) / cell))))
        if x0 >= 0, y0 >= 0, x0 + tw <= tm.width, y0 + th <= tm.height {
            var crop = Plane(width: tw, height: th)
            for y in 0..<th { for x in 0..<tw { crop[x, y] = tm[x0 + x, y0 + y] } }
            trust = Imaging.trustOverlay(crop, frames: result.mergedFrameCount, orientation: orientation)
        }
        let fallback = Imaging.cgImage(rgb: [0, 0, 0], width: 1, height: 1)!
        return JobResult(stack: result, merged: merged ?? fallback, before: before ?? fallback, trust: trust, outputs: outputs,
                         exposure: exposure, orientation: orientation, elapsed: elapsed, referenceMosaic: reference.mosaic)
    }

    nonisolated static func unique(_ url: URL) -> URL {
        guard FileManager.default.fileExists(atPath: url.path) else { return url }
        let base = url.deletingPathExtension().lastPathComponent, ext = url.pathExtension
        for n in 2..<1000 {
            let u = url.deletingLastPathComponent().appendingPathComponent("\(base) \(n).\(ext)")
            if !FileManager.default.fileExists(atPath: u.path) { return u }
        }
        return url
    }
}

/// Lets through at most ~30 UI updates a second.
final class Throttle: @unchecked Sendable {
    private let lock = NSLock()
    private var last = Date.distantPast
    func ready(_ force: Bool = false) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        if force || now.timeIntervalSince(last) > 0.033 { last = now; return true }
        return false
    }
}
