import Foundation

/// A tiny grayscale fingerprint of what a frame shows, used to tell "still the same scene, after a
/// pause" from "a new shot" when grouping files into bursts.
public struct SceneSignature: Sendable, Hashable {
    public static let width = 48
    public static let height = 32
    /// Gamma-encoded luma, 0...1, `width` × `height`.
    public var pixels: [Float]

    public init(pixels: [Float]) {
        precondition(pixels.count == Self.width * Self.height)
        self.pixels = pixels
    }

    /// Box-resamples an 8-bit gray (or the first channel of interleaved) image to the signature grid.
    public init?(gray: UnsafeBufferPointer<UInt8>, width w: Int, height h: Int, bytesPerRow: Int, channels: Int = 1) {
        guard w >= Self.width, h >= Self.height, gray.count >= bytesPerRow * (h - 1) + w * channels else { return nil }
        var out = [Float](repeating: 0, count: Self.width * Self.height)
        for sy in 0..<Self.height {
            let y0 = sy * h / Self.height, y1 = max(y0 + 1, (sy + 1) * h / Self.height)
            for sx in 0..<Self.width {
                let x0 = sx * w / Self.width, x1 = max(x0 + 1, (sx + 1) * w / Self.width)
                var acc = 0, n = 0
                for y in y0..<y1 {
                    let row = y * bytesPerRow
                    for x in x0..<x1 { acc += Int(gray[row + x * channels]); n += 1 }
                }
                out[sy * Self.width + sx] = Float(acc) / Float(max(1, n) * 255)
            }
        }
        pixels = out
    }

    /// Best zero-mean normalised correlation over small shifts (the camera moves between shots):
    /// 1 for the same view, near 0 for unrelated ones.
    public func similarity(_ o: SceneSignature, maxShift: Int = 4) -> Float {
        let W = Self.width, H = Self.height
        var best: Float = -1
        for sy in -maxShift...maxShift {
            for sx in -maxShift...maxShift {
                let xa = max(0, -sx), xb = min(W, W - sx), ya = max(0, -sy), yb = min(H, H - sy)
                let n = Float((xb - xa) * (yb - ya))
                guard n >= Float(W * H) * 0.6 else { continue }
                var ma: Float = 0, mb: Float = 0
                for y in ya..<yb { for x in xa..<xb { ma += pixels[y * W + x]; mb += o.pixels[(y + sy) * W + x + sx] } }
                ma /= n; mb /= n
                var sab: Float = 0, saa: Float = 0, sbb: Float = 0
                for y in ya..<yb {
                    for x in xa..<xb {
                        let a = pixels[y * W + x] - ma, b = o.pixels[(y + sy) * W + x + sx] - mb
                        sab += a * b; saa += a * a; sbb += b * b
                    }
                }
                // a nearly featureless view (fog, a wall, the lens cap) can't vouch for anything
                if saa < n * 1e-5 || sbb < n * 1e-5 { continue }
                best = max(best, sab / (saa * sbb).squareRoot())
            }
        }
        return best
    }
}

/// Splits a pile of RAW files into bursts: same camera, lens and framing, settings that belong to
/// one handheld series, and frames that keep showing the same scene, even across a pause.
public enum Bursts {
    public struct Burst: Identifiable, Sendable {
        public var id: String { frames.first?.id ?? UUID().uuidString }
        public var frames: [FrameInfo]
        public init(frames: [FrameInfo]) { self.frames = frames }
        public var title: String {
            guard let f = frames.first else { return "Empty" }
            let df = DateFormatter()
            df.dateStyle = .medium
            df.timeStyle = .short
            let when = f.captureTime.map { df.string(from: $0) } ?? f.fileName
            return "\(frames.count) frames · \(when)"
        }
        /// Seconds from the first to the last frame.
        public var duration: Double {
            guard let a = frames.first?.captureTime, let b = frames.last?.captureTime else { return 0 }
            return b.timeIntervalSince(a)
        }
    }

    public struct Rules: Sendable {
        /// Frames this close in time stay together unless they show something else.
        public var quickGap: Double = 3
        /// Pauses up to this long are bridged when the frames still show the same scene.
        public var pauseGap: Double = 30
        /// Without a scene fingerprint, pauses up to this long are bridged when every setting matches.
        public var blindGap: Double = 10
        /// Fingerprint similarity that counts as the same scene after a pause.
        public var sameScene: Float = 0.8
        /// Below this, even quick frames are a new shot (the camera swung to something else).
        public var newScene: Float = 0.45
        /// Exposure change (EV) that ends a burst (bracketing, re-metering for a new subject).
        public var maxExposureChange: Double = 1
        public init() {}
    }

