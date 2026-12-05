import Foundation

/// Renders merged pixels. The CPU engine is the reference; LenticularKit adds a Metal engine.
public protocol MergeEngine: AnyObject {
    var name: String { get }
    func render(frames: [MergeFrame], precision: PrecisionMap, settings: MergeSettings, rect: PixelRect,
                defects: DefectMap?, progress: @escaping (Double) -> Void, cancelled: @escaping () -> Bool) throws -> RGBImage
    /// Several small areas at once (verify's repairs); engines with upload costs override it.
    func renderPatches(frames: [MergeFrame], precision: PrecisionMap, settings: MergeSettings, rects: [PixelRect],
                       defects: DefectMap?, progress: @escaping (Double) -> Void, cancelled: @escaping () -> Bool) throws -> [RGBImage]
    /// Releases whatever the engine kept for this run.
    func finish()
}

extension MergeEngine {
    public func renderPatches(frames: [MergeFrame], precision: PrecisionMap, settings: MergeSettings, rects: [PixelRect],
                              defects: DefectMap?, progress: @escaping (Double) -> Void, cancelled: @escaping () -> Bool) throws -> [RGBImage] {
        try rects.map { try render(frames: frames, precision: precision, settings: settings, rect: $0, defects: defects,
                                   progress: { _ in }, cancelled: cancelled) }
    }
    public func finish() {}
}

public final class CPUMergeEngine: MergeEngine {
    public init() {}
    public var name: String { "CPU (\(Parallel.cores) cores)" }
    public func render(frames: [MergeFrame], precision: PrecisionMap, settings: MergeSettings, rect: PixelRect,
                       defects: DefectMap?, progress: @escaping (Double) -> Void, cancelled: @escaping () -> Bool) throws -> RGBImage {
        CPUMerge.render(frames: frames, precision: precision, settings: settings, rect: rect, defects: defects,
                        progress: progress, cancelled: cancelled)
    }
}

public final class CancelToken: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    public init() {}
    public var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return flag }
    public func cancel() { lock.lock(); flag = true; lock.unlock() }
}

public enum StackError: Error, LocalizedError, Equatable {
    case notEnoughFrames(Int)
    case mismatchedFrames(String)
    case alignmentFailed(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .notEnoughFrames(let n):
            return n == 0 ? "No usable frames." : "Only \(n) usable frame\(n == 1 ? "" : "s"); a merge needs at least 3, and 8 or more for real super-resolution."
        case .mismatchedFrames(let s): return s
        case .alignmentFailed(let s): return "Alignment failed: \(s)"
        case .cancelled: return "Cancelled."
        }
    }
}

public struct StackSettings: Codable, Sendable, Equatable {
    /// Output scale; nil lets the scale advisor pick.
    public var scale: Double? = nil
    /// Lock the crop to this width/height ratio (nil: largest area).
    public var aspectLock: Double? = nil
    /// Minimum frames that must cover every kept pixel (nil: automatic).
    public var minimumFrames: Int? = nil
    public var dropBlurryFrames = true
    /// Compare against the burst's consensus instead of the reference (erases passers-by).
    public var removeMovingObjects = false
    public var verify = true
    public var crop = true
    public var referenceIndex: Int? = nil
    public var excludedFrames: Set<Int> = []
    /// Beyond this many frames the extra ones add little but memory; the sharpest are kept.
    public var maxFrames: Int? = 30
    /// Median on the colour differences after merging (removes moiré colour in fine repeating detail).
    public var suppressFalseColor = true
    /// Residual motion below this (proxy pixels) is treated as measurement noise. 0 keeps every correction.
    public var flowDeadband: Float = 0.25
    /// Dense (per-pixel) refinement of the residual motion after the tile flow.
    public var denseAlignment = true
    /// Even out brightness that differs smoothly between frames (vignetting that moved with the
    /// camera, light that changed during the burst).
    public var evenBrightness = true
    /// Kernel parameters instead of the ones picked from the burst's SNR (testing).
    public var kernel: KernelParameters? = nil
    /// Capture sharpening after the merge: 0 off, 1 natural (undoes what the merge itself blurs),
    /// up to 1.5 for crisper output.
    public var sharpen: Float = 1
    /// Measure the lens's lateral chromatic aberration (colour fringes that grow towards the
    /// corners) on the reference and correct it while merging.
    public var correctChromaticAberration = true
    /// A measurement to use instead of measuring (testing: a crop's centre isn't the lens's).
    public var chromaticAberration: LateralCA? = nil
    /// What moves by itself through the whole burst (flowing water, waves, foliage in the wind) is
    /// blended like a long exposure instead of frozen as in the reference frame. People and cars
    /// passing through are still left out.
    public var smoothMotion = false
    public init() {}
}

public struct StackProgress: Sendable {
    public enum Stage: String, Sendable, CaseIterable {
        case preparing = "Preparing frames"
        case scoring = "Scoring sharpness"
        case matching = "Matching features"
        case solving = "Solving alignment"
        case flow = "Fixing parallax"
        case trust = "Checking every pixel"
        case planning = "Planning scale and crop"
        case merging = "Merging"
        case verifying = "Verifying"
        case done = "Done"
    }
    public var stage: Stage
    public var fraction: Double      // overall, 0...1
    public var detail: String
}

public struct FrameReport: Codable, Sendable, Identifiable {
    public var id: Int { index }
    public var index: Int
    public var name: String
    public var kept: Bool
    public var reason: String?
    public var isReference: Bool = false
    public var sharpness: Double = 0       // relative to the sharpest frame
    public var inliers: Int = 0
    public var alignmentError: Double = 0  // proxy pixels
    public var gain: Double = 1
    public var shift: Double = 0           // raw pixels from the reference
    public var rotation: Double = 0        // degrees
    public var flowRMS: Double = 0         // raw pixels of residual motion fixed locally
    /// Smallest and largest brightness correction applied (1 = none).
    public var brightnessMin: Double = 1
    public var brightnessMax: Double = 1
    public var trust: Double = 0           // mean robustness
    public var repairedTiles: Int = 0
}

public struct QualityReport: Codable, Sendable {
    public var score: Int
    public var summary: String
    public var details: [String]
}

public struct StackResult: Sendable {
    public var image: RGBImage               // linear camera RGB, cropped
    public var scale: Double
    public var outputRect: PixelRect         // in full output pixels
    public var referenceIndex: Int
    public var frames: [FrameReport]
    public var advice: ScaleAdvice
    public var color: CameraColor
    public var coverage: AutoCrop.Coverage
    public var minimumFrames: Int
    public var trustMap: Plane               // mean trust on a coarse grid of the reference
    public var alignmentRMSE: Double
    public var timings: [String: Double]
    public var warnings: [String]
    public var quality: QualityReport
    public var engine: String
    public var referenceInfo: FrameInfo
    public var mergedFrameCount: Int
    /// Reference proxy -> frame proxy, and the residual flow, for every merged frame (by input index).
    public var transforms: [Int: Mat3] = [:]
    public var flows: [Int: FlowField] = [:]
    /// Capture sharpening applied to `image` (the same goes on any before/after comparison).
    public var sharpening: CaptureSharpen.Parameters? = nil
    /// Share of the frame that moves by itself through the burst (water, foliage), frozen as the
    /// reference saw it or, with `smoothMotion`, blended like a long exposure.
    public var motionCoverage: Double = 0
}

public struct StackInput: Sendable {
    public var mosaic: Mosaic
    public var info: FrameInfo
    public init(mosaic: Mosaic, info: FrameInfo) { self.mosaic = mosaic; self.info = info }
}

/// The whole stack, from decoded frames to the merged, cropped image.
public final class StackPipeline {
    public let engine: MergeEngine
    /// Optional dense-flow seed for big parallax (LenticularKit plugs Vision's optical flow in here).
    public var flowSeed: ((Plane, Plane, Mat3) -> FlowField?)?

    public init(engine: MergeEngine = CPUMergeEngine()) {
        self.engine = engine
    }

