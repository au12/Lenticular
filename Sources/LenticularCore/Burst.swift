import Foundation

/// Splits a pile of RAW files into bursts: same camera, same sensor size and settings, shot in
/// quick succession.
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

    /// `maxGap`: the longest pause between two frames of one burst.
    public static func group(_ infos: [FrameInfo], maxGap: Double = 2.5) -> [Burst] {
        let sorted = infos.sorted {
            switch ($0.captureTime, $1.captureTime) {
            case let (a?, b?): return a == b ? $0.fileName < $1.fileName : a < b
            default: return $0.fileName < $1.fileName
            }
        }
        var bursts = [Burst]()
        var current = [FrameInfo]()
        func compatible(_ a: FrameInfo, _ b: FrameInfo) -> Bool {
            if a.model != b.model || a.serial != b.serial || a.width != b.width || a.height != b.height { return false }
            if let fa = a.focalLength, let fb = b.focalLength, abs(fa - fb) > 0.5 { return false }
            if let ta = a.captureTime, let tb = b.captureTime { return abs(tb.timeIntervalSince(ta)) <= maxGap }
            return true      // no timestamps: keep together
        }
        for f in sorted {
            if let last = current.last, !compatible(last, f) {
                bursts.append(Burst(frames: current))
                current = []
            }
            current.append(f)
        }
        if !current.isEmpty { bursts.append(Burst(frames: current)) }
        return bursts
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