    /// Why two neighbouring frames were split (or nil when they belong together).
    public static func split(_ a: FrameInfo, _ b: FrameInfo, signatures: [String: SceneSignature] = [:],
                             rules r: Rules = Rules()) -> String? {
        if a.model != b.model || a.serial != b.serial { return "another camera" }
        if a.width != b.width || a.height != b.height { return "another sensor crop" }
        if a.orientation != b.orientation { return "camera turned" }
        if !a.lens.isEmpty, !b.lens.isEmpty, a.lens != b.lens { return "another lens" }
        if let fa = a.focalLength, let fb = b.focalLength, abs(fa - fb) > max(0.5, 0.01 * max(fa, fb)) { return "zoomed" }
        if let ea = ev(a), let eb = ev(b), abs(ea - eb) > r.maxExposureChange { return "exposure changed" }
        let sim: Float? = {
            guard let sa = signatures[a.id], let sb = signatures[b.id] else { return nil }
            return sa.similarity(sb)
        }()
        if let s = sim, s < r.newScene { return "new scene" }
        guard let ta = a.captureTime, let tb = b.captureTime else {
            // no clock: only the fingerprint can split them
            if let s = sim, s < r.sameScene { return "new scene" }
            return nil
        }
        let gap = abs(tb.timeIntervalSince(ta))
        if gap <= r.quickGap { return nil }
        if gap > r.pauseGap { return "long pause" }
        if let s = sim { return s >= r.sameScene ? nil : "new scene after a pause" }
        // no fingerprint: a short pause with exactly the same (known) settings is the same series
        let same = a.exposureTime != nil && a.fNumber != nil && a.iso != nil
            && a.exposureTime == b.exposureTime && a.fNumber == b.fNumber && a.iso == b.iso
        return same && gap <= r.blindGap ? nil : "pause"
    }

    /// Exposure value (log2 of light gathered relative to ISO 100, f/1, 1 s); nil when unknown.
    static func ev(_ f: FrameInfo) -> Double? {
        guard let t = f.exposureTime, let n = f.fNumber, let iso = f.iso, t > 0, n > 0, iso > 0 else { return nil }
        return log2(t / (n * n) * iso / 100)
    }

    /// Groups frames in capture order; `signatures` (by frame id) lets a pause be bridged when the
    /// scene didn't change and splits frames that show something else.
    public static func group(_ infos: [FrameInfo], signatures: [String: SceneSignature] = [:], rules: Rules = Rules()) -> [Burst] {
        var bursts = [Burst]()
        var current = [FrameInfo]()
        for f in ordered(infos) {
            if let last = current.last, split(last, f, signatures: signatures, rules: rules) != nil {
                bursts.append(Burst(frames: current))
                current = []
            }
            current.append(f)
        }
        if !current.isEmpty { bursts.append(Burst(frames: current)) }
        return bursts
    }

    /// Capture order (file name breaks ties and stands in when there's no clock).
    public static func ordered(_ infos: [FrameInfo]) -> [FrameInfo] {
        infos.sorted {
            switch ($0.captureTime, $1.captureTime) {
            case let (a?, b?): return a == b ? $0.fileName < $1.fileName : a < b
            default: return $0.fileName < $1.fileName
            }
        }
    }

    /// Whether frames from different bursts can be merged into one (same camera and sensor crop);
    /// nil when they can, otherwise the reason.
    public static func mergeProblem(_ frames: [FrameInfo]) -> String? {
        guard let first = frames.first else { return nil }
        for f in frames.dropFirst() {
            if f.model != first.model || f.serial != first.serial { return "They come from different cameras." }
            if f.width != first.width || f.height != first.height { return "They use different sensor crops." }
        }
        return nil
    }

    /// Plain-language verdict for a burst before merging.
    public static func verdict(_ b: Burst) -> (ok: Bool, message: String) {
        let n = b.frames.count
        if n < 3 { return (false, "Needs at least 3 frames (8 or more for real super-resolution).") }
        if b.frames.contains(where: { !$0.isFullRaw }) { return (false, "Contains sRAW/mRAW or non-Bayer files, which carry no sensor-level detail.") }
        if n < 8 { return (true, "\(n) frames: expect a cleaner image and a modest resolution gain; 8–20 frames work best.") }
        if let t = b.frames.first?.exposureTime, t > 1.0 / 15 { return (true, "Long exposures: hand shake inside each frame may soften detail.") }
        return (true, "\(n) frames: a good burst for super-resolution.")
    }
}