    public func run(_ inputs: [StackInput], settings: StackSettings, cancel: CancelToken = CancelToken(),
                    progress: @escaping (StackProgress) -> Void = { _ in }) throws -> StackResult {
        var timings = [String: Double]()
        var warnings = [String]()
        func stage<T>(_ name: String, _ body: () throws -> T) rethrows -> T {
            let t0 = DispatchTime.now().uptimeNanoseconds
            let r = try Diagnostics.time("stage." + name, [:], body)
            timings[name] = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e9
            return r
        }
        func report(_ s: StackProgress.Stage, _ f: Double, _ d: String = "") {
            progress(StackProgress(stage: s, fraction: min(1, max(0, f)), detail: d))
        }
        func check() throws { if cancel.isCancelled { throw StackError.cancelled } }
        defer { engine.finish() }

        // ---------------------------------------------------------------- validate
        report(.preparing, 0.01, "\(inputs.count) frames")
        var reports = inputs.enumerated().map { FrameReport(index: $0.offset, name: $0.element.info.fileName, kept: true) }
        guard let first = inputs.first else { throw StackError.notEnoughFrames(0) }
        var active = [Int]()
        for (i, inp) in inputs.enumerated() {
            if settings.excludedFrames.contains(i) { reports[i].kept = false; reports[i].reason = "Excluded by you"; continue }
            if !inp.info.isFullRaw { reports[i].kept = false; reports[i].reason = "Not a full RAW (sRAW/mRAW has no Bayer data)"; continue }
            if inp.mosaic.width != first.mosaic.width || inp.mosaic.height != first.mosaic.height || inp.mosaic.cfa != first.mosaic.cfa {
                reports[i].kept = false; reports[i].reason = "Different size or sensor layout from the rest"; continue
            }
            active.append(i)
        }
        guard active.count >= 3 else { throw StackError.notEnoughFrames(active.count) }
        Diagnostics.event("stack.start", ["frames": .int(inputs.count), "active": .int(active.count),
                                          "width": .int(first.mosaic.width), "height": .int(first.mosaic.height),
                                          "camera": .string(first.info.camera), "engine": .string(engine.name)])
        let wb = first.info.whiteBalance
        let mw = first.mosaic.width, mh = first.mosaic.height
        let pw = first.mosaic.proxyWidth, ph = first.mosaic.proxyHeight

        // ---------------------------------------------------------------- proxies, noise, sharpness
        var proxies = [Int: Plane]()
        var noise = [Float]()
        var sharp = [Int: Double]()
        try stage("score") {
            for (n, i) in active.enumerated() {
                try check()
                let p = inputs[i].mosaic.proxy(whiteBalance: wb)
                proxies[i] = p
                noise.append(inputs[i].mosaic.sqrtNoiseSigma())
                sharp[i] = Self.sharpness(p)
                report(.scoring, 0.02 + 0.08 * Double(n + 1) / Double(active.count), inputs[i].info.fileName)
            }
        }
        let noiseSigma = max(1e-4, LinAlg.median(noise))
        // "Sharp" is judged against the burst's upper quartile, so one odd frame (a different
        // scene, a busier crop) cannot make every other frame look soft.
        let sortedSharp = active.map { sharp[$0] ?? 0 }.sorted()
        let bestSharp = max(1e-12, sortedSharp[min(sortedSharp.count - 1, Int(Double(sortedSharp.count) * 0.75))])
        for i in active { reports[i].sharpness = min(1, (sharp[i] ?? 0) / bestSharp) }
        if settings.dropBlurryFrames {
            let keep = active.filter { (sharp[$0] ?? 0) / bestSharp >= 0.7 }
            if keep.count >= 3 {
                for i in active where !keep.contains(i) {
                    reports[i].kept = false
                    reports[i].reason = String(format: "Blurry (%.0f%% of the burst's typical detail)", 100 * (sharp[i] ?? 0) / bestSharp)
                }
                active = keep
            }
        }
        if let cap = settings.maxFrames, cap >= 3, active.count > cap {
            var keep = Array(active.sorted { (sharp[$0] ?? 0) > (sharp[$1] ?? 0) }.prefix(cap))
            if let r = settings.referenceIndex, active.contains(r), !keep.contains(r) { keep[keep.count - 1] = r }
            for i in active where !keep.contains(i) {
                reports[i].kept = false
                reports[i].reason = "Burst trimmed to its \(cap) sharpest frames"
            }
            active = active.filter { keep.contains($0) }
        }
        // initial reference: sharp and near the middle of the burst
        var ref: Int
        if let r = settings.referenceIndex, active.contains(r) { ref = r } else {
            let mid = Double(active.first! + active.last!) / 2
            ref = active.filter { (sharp[$0] ?? 0) >= 0.9 * bestSharp }.min { abs(Double($0) - mid) < abs(Double($1) - mid) } ?? active[0]
        }

        // ---------------------------------------------------------------- features and matching
        var features = [Int: FeatureSet]()
        var featureScale = 1.0
        try stage("features") {
            for (n, i) in active.enumerated() {
                try check()
                let (img, f) = Features.featureImage(from: proxies[i]!)
                featureScale = f
                features[i] = Features.detect(img, scaleToProxy: f)
                report(.matching, 0.10 + 0.08 * Double(n + 1) / Double(active.count), "\(features[i]!.count) keypoints")
            }
        }
        var edges = [MatchEdge]()
        var direct = [Int: RobustFit]()          // frame -> reference fits
        try stage("matching") {
            var pairsToDo = [(Int, Int)]()
            for (n, i) in active.enumerated() where i != ref {
                pairsToDo.append((i, ref))
                for step in 1...2 where n + step < active.count {
                    let j = active[n + step]
                    if j != ref && i != ref { pairsToDo.append((i, j)) }
                }
            }
            let thresh = 2.2 * featureScale
            for (n, (i, j)) in pairsToDo.enumerated() {
                try check()
                guard let fa = features[i], let fb = features[j] else { continue }
                let ms = Features.match(fa, fb)
                let pairs = ms.map { m -> PointPair in
                    let ka = fa.keypoints[m.a], kb = fb.keypoints[m.b]
                    return PointPair(Vec2(Double(ka.x) * fa.scaleToProxy, Double(ka.y) * fa.scaleToProxy),
                                     Vec2(Double(kb.x) * fb.scaleToProxy, Double(kb.y) * fb.scaleToProxy))
                }
                if let fit = Homography.estimate(pairs, threshold: thresh, width: Double(pw), height: Double(ph), seed: UInt64(i * 1000 + j)),
                   fit.inlierCount >= 14 {
                    let inl = zip(pairs, fit.inliers).filter { $0.1 }.map { $0.0 }
                    edges.append(MatchEdge(i: i, j: j, pairs: inl))
                    if j == ref { direct[i] = fit }
                }
                report(.matching, 0.18 + 0.12 * Double(n + 1) / Double(pairsToDo.count), "\(i)↔\(j)")
            }
        }

        // ---------------------------------------------------------------- initial placement + joint solve
        var G = [Int: Mat3]()          // frame -> reference
        G[ref] = .identity
        for (i, fit) in direct { G[i] = fit.transform }
        // chain frames without a direct link through their neighbours
        var changed = true
        while changed {
            changed = false
            for e in edges {
                if G[e.i] == nil, let gj = G[e.j], let fit = Homography.fitHomography(e.pairs) ?? Homography.fitSimilarity(e.pairs) {
                    G[e.i] = gj * fit; changed = true
                } else if G[e.j] == nil, let gi = G[e.i],
                          let fit = Homography.fitHomography(e.pairs.map { PointPair($0.b, $0.a) }) ?? Homography.fitSimilarity(e.pairs.map { PointPair($0.b, $0.a) }) {
                    G[e.j] = gi * fit; changed = true
                }
            }
        }
        // whole-frame fallback for frames with too little texture for keypoints
        for i in active where G[i] == nil {
            let (t, conf) = PhaseCorrelation.shift(reference: proxies[ref]!, frame: proxies[i]!)
            if conf > 6 {
                G[i] = .translation(-t.x, -t.y)
                warnings.append("\(inputs[i].info.fileName): few keypoints, aligned from the whole frame instead.")
                Diagnostics.event("align.phaseFallback", ["frame": .int(i), "confidence": .double(conf)])
            }
        }
        for i in active where G[i] == nil {
            reports[i].kept = false
            reports[i].reason = "Could not be matched to the other frames (a different scene, or almost no detail)"
        }
        active = active.filter { G[$0] != nil }
        guard active.count >= 3 else { throw StackError.notEnoughFrames(active.count) }

        report(.solving, 0.31, "\(edges.count) links")
        var solved = try stage("solve") { () -> JointSolve.Result in
            try check()
            let idx = Dictionary(uniqueKeysWithValues: active.enumerated().map { ($0.element, $0.offset) })
            let localEdges = edges.compactMap { e -> MatchEdge? in
                guard let a = idx[e.i], let b = idx[e.j] else { return nil }
                return MatchEdge(i: a, j: b, pairs: e.pairs)
            }
            let initial = active.map { G[$0]! }
            return JointSolve.solve(frameCount: active.count, reference: idx[ref]!, edges: localEdges, initial: initial,
                                    width: Double(pw), height: Double(ph), huber: 1.5 * featureScale)
        }
        // drop frames whose placement contradicts the rest
        do {
            let errs = solved.perFrameRMSE.filter { $0 > 0 }
            let med = errs.isEmpty ? 0 : LinAlg.median(errs)
            var keep = [Int](), keepG = [Mat3](), keepErr = [Double]()
            for (n, i) in active.enumerated() {
                let e = solved.perFrameRMSE[n]
                let g = solved.toReference[n]
                let plausible = Homography.isPlausible(g, width: Double(pw), height: Double(ph))
                    && Self.isHandheldMotion(g, width: Double(pw), height: Double(ph))
                if i != ref && (!plausible || (e > max(3 * featureScale, 4 * med) && active.count > 4)) {
                    reports[i].kept = false
                    reports[i].reason = plausible ? String(format: "Did not line up with the others (%.1f px error)", e * 2)
                        : "Too far from the others to be the same handheld burst"
                    continue
                }
                keep.append(i); keepG.append(g); keepErr.append(e)
            }
            if keep.count >= 3 && keep.count < active.count {
                active = keep
                solved.toReference = keepG
                solved.perFrameRMSE = keepErr
            }
        }
        for (n, i) in active.enumerated() { G[i] = solved.toReference[n]; reports[i].alignmentError = solved.perFrameRMSE[n] }
        for e in edges where e.j == ref { reports[e.i].inliers = e.pairs.count }
        Diagnostics.event("align.solved", ["rmse": .double(solved.rmse), "iterations": .int(solved.iterations), "frames": .int(active.count)])

        // ---------------------------------------------------------------- re-pick the reference for the biggest crop
        let minFrames = settings.minimumFrames ?? AutoCrop.defaultMinimumFrames(frameCount: active.count)
        if settings.referenceIndex == nil {
            var bestScore = -1.0, bestRef = ref
            for r in active where (sharp[r] ?? 0) >= 0.8 * bestSharp {
                guard let gr = G[r] else { continue }
                // H'_k = G_k^-1 ∘ G_r : new reference proxy -> frame proxy
                let al = active.compactMap { k -> (H: Mat3, flow: FlowField?, frameProxyWidth: Int, frameProxyHeight: Int)? in
                    guard let gk = G[k]?.inverse else { return nil }
                    return (gk * gr, nil, pw, ph)
                }
                let cov = AutoCrop.coverage(alignments: al, proxyWidth: pw, proxyHeight: ph, step: max(8, pw / 96))
                let rect = AutoCrop.rectangle(cov, minimumFrames: minFrames, aspect: settings.aspectLock)
                let score = Double(rect.area) * pow((sharp[r] ?? 0) / bestSharp, 0.5)
                if score > bestScore { bestScore = score; bestRef = r }
            }
            if bestRef != ref, let grInv = G[bestRef]?.inverse {
                // re-express every frame relative to the new reference
                for k in active { G[k] = grInv * G[k]! }
                ref = bestRef
            }
        }
        reports[ref].isReference = true
        var H = [Int: Mat3]()
        for k in active { H[k] = G[k]!.inverse ?? .identity }
        for k in active {
            let (angle, _) = H[k]!.rotationAndScale(at: Vec2(Double(pw) / 2, Double(ph) / 2))
            let c = Vec2(Double(pw) / 2, Double(ph) / 2)
            reports[k].rotation = angle * 180 / .pi
            reports[k].shift = (H[k]!.apply(c) - c).length * 2
        }

        // ---------------------------------------------------------------- exposure gains
        var gains = [Int: Float]()
        let refM = inputs[ref].mosaic
        for k in active {
            if k == ref { gains[k] = 1; continue }
            var ratios = [Float]()
            let m = inputs[k].mosaic
            let hk = H[k]!
            var rng = SplitMix64(seed: UInt64(k + 11))
            for _ in 0..<5000 {
                let qx = Int(rng.next() % UInt64(pw)), qy = Int(rng.next() % UInt64(ph))
                let p = hk.apply(Vec2(Double(qx) + 0.5, Double(qy) + 0.5))
                let fx = Int(p.x), fy = Int(p.y)
                if fx < 1 || fy < 1 || fx >= pw - 1 || fy >= ph - 1 { continue }
                let a = refM.quadLinear(qx, qy, wb: (wb[0], wb[2])), b = m.quadLinear(fx, fy, wb: (wb[0], wb[2]))
                if a > 0.03 && a < 0.75 && b > 0.03 && b < 0.75 { ratios.append(a / b) }
            }
            gains[k] = ratios.count > 200 ? min(2, max(0.5, LinAlg.median(ratios))) : 1
            reports[k].gain = Double(gains[k]!)
        }

        // ---------------------------------------------------------------- local flow (parallax fixer) and sharpness tiles
        let flowRef = FlowReference(proxy: proxies[ref]!,
                                    shifted: settings.denseAlignment ? inputs[ref].mosaic.shiftedProxy(whiteBalance: wb) : nil)
        var flows = [Int: FlowField]()
        let sharpTile = 64
        let stw = max(1, (pw + sharpTile - 1) / sharpTile), sth = max(1, (ph + sharpTile - 1) / sharpTile)
        var tileEnergy = [Int: [Float]]()
        var warpedLuma = [Int: [Float16]]()
        var localGains = [Int: GainField]()
        var motionSamples = [Int: [Float16]]()
        // Dense refinement after the tile flow, unless the burst is being cleaned of passers-by
        // (that mode uses the global alignment alone).
        var dense: DenseAlign.Options? = nil
        if settings.denseAlignment && !settings.removeMovingObjects {
            var o = DenseAlign.Options()
            o.cell = DenseAlign.Options.cell(frames: active.count, proxyWidth: pw, proxyHeight: ph)
            dense = o
        }
        let flowCell = dense?.cell ?? 16
        // The tile flow keeps its deadband: where the dense pass finds no evidence (flat or aliased
        // patches), a zero there is the safer answer than the tile flow's noise.
        let deadband = settings.flowDeadband
        try stage("flow") {
            for (n, k) in active.enumerated() {
                try check()
                var proxy = proxies[k]!
                let g = gains[k]!.squareRoot()
                if abs(g - 1) > 1e-4 { for i in 0..<proxy.data.count { proxy.data[i] *= g } }
                if k == ref {
                    flows[k] = FlowField.zero(proxyWidth: pw, proxyHeight: ph, tileSize: flowCell)
                } else {
                    let seed = flowSeed?(proxies[ref]!, proxy, H[k]!)
                    var (hk, f) = LocalAlign.refine(reference: flowRef, frame: proxy, H: H[k]!, seed: seed, deadband: deadband)
                    if f.maxMagnitude > 12 {
                        (hk, f) = LocalAlign.refine(reference: flowRef, frame: proxy, H: hk, extraSearch: 6, seed: seed ?? f,
                                                    deadband: deadband)
                    }
                    H[k] = hk
                    if settings.removeMovingObjects {
                        // Erasing mode: local flow would chase the passer-by and line it up across
                        // frames; only the global alignment is used, so whatever moves stays out.
                        flows[k] = FlowField.zero(proxyWidth: pw, proxyHeight: ph, tileSize: flowCell)
                    } else {
                        if let o = dense { f = DenseAlign.refine(reference: flowRef, frame: proxy, H: hk, initial: f, options: o) }
                        flows[k] = f
                        reports[k].flowRMS = f.rms * 2
                    }
                }
                // the frame lined up with the reference: for evening out brightness, and for finding
                // what moves by itself (water, foliage)
                let warped = k == ref ? proxy : LocalAlign.warpWithFlow(proxy, H: H[k]!, flow: flows[k]!, width: pw, height: ph)
                // brightness that moved with the camera (vignetting) or changed with the light
                if k != ref && settings.evenBrightness {
                    if let g = GainField.estimate(reference: proxies[ref]!, warped: warped) {
                        localGains[k] = g
                        let r = g.range
                        reports[k].brightnessMin = Double(r.min); reports[k].brightnessMax = Double(r.max)
                        Diagnostics.event("brightness", ["frame": .string(inputs[k].info.fileName),
                                                         "min": .double(Double(r.min)), "max": .double(Double(r.max))])
                    }
                }
                motionSamples[k] = MotionAnalysis.sample(warped, localGain: localGains[k])
                // sharpness per tile, measured in the reference's geometry
                // Detail per region, measured on the frame's own pixels (warping would blur it and
                // bias every frame against the reference), then looked up where each reference tile lands.
                tileEnergy[k] = Self.tileEnergyInReference(proxy, H: k == ref ? .identity : H[k]!, tile: sharpTile, tilesX: stw, tilesY: sth)
                if settings.removeMovingObjects {
                    if k == ref {
                        warpedLuma[k] = proxy.data.map { Float16($0) }
                    } else {
                        var wl = LocalAlign.warpWithFlow(proxy, H: H[k]!, flow: flows[k]!, width: pw, height: ph)
                        if let g = localGains[k] {
                            for y in 0..<ph { for x in 0..<pw { wl[x, y] *= g.value(Double(x) + 0.5, Double(y) + 0.5).squareRoot() } }
                        }
                        warpedLuma[k] = wl.data.map { Float16($0) }
                    }
                }
                report(.flow, 0.32 + 0.22 * Double(n + 1) / Double(active.count), inputs[k].info.fileName)
            }
        }

        // what noise alone gives the tile sharpness measure (gradients of the σ=1 blur: 0.2 σ²)
        let proxyNoise = proxies[ref]!.noiseSigma()
        let tileNoiseEnergy = 0.2 * proxyNoise * proxyNoise

        // ---------------------------------------------------------------- what moves by itself
        let motion = stage("motion") { () -> MotionMap in
            MotionAnalysis.map(motionSamples, reference: ref, width: pw / MotionAnalysis.cell, height: ph / MotionAnalysis.cell,
                               noiseSigma: noiseSigma)
        }
        motionSamples.removeAll()
        let moving = motion.coverage
        Diagnostics.event("motion", ["coverage": .double(moving), "smooth": .bool(settings.smoothMotion)])

        // the motion map on the proxy grid, where trust and the flow live
        var motionProxy: [Float]? = nil
        if !motion.isEmpty {
            var mp = [Float](repeating: 0, count: pw * ph)
            mp.withUnsafeMutableBufferPointer { mb in
                let m = mb.baseAddress!
                Parallel.bands(ph) { rows in
                    for y in rows { for x in 0..<pw { m[y * pw + x] = motion.value(Double(x) + 0.5, Double(y) + 0.5) } }
                }
            }
            motionProxy = mp
        }
        // Long exposure: what moves by itself is merged as it was, frame after frame. The flow there
        // only chases ripples (and would line them up into a frozen copy of the reference's).
        if settings.smoothMotion && motionProxy != nil {
            for k in active where k != ref {
                guard var f = flows[k] else { continue }
                for cy in 0..<f.gridHeight {
                    for cx in 0..<f.gridWidth {
                        let m = motion.value((Double(cx) + 0.5) * Double(f.tileSize), (Double(cy) + 0.5) * Double(f.tileSize))
                        let i = cy * f.gridWidth + cx
                        f.dx[i] *= 1 - m; f.dy[i] *= 1 - m
                    }
                }
                flows[k] = f
            }
        }

        // ---------------------------------------------------------------- robustness (per-pixel trust)
        var trust = [Int: [UInt8]]()
        try stage("trust") {
            let refGuide = Guide(mosaic: inputs[ref].mosaic)
            var consensus: [Float]? = nil
            if settings.removeMovingObjects {
                consensus = Self.median(warpedLuma, count: pw * ph)
            }
            for (n, k) in active.enumerated() {
                try check()
                var map: [UInt8]
                if let cons = consensus {
                    map = Self.consensusTrust(luma: warpedLuma[k]!, consensus: cons, noiseSigma: noiseSigma, width: pw, height: ph)
                } else if k == ref {
                    map = [UInt8](repeating: 255, count: pw * ph)
                } else {
                    map = Robustness.map(reference: refGuide, frame: inputs[k].mosaic, H: H[k]!, flow: flows[k]!, gain: gains[k]!,
                                         localGain: localGains[k],
                                         noiseSigma: noiseSigma)
                }
                Diagnostics.dump("robust-\(k)", width: pw, height: ph, map.map { Float($0) / 255 })
                if let f = flows[k] {
                    Diagnostics.dump("flowdx-\(k)", width: f.gridWidth, height: f.gridHeight, f.dx)
                    Diagnostics.dump("flowdy-\(k)", width: f.gridWidth, height: f.gridHeight, f.dy)
                }
                // fold in local sharpness: each region favours the frames that were sharp there
                let weights = Self.sharpnessWeights(frame: k, active: active, energies: tileEnergy, tilesX: stw, tilesY: sth,
                                                    noiseEnergy: tileNoiseEnergy)
                if weights.contains(where: { $0 < 0.999 }) {
                    Self.applyTileWeights(&map, weights: weights, tile: sharpTile, tilesX: stw, tilesY: sth, width: pw, height: ph,
                                          motion: motionProxy)
                }
                // how much of the still scene this frame could give (what moves by itself is decided below)
                var sum = 0.0, wsum = 0.0
                for i in stride(from: 0, to: map.count, by: 3) {
                    let w = 1 - Double(motionProxy?[i] ?? 0)
                    sum += w * Double(map[i]); wsum += w
                }
                reports[k].trust = wsum > 0 ? sum / wsum / 255 : 1
                // what moves by itself: frozen as the reference saw it, or blended like a long exposure
                if let mp = motionProxy {
                    map.withUnsafeMutableBufferPointer { mb in
                        let m = mb.baseAddress!
                        let smooth = settings.smoothMotion, isRef = k == ref
                        Parallel.bands(ph) { rows in
                            for y in rows {
                                for x in 0..<pw {
                                    let i = y * pw + x
                                    let v = mp[i]
                                    if v <= 0.002 { continue }
                                    let r = Float(m[i])
                                    if smooth { m[i] = UInt8(min(255, (r + (255 - r) * v).rounded())) }
                                    else if !isRef { m[i] = UInt8(max(0, (r * (1 - v)).rounded())) }
                                }
                            }
                        }
                    }
                }
                trust[k] = map
                Diagnostics.dump("trust-\(k)", width: pw, height: ph, map.map { Float($0) / 255 })
                report(.trust, 0.54 + 0.10 * Double(n + 1) / Double(active.count), inputs[k].info.fileName)
            }
        }
        warpedLuma.removeAll()
        // A frame that barely agrees with the reference anywhere is a different moment or a wrong
        // alignment; merging it would only add noise.
        do {
            let weak = active.filter { $0 != ref && reports[$0].trust < 0.35 }
            if !weak.isEmpty && active.count - weak.count >= 3 {
                for k in weak {
                    reports[k].kept = false
                    reports[k].reason = String(format: "Barely matches the reference (%.0f%% of pixels usable)", reports[k].trust * 100)
                    trust[k] = nil
                    flows[k] = nil
                }
                active.removeAll { weak.contains($0) }
            }
        }

        // ---------------------------------------------------------------- scale and crop
        report(.planning, 0.65, "")
        let info = inputs[ref].info
        let pitch = ScaleAdvisor.pixelPitch(model: info.model, rawWidth: mw)
        let advice = ScaleAdvisor.advise(H: active.map { H[$0]! }, proxyWidth: pw, proxyHeight: ph, fNumber: info.fNumber, pixelPitch: pitch)
        let scale = settings.scale ?? advice.recommended
        let alignments = active.map { k in (H: H[k]!, flow: Optional(flows[k]!), frameProxyWidth: pw, frameProxyHeight: ph) }
        let coverage = AutoCrop.coverage(alignments: alignments, proxyWidth: pw, proxyHeight: ph, step: 8)
        var cropProxy = PixelRect(x: 0, y: 0, width: pw, height: ph)
        if settings.crop {
            cropProxy = AutoCrop.rectangle(coverage, minimumFrames: minFrames, aspect: settings.aspectLock)
        }
        // proxy -> raw -> output pixels
        let outRect = PixelRect(x: Int((Double(cropProxy.x * 2) * scale).rounded()), y: Int((Double(cropProxy.y * 2) * scale).rounded()),
                                width: Int((Double(cropProxy.width * 2) * scale).rounded()) / 2 * 2,
                                height: Int((Double(cropProxy.height * 2) * scale).rounded()) / 2 * 2)
        Diagnostics.event("plan", ["scale": .double(scale), "advised": .double(advice.recommended), "coverage2x": .double(advice.coverage2x),
                                   "crop": .string(outRect.description), "minFrames": .int(minFrames)])

        // ---------------------------------------------------------------- merge
        let snr = Self.snr(proxies[ref]!, noiseSigma: noiseSigma)
        let kparams = settings.kernel ?? KernelParameters.forSNR(snr)
        Diagnostics.event("kernel", ["snr": .double(Double(snr)), "sigmaDetail": .double(Double(kparams.sigmaDetail)),
                                     "kDenoise": .double(Double(kparams.kDenoise)), "dTh": .double(Double(kparams.dTh)), "dTr": .double(Double(kparams.dTr))])
        let precision = stage("precision") { PrecisionMap(reference: inputs[ref].mosaic, parameters: kparams, noiseSigma: noiseSigma) }
        let defects = stage("defects") { DefectMap.detect(active.map { inputs[$0].mosaic }) }
        if defects.count > 0 { Diagnostics.event("defects", ["count": .int(defects.count)]) }
        proxies.removeAll()
        var mergeFrames = active.map { k -> MergeFrame in
            var f = MergeFrame(mosaic: inputs[k].mosaic, H: H[k]!, flow: flows[k]!, gain: gains[k]!, robustness: trust[k]!, isReference: k == ref)
            f.localGain = localGains[k]
            return f
        }
        var ms = MergeSettings()
        ms.scale = scale
        // Erasing mode: the reference only fills real holes, or it would bring its passer-by back
        if settings.removeMovingObjects { ms.frameThreshold = 1 }
        var notes = [String]()
        if moving >= 0.01 {
            let share = max(1, Int((moving * 100).rounded()))
            notes.append(settings.smoothMotion
                ? "Blended water and other continuous motion like a long exposure (\(share)% of the frame)."
                : "Water or other motion that never stops (\(share)% of the frame) is kept as the reference frame saw it; Smooth moving water blends it like a long exposure instead.")
        }
        if settings.correctChromaticAberration {
            let measured = settings.chromaticAberration ?? stage("chromatic") { LateralCA.estimate(inputs[ref].mosaic) }
            if let ca = measured {
                ms.chromaticAberration = ca
                let worst = ca.maxShift
                Diagnostics.event("chromatic", ["red": .double(worst.red), "blue": .double(worst.blue),
                                                "redScale": .double(ca.red.a), "blueScale": .double(ca.blue.a)])
                if max(worst.red, worst.blue) >= 0.3 {
                    notes.append(String(format: "Corrected the lens's colour fringing (lateral chromatic aberration): red up to %.1f px, blue up to %.1f px towards the corners.",
                                        worst.red, worst.blue))
                }
            }
        }
        report(.merging, 0.66, engine.name)
        var image = try stage("merge") { () -> RGBImage in
            try engine.render(frames: mergeFrames, precision: precision, settings: ms, rect: outRect, defects: defects,
                              progress: { p in report(.merging, 0.66 + 0.24 * p, "") },
                              cancelled: { cancel.isCancelled })
        }
        try check()

        // ---------------------------------------------------------------- verify and repair
        if settings.verify && active.count >= 3 {
            report(.verifying, 0.91, "")
            let repaired = try stage("verify") { () -> [PixelRect] in
                try verifyAndRepair(&image, frames: &mergeFrames, active: active, inputs: inputs, reports: &reports, outRect: outRect,
                                    scale: scale, wb: wb, noiseSigma: noiseSigma, precision: precision, settings: ms, defects: defects,
                                    motion: motionProxy, cancel: cancel)
            }
            if !repaired.isEmpty {
                Diagnostics.event("verify.repaired", ["tiles": .int(repaired.count)])
            }
        }

        if settings.smoothMotion && !motion.isEmpty {
            report(.verifying, 0.96, "")
            stage("longexposure") {
                LongExposure.smooth(&image, motion: motion, scale: scale, outRect: outRect, sigma: LongExposure.sigma(scale: scale),
                                    cancelled: { cancel.isCancelled })
            }
            try check()
        }
        if settings.suppressFalseColor {
            report(.verifying, 0.97, "")
            stage("falsecolor") { FalseColor.suppress(&image, scale: scale, wb: wb) }
        }
        var sharpening: CaptureSharpen.Parameters? = nil
        if settings.sharpen > 0 {
            let p = CaptureSharpen.Parameters.forMerge(scale: scale, strength: settings.sharpen)
            report(.verifying, 0.98, "")
            var support = Self.support(mergeFrames, proxyWidth: pw, proxyHeight: ph, scale: scale, outRect: outRect)
            // what was blended like a long exposure stays smooth
            if settings.smoothMotion && !motion.isEmpty { support.smoothed = motion }
            stage("sharpen") { CaptureSharpen.apply(&image, parameters: p, wb: wb, support: support, cancelled: { cancel.isCancelled }) }
            try check()
            sharpening = p
            Diagnostics.event("sharpen", ["sigma": .double(Double(p.sigma)), "amount": .double(Double(p.amount))])
        }

        // ---------------------------------------------------------------- report
        var trustMap = Plane(width: max(1, pw / 8), height: max(1, ph / 8))
        for y in 0..<trustMap.height {
            for x in 0..<trustMap.width {
                var s = 0.0
                for f in mergeFrames { s += Double(f.robustness[min(ph - 1, y * 8 + 4) * pw + min(pw - 1, x * 8 + 4)]) / 255 }
                trustMap[x, y] = Float(s)
            }
        }
        let quality = Self.quality(reports: reports, active: active, advice: advice, scale: scale, rmse: solved.rmse,
                                   notes: notes, warnings: warnings)
        report(.done, 1, "")
        Diagnostics.event("stack.done", ["score": .int(quality.score), "frames": .int(active.count), "output": .string("\(image.width)x\(image.height)")])
        return StackResult(image: image, scale: scale, outputRect: outRect, referenceIndex: ref, frames: reports, advice: advice,
                           color: info.color, coverage: coverage, minimumFrames: minFrames, trustMap: trustMap,
                           alignmentRMSE: solved.rmse * 2, timings: timings, warnings: warnings, quality: quality,
                           engine: engine.name, referenceInfo: info, mergedFrameCount: active.count,
                           transforms: H, flows: flows, sharpening: sharpening, motionCoverage: moving)
    }

    // MARK: verify and repair

    /// Projects the merged result back into every frame. Tiles where a frame disagrees far more than
    /// the others do (a misalignment the earlier stages missed) lose that frame and are merged again.
    func verifyAndRepair(_ image: inout RGBImage, frames: inout [MergeFrame], active: [Int], inputs: [StackInput],
                         reports: inout [FrameReport], outRect: PixelRect, scale: Double, wb: [Float], noiseSigma: Float,
                         precision: PrecisionMap, settings: MergeSettings, defects: DefectMap, motion: [Float]? = nil,
                         cancel: CancelToken) throws -> [PixelRect] {
        let pw = frames[0].mosaic.proxyWidth, ph = frames[0].mosaic.proxyHeight
        let f = 2 * scale
        let tile = 32
        // merged luma on the proxy grid (sqrt domain), only inside the crop
        let x0 = Int(ceil(Double(outRect.x) / f)), y0 = Int(ceil(Double(outRect.y) / f))
        let x1 = Int(floor(Double(outRect.maxX) / f)), y1 = Int(floor(Double(outRect.maxY) / f))
        guard x1 - x0 > tile, y1 - y0 > tile else { return [] }
        let norm = 1 / (wb[0] + 2 + wb[2])
        /// The merge averaged over one proxy pixel's footprint (what a quad of the sensor sees).
        func mergedLuma(_ px: Int, _ py: Int) -> Float {
            let ox0 = Int((Double(px) * f).rounded()) - outRect.x, oy0 = Int((Double(py) * f).rounded()) - outRect.y
            let ox1 = Int((Double(px + 1) * f).rounded()) - outRect.x, oy1 = Int((Double(py + 1) * f).rounded()) - outRect.y
            guard ox0 >= 0, oy0 >= 0, ox1 <= image.width, oy1 <= image.height, ox1 > ox0, oy1 > oy0 else { return .nan }
            var acc: Float = 0
            for oy in oy0..<oy1 {
                for ox in ox0..<ox1 {
                    let (r, g, b) = image.pixel(ox, oy)
                    acc += (r * wb[0] + 2 * g + b * wb[2]) * norm
                }
            }
            let v = acc / Float((ox1 - ox0) * (oy1 - oy0))
            return v > 0 ? v.squareRoot() : 0
        }
        let tw = (x1 - x0) / tile, th = (y1 - y0) / tile
        var errors = [[Float]](repeating: [Float](repeating: 0, count: tw * th), count: frames.count)
        for (fi, fr) in frames.enumerated() {
            try check(cancel)
            let m = fr.mosaic
            var errs = [Float](repeating: 0, count: tw * th)
            errs.withUnsafeMutableBufferPointer { eb in
                let e = eb.baseAddress!
                Parallel.bands(th) { rows in
                    for ty in rows {
                        for tx in 0..<tw {
                            var s: Float = 0, n: Float = 0
                            var y = y0 + ty * tile + 1
                            while y < y0 + (ty + 1) * tile {
                                var x = x0 + tx * tile + 1
                                while x < x0 + (tx + 1) * tile {
                                    let i = y * pw + x
                                    // (what moves by itself differs from frame to frame by nature)
                                    if fr.robustness[i] > 128 && (motion?[i] ?? 0) < 0.3 {
                                        let lm = mergedLuma(x, y)
                                        let d = fr.flow.displacement(Double(x) + 0.5, Double(y) + 0.5)
                                        let q = fr.H.apply(Vec2(Double(x) + 0.5 + d.x, Double(y) + 0.5 + d.y))
                                        // bilinear between the four nearest quads, so a frame's sub-pixel phase
                                        // doesn't show up as error
                                        let fx = q.x - 0.5, fy = q.y - 0.5
                                        let qx = Int(floor(fx)), qy = Int(floor(fy))
                                        if !lm.isNaN && qx >= 0 && qy >= 0 && qx + 1 < pw && qy + 1 < ph {
                                            let ax = Float(fx - Double(qx)), ay = Float(fy - Double(qy))
                                            let w2 = (wb[0], wb[2])
                                            let a = m.quadLinear(qx, qy, wb: w2), b = m.quadLinear(qx + 1, qy, wb: w2)
                                            let c = m.quadLinear(qx, qy + 1, wb: w2), dd = m.quadLinear(qx + 1, qy + 1, wb: w2)
                                            let lin = (a * (1 - ax) + b * ax) * (1 - ay) + (c * (1 - ax) + dd * ax) * ay
                                            let v = lin * 4 * norm * fr.gain * (fr.localGain?.value(Double(x) + 0.5, Double(y) + 0.5) ?? 1)
                                            let lf = v > 0 ? v.squareRoot() : 0
                                            let diff = lm - lf
                                            s += diff * diff; n += 1
                                        }
                                    }
                                    x += 3
                                }
                                y += 3
                            }
                            e[ty * tw + tx] = n > 10 ? s / n : 0
                        }
                    }
                }
            }
            errors[fi] = errs
        }
        func check(_ c: CancelToken) throws { if c.isCancelled { throw StackError.cancelled } }
        // a frame fails a tile when its error is far above the tile's typical error and the noise
        var bad = [(Int, Int)]()       // (frame, tile)
        let floor2 = 9 * noiseSigma * noiseSigma
        for t in 0..<(tw * th) {
            let col = (0..<frames.count).map { errors[$0][t] }.filter { $0 > 0 }
            guard col.count >= 3 else { continue }
            let med = LinAlg.median(col)
            for fi in 0..<frames.count where !frames[fi].isReference {
                let e = errors[fi][t]
                if e > max(floor2, 6 * med) && e > 0 { bad.append((fi, t)) }
            }
        }
        guard !bad.isEmpty else { return [] }
        var tilesToRedo = Set<Int>()
        // The frame leaves the tile, fading back in over `feather` proxy pixels around it: cut out
        // square, the repair would show as a square wherever the frames differ a little in level.
        let feather = 8
        for (fi, t) in bad {
            let tx = t % tw, ty = t / tw
            let ax = x0 + tx * tile, ay = y0 + ty * tile, bx = ax + tile, by = ay + tile
            for y in max(0, ay - feather)..<min(ph, by + feather) {
                for x in max(0, ax - feather)..<min(pw, bx + feather) {
                    let d = max(max(ax - x, x - (bx - 1)), max(ay - y, y - (by - 1)), 0)
                    var keep = min(1, Float(d) / Float(feather))
                    keep = keep * keep * (3 - 2 * keep)
                    let i = y * pw + x
                    frames[fi].robustness[i] = UInt8((Float(frames[fi].robustness[i]) * keep).rounded())
                }
            }
            tilesToRedo.insert(t)
            if let idx = active.indices.first(where: { $0 == fi }) { reports[active[idx]].repairedTiles += 1 }
        }
        var rects = [PixelRect]()
        for t in tilesToRedo.sorted() {
            let tx = t % tw, ty = t / tw
            // the tile and its fade in output pixels, grown by a margin so the kernel's reach is covered
            let m = feather + 2
            let rx0 = max(outRect.x, Int(Double(x0 + tx * tile - m) * f)), ry0 = max(outRect.y, Int(Double(y0 + ty * tile - m) * f))
            let rx1 = min(outRect.maxX, Int(Double(x0 + (tx + 1) * tile + m) * f)), ry1 = min(outRect.maxY, Int(Double(y0 + (ty + 1) * tile + m) * f))
            guard rx1 > rx0, ry1 > ry0 else { continue }
            rects.append(PixelRect(x: rx0, y: ry0, width: rx1 - rx0, height: ry1 - ry0))
        }
        try check(cancel)
        let patches = try engine.renderPatches(frames: frames, precision: precision, settings: settings, rects: rects,
                                               defects: defects, progress: { _ in }, cancelled: { cancel.isCancelled })
        for (r, patch) in zip(rects, patches) {
            for y in 0..<r.height {
                let dst = ((r.y - outRect.y + y) * image.width + (r.x - outRect.x)) * 3
                let src = y * r.width * 3
                image.data.replaceSubrange(dst..<(dst + r.width * 3), with: patch.data[src..<(src + r.width * 3)])
            }
        }
        return rects
    }

    // MARK: helpers

    /// True when `g` (frame <-> reference, proxy pixels) looks like hand shake rather than a different
    /// framing: under a third of the frame of shift, under 12° of rotation, under 20% of zoom.
    static func isHandheldMotion(_ g: Mat3, width: Double, height: Double) -> Bool {
        let c = Vec2(width / 2, height / 2)
        let shift = (g.apply(c) - c).length
        let (angle, scale) = g.rotationAndScale(at: c)
        return shift < 0.33 * max(width, height) && abs(angle) < 12 * .pi / 180 && scale > 0.83 && scale < 1.2
    }

    /// How much each tile of the reference should favour this frame for its sharpness there: full
    /// weight from 80% of the burst's typical (median) detail, fading to 0.15 at 45%. Compared with
    /// the typical rather than the best, so a passer-by adding edges to some frames cannot make the
    /// others look soft; measured on detail above the noise floor, and only where there is real
    /// detail (in flat sky or calm water the measure is noise and the weighting would only mix
    /// frames patch by patch).
    static func sharpnessWeights(frame k: Int, active: [Int], energies: [Int: [Float]], tilesX: Int, tilesY: Int,
                                 noiseEnergy: Float) -> [Float] {
        var w = [Float](repeating: 1, count: tilesX * tilesY)
        guard let mine = energies[k] else { return w }
        let floor = max(noiseEnergy, 1e-12)
        var col = [Float]()
        for ti in 0..<(tilesX * tilesY) {
            if mine[ti] < 0 { continue }                // the frame doesn't cover this tile
            col.removeAll(keepingCapacity: true)
            for j in active { if let e = energies[j]?[ti], e >= 0 { col.append(e) } }
            guard col.count >= 3 else { continue }
            let typical = LinAlg.median(col) - floor
            var detail = min(1, max(0, (typical / floor - 1) / 3))
            detail = detail * detail * (3 - 2 * detail)
            if detail <= 0 { continue }
            let ratio = max(0, mine[ti] - floor) / max(typical, 1e-12)
            let raw = max(0.15, min(1, (ratio - 0.45) / 0.35))
            w[ti] = 1 - detail * (1 - raw)
        }
        return w
    }

    /// Multiplies `map` by the tile weights, interpolated between tile centres (stepped per tile they
    /// leave a grid of squares in smooth areas), and not where the scene moves by itself.
    static func applyTileWeights(_ map: inout [UInt8], weights: [Float], tile: Int, tilesX: Int, tilesY: Int,
                                 width pw: Int, height ph: Int, motion: [Float]?) {
        map.withUnsafeMutableBufferPointer { mb in
            let m = mb.baseAddress!
            Parallel.bands(ph) { rows in
                for y in rows {
                    let gy = min(max((Float(y) + 0.5) / Float(tile) - 0.5, 0), Float(tilesY - 1))
                    let y0 = Int(gy), y1 = min(y0 + 1, tilesY - 1)
                    let ay = gy - Float(y0)
                    for x in 0..<pw {
                        let gx = min(max((Float(x) + 0.5) / Float(tile) - 0.5, 0), Float(tilesX - 1))
                        let x0 = Int(gx), x1 = min(x0 + 1, tilesX - 1)
                        let ax = gx - Float(x0)
                        let a = weights[y0 * tilesX + x0], b = weights[y0 * tilesX + x1]
                        let c = weights[y1 * tilesX + x0], d = weights[y1 * tilesX + x1]
                        var w = (a + (b - a) * ax) * (1 - ay) + (c + (d - c) * ax) * ay
                        if w >= 0.999 { continue }
                        let i = y * pw + x
                        if let mo = motion { w += (1 - w) * mo[i] }
                        m[i] = UInt8(max(0, min(255, (Float(m[i]) * w).rounded())))
                    }
                }
            }
        }
    }

    /// Detail energy of `frame` (proxy) over the footprint of every reference tile: each tile's
    /// corners go through `H`, and the energy is summed over that box from an integral image of the
    /// frame's own (unwarped) mid-frequency gradients. -1 where the frame does not cover the tile.
    static func tileEnergyInReference(_ frame: Plane, H: Mat3, tile: Int, tilesX: Int, tilesY: Int) -> [Float] {
        // mid frequencies only: motion blur shows there, while near-Nyquist detail (whose energy
        // swings with each frame's sub-pixel phase) is smoothed away
        let b = frame.blurred(sigma: 1.0)
        let w = b.width, h = b.height
        var sat = [Double](repeating: 0, count: (w + 1) * (h + 1))
        for y in 0..<h {
            var row = 0.0
            for x in 0..<w {
                var e: Float = 0
                if x > 0 && y > 0 && x < w - 1 && y < h - 1 {
                    let gx = b[x + 1, y] - b[x - 1, y], gy = b[x, y + 1] - b[x, y - 1]
                    e = gx * gx + gy * gy
                    if e.isNaN { e = 0 }
                }
                row += Double(e)
                sat[(y + 1) * (w + 1) + x + 1] = sat[y * (w + 1) + x + 1] + row
            }
        }
        func boxSum(_ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int) -> Double {
            sat[y1 * (w + 1) + x1] - sat[y0 * (w + 1) + x1] - sat[y1 * (w + 1) + x0] + sat[y0 * (w + 1) + x0]
        }
        var out = [Float](repeating: -1, count: tilesX * tilesY)
        for ty in 0..<tilesY {
            for tx in 0..<tilesX {
                let rx0 = Double(tx * tile), ry0 = Double(ty * tile)
                let rx1 = Double(min(w, (tx + 1) * tile)), ry1 = Double(min(h, (ty + 1) * tile))
                let corners = [Vec2(rx0, ry0), Vec2(rx1, ry0), Vec2(rx0, ry1), Vec2(rx1, ry1)].map { H.apply($0) }
                let fx0 = corners.map(\.x).min()!, fx1 = corners.map(\.x).max()!
                let fy0 = corners.map(\.y).min()!, fy1 = corners.map(\.y).max()!
                let cx0 = max(1, Int(fx0.rounded())), cy0 = max(1, Int(fy0.rounded()))
                let cx1 = min(w - 1, Int(fx1.rounded())), cy1 = min(h - 1, Int(fy1.rounded()))
                let full = max(1.0, (fx1 - fx0) * (fy1 - fy0))
                let area = Double(max(0, cx1 - cx0) * max(0, cy1 - cy0))
                if area < 0.6 * full || area < 16 { continue }
                out[ty * tilesX + tx] = Float(boxSum(cx0, cy0, cx1, cy1) / area)
            }
        }
        return out
    }

    /// Detail energy: mean squared gradient over the most detailed half of the image.
    static func sharpness(_ p: Plane) -> Double {
        let small = (p.width > 1400 ? p.downsampled(by: 2) : p).blurred(sigma: 1.0)
        let tiles = tileSharpness(small, tile: 48)
        let s = tiles.sorted(by: >)
        let top = s.prefix(max(1, s.count / 2))
        return Double(top.reduce(0, +)) / Double(top.count)
    }

    static func tileSharpness(_ p: Plane, tile: Int) -> [Float] {
        let tw = max(1, (p.width + tile - 1) / tile), th = max(1, (p.height + tile - 1) / tile)
        var out = [Float](repeating: 0, count: tw * th)
        out.withUnsafeMutableBufferPointer { ob in
            let o = ob.baseAddress!
            Parallel.bands(th) { rows in
                for ty in rows {
                    for tx in 0..<tw {
                        var s: Float = 0, n: Float = 0
                        for y in max(1, ty * tile)..<min(p.height - 1, (ty + 1) * tile) {
                            for x in max(1, tx * tile)..<min(p.width - 1, (tx + 1) * tile) {
                                let c = p[x, y]
                                let gx = p[x + 1, y] - p[x - 1, y], gy = p[x, y + 1] - p[x, y - 1]
                                if c.isNaN || gx.isNaN || gy.isNaN { continue }
                                s += gx * gx + gy * gy; n += 1
                            }
                        }
                        o[ty * tw + tx] = n > 0 ? s / n : 0
                    }
                }
            }
        }
        return out
    }

    static func snr(_ p: Plane, noiseSigma: Float) -> Float {
        let med = p.quantile(0.5)
        return max(1, med / (2 * noiseSigma))
    }

    static func median(_ planes: [Int: [Float16]], count: Int) -> [Float] {
        let arrays = Array(planes.values)
        var out = [Float](repeating: 0, count: count)
        out.withUnsafeMutableBufferPointer { ob in
            let o = ob.baseAddress!
            Parallel.bands(count, minBand: 4096) { range in
                var v = [Float](repeating: 0, count: arrays.count)
                for i in range {
                    var n = 0
                    for a in arrays { let x = Float(a[i]); if !x.isNaN { v[n] = x; n += 1 } }
                    if n == 0 { o[i] = .nan; continue }
                    let s = v[0..<n].sorted()
                    o[i] = s[n / 2]
                }
            }
        }
        return out
    }

    /// Trust against the burst's consensus (median) instead of the reference: whatever only some
    /// frames show (a passer-by) is rejected wherever it appears, the reference included. Texture
    /// and aliasing are tolerated through the consensus's own local variation.
    static func consensusTrust(luma: [Float16], consensus: [Float], noiseSigma: Float, width: Int, height: Int) -> [UInt8] {
        // local standard deviation of the consensus (3×3)
        var localSD = [Float](repeating: 0, count: width * height)
        localSD.withUnsafeMutableBufferPointer { lb in
            let l = lb.baseAddress!
            Parallel.bands(height) { rows in
                for y in rows {
                    for x in 0..<width {
                        var s: Float = 0, s2: Float = 0, n: Float = 0
                        for yy in max(0, y - 1)...min(height - 1, y + 1) {
                            for xx in max(0, x - 1)...min(width - 1, x + 1) {
                                let v = consensus[yy * width + xx]
                                if v.isNaN { continue }
                                s += v; s2 += v * v; n += 1
                            }
                        }
                        l[y * width + x] = n > 1 ? max(0, s2 / n - (s / n) * (s / n)).squareRoot() : 0
                    }
                }
            }
        }
        var raw = [Float](repeating: 0, count: width * height)
        raw.withUnsafeMutableBufferPointer { rb in
            let r = rb.baseAddress!
            Parallel.bands(height) { rows in
                for y in rows {
                    for x in 0..<width {
                        let i = y * width + x
                        let a = Float(luma[i]), b = consensus[i]
                        if a.isNaN || b.isNaN { r[i] = 0; continue }
                        let tolerance = 3 * noiseSigma + 0.02 * b + 1.2 * localSD[i]
                        let d = (a - b) / tolerance
                        r[i] = max(0, min(1, 4 * exp(-d * d) - 0.12))
                    }
                }
            }
        }
        // 5×5 min filter whose outer ring fades instead of ending square
        return Robustness.quantize(Robustness.spread(raw, width: width, height: height, minRadius: 1, feather: 1))
    }

    /// How much of the burst reached each part of the output: the accumulated trust of all frames
    /// (in frames), on a grid of 2×2 reference-proxy cells.
    static func support(_ frames: [MergeFrame], proxyWidth pw: Int, proxyHeight ph: Int, scale: Double, outRect: PixelRect) -> CaptureSharpen.Support {
        let step = 2
        let sw = max(1, (pw + step - 1) / step), sh = max(1, (ph + step - 1) / step)
        var t = Plane(width: sw, height: sh)
        t.data.withUnsafeMutableBufferPointer { tb in
            let d = tb.baseAddress!
            Parallel.bands(sh) { rows in
                for y in rows {
                    for x in 0..<sw {
                        var s: Float = 0, n: Float = 0
                        for yy in (y * step)..<min(ph, y * step + step) {
                            for xx in (x * step)..<min(pw, x * step + step) {
                                let i = yy * pw + xx
                                for f in frames { s += Float(f.robustness[i]) }
                                n += 1
                            }
                        }
                        d[y * sw + x] = n > 0 ? s / (255 * n) : 0
                    }
                }
            }
        }
        return CaptureSharpen.Support(trust: t, outputPerCell: 2 * scale * Double(step),
                                      originX: Double(outRect.x), originY: Double(outRect.y), outputPerProxy: 2 * scale)
    }

    static func quality(reports: [FrameReport], active: [Int], advice: ScaleAdvice, scale: Double, rmse: Double,
                        notes: [String] = [], warnings: [String]) -> QualityReport {
        var score = 100.0
        var details = [String]()
        let dropped = reports.filter { !$0.kept }
        if !dropped.isEmpty {
            details.append("\(dropped.count) frame\(dropped.count == 1 ? "" : "s") left out: " + dropped.prefix(3).map { "\($0.name) (\($0.reason ?? "dropped"))" }.joined(separator: "; ") + (dropped.count > 3 ? "…" : ""))
        }
        if active.count < 8 { score -= Double(8 - active.count) * 4; details.append("Only \(active.count) frames merged; 8 or more give cleaner detail.") }
        let errPx = rmse * 2
        if errPx > 2 { score -= min(20, (errPx - 2) * 5); details.append(String(format: "Alignment error %.1f px between frames (local alignment fixed the rest).", errPx)) }
        let meanTrust = active.map { i in reports[i].trust }.reduce(0, +) / Double(max(1, active.count))
        if meanTrust < 0.85 { score -= (0.85 - meanTrust) * 60; details.append(String(format: "%.0f%% of pixels needed some rejection (motion or parallax).", (1 - meanTrust) * 100)) }
        if scale > advice.recommended + 0.01 { score -= 10; details.append(String(format: "%.1fx is beyond what this burst supports (advisor suggests %.1fx).", scale, advice.recommended)) }
        let repaired = reports.reduce(0) { $0 + $1.repairedTiles }
        if repaired > 0 { details.append("Verify pass repaired \(repaired) tile\(repaired == 1 ? "" : "s").") }
        let evened = active.map { i in max(abs(1 - reports[i].brightnessMin), abs(reports[i].brightnessMax - 1)) }.max() ?? 0
        if evened > 0.03 {
            details.append(String(format: "Evened out brightness that moved with the camera (lens vignetting) by up to %.0f%%.", evened * 100))
        }
        details.append(contentsOf: notes)
        details.append(contentsOf: advice.notes)
        details.append(contentsOf: warnings)
        let s = Int(max(5, min(100, score)).rounded())
        let summary: String
        switch s {
        case 90...: summary = "Excellent merge"
        case 75..<90: summary = "Good merge"
        case 55..<75: summary = "Usable merge with some compromises"
        default: summary = "Weak merge; see the notes"
        }
        return QualityReport(score: s, summary: "\(summary) from \(active.count) frames at \(String(format: "%.1f", scale))x", details: details)
    }
}

extension LocalAlign {
    /// Warp through the homography and the residual flow (reference grid).
    public static func warpWithFlow(_ frame: Plane, H: Mat3, flow: FlowField, width: Int, height: Int) -> Plane {
        var out = Plane(width: width, height: height)
        out.data.withUnsafeMutableBufferPointer { ob in
            let o = ob.baseAddress!
            Parallel.bands(height) { rows in
                for y in rows {
                    for x in 0..<width {
                        let px = Double(x) + 0.5, py = Double(y) + 0.5
                        let d = flow.displacement(px, py)
                        let q = H.apply(Vec2(px + d.x, py + d.y))
                        o[y * width + x] = frame.sample(q.x, q.y) ?? .nan
                    }
                }
            }
        }
        return out
    }
}
