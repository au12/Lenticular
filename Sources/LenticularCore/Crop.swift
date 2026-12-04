import Foundation

/// Finds the largest rectangle every part of which got enough frames, so no partly covered edge
/// survives. Worked out from the frame footprints before merging, so only the crop is rendered.
public enum AutoCrop {
    public struct Coverage: Sendable {
        public let step: Int           // proxy pixels per cell
        public let width: Int
        public let height: Int
        public var counts: [UInt16]
    }

    /// Counts, per cell of the reference's proxy grid, how many frames see it.
    public static func coverage(alignments: [(H: Mat3, flow: FlowField?, frameProxyWidth: Int, frameProxyHeight: Int)],
                                proxyWidth: Int, proxyHeight: Int, step: Int = 8, margin: Double = 4) -> Coverage {
        let gw = max(1, proxyWidth / step), gh = max(1, proxyHeight / step)
        var counts = [UInt16](repeating: 0, count: gw * gh)
        for a in alignments {
            let h = a.H.m
            for gy in 0..<gh {
                for gx in 0..<gw {
                    let px = (Double(gx) + 0.5) * Double(step), py = (Double(gy) + 0.5) * Double(step)
                    var ax = px, ay = py
                    if let f = a.flow { let d = f.displacement(px, py); ax += d.x; ay += d.y }
                    let w = h[6] * ax + h[7] * ay + h[8]
                    let qx = (h[0] * ax + h[1] * ay + h[2]) / w
                    let qy = (h[3] * ax + h[4] * ay + h[5]) / w
                    if qx >= margin && qy >= margin && qx <= Double(a.frameProxyWidth) - margin && qy <= Double(a.frameProxyHeight) - margin {
                        counts[gy * gw + gx] &+= 1
                    }
                }
            }
        }
        return Coverage(step: step, width: gw, height: gh, counts: counts)
    }

    /// The crop in reference proxy pixels.
    /// - Parameters:
    ///   - minimumFrames: cells seen by fewer frames are cut away.
    ///   - aspect: width/height to lock to, or nil for the largest area.
    public static func rectangle(_ c: Coverage, minimumFrames: Int, aspect: Double?) -> PixelRect {
        let gw = c.width, gh = c.height
        let ok = c.counts.map { Int($0) >= minimumFrames }
        guard ok.contains(true) else { return PixelRect(x: 0, y: 0, width: gw * c.step, height: gh * c.step) }
        let cell: PixelRect
        if let a = aspect, a > 0 {
            cell = largestWithAspect(ok, gw, gh, aspect: a) ?? largestArea(ok, gw, gh)
        } else {
            cell = largestArea(ok, gw, gh)
        }
        return PixelRect(x: cell.x * c.step, y: cell.y * c.step, width: cell.width * c.step, height: cell.height * c.step)
    }

    /// Maximal rectangle of true cells (histogram-stack method).
    static func largestArea(_ ok: [Bool], _ gw: Int, _ gh: Int) -> PixelRect {
        var heights = [Int](repeating: 0, count: gw)
        var best = PixelRect(x: 0, y: 0, width: 0, height: 0)
        var bestScore = -1.0
        let cx = Double(gw) / 2, cy = Double(gh) / 2
        for y in 0..<gh {
            for x in 0..<gw { heights[x] = ok[y * gw + x] ? heights[x] + 1 : 0 }
            var stack = [Int]()
            for x in 0...gw {
                let h = x < gw ? heights[x] : 0
                while let top = stack.last, heights[top] > h {
                    stack.removeLast()
                    let height = heights[top]
                    let left = (stack.last ?? -1) + 1
                    let width = x - left
                    let area = Double(width * height)
                    // prefer centred rectangles when areas tie
                    let rx = Double(left) + Double(width) / 2, ry = Double(y + 1 - height) + Double(height) / 2
                    let score = area - 0.001 * ((rx - cx) * (rx - cx) + (ry - cy) * (ry - cy))
                    if score > bestScore {
                        bestScore = score
                        best = PixelRect(x: left, y: y + 1 - height, width: width, height: height)
                    }
                }
                stack.append(x)
            }
        }
        return best
    }

    /// Largest rectangle with a fixed aspect ratio, as central as possible.
    static func largestWithAspect(_ ok: [Bool], _ gw: Int, _ gh: Int, aspect: Double) -> PixelRect? {
        // summed-area table of bad cells
        var sat = [Int](repeating: 0, count: (gw + 1) * (gh + 1))
        for y in 0..<gh {
            var row = 0
            for x in 0..<gw {
                row += ok[y * gw + x] ? 0 : 1
                sat[(y + 1) * (gw + 1) + x + 1] = sat[y * (gw + 1) + x + 1] + row
            }
        }
        func bad(_ x: Int, _ y: Int, _ w: Int, _ h: Int) -> Int {
            sat[(y + h) * (gw + 1) + x + w] - sat[y * (gw + 1) + x + w] - sat[(y + h) * (gw + 1) + x] + sat[y * (gw + 1) + x]
        }
        func place(_ h: Int) -> PixelRect? {
            let w = Int((Double(h) * aspect).rounded())
            guard w >= 1, w <= gw, h <= gh else { return nil }
            var best: PixelRect?
            var bestD = Double.infinity
            let cx = Double(gw - w) / 2, cy = Double(gh - h) / 2
            for y in 0...(gh - h) {
                for x in 0...(gw - w) where bad(x, y, w, h) == 0 {
                    let d = (Double(x) - cx) * (Double(x) - cx) + (Double(y) - cy) * (Double(y) - cy)
                    if d < bestD { bestD = d; best = PixelRect(x: x, y: y, width: w, height: h) }
                }
            }
            return best
        }
        var lo = 1, hi = gh
        var found: PixelRect?
        while lo <= hi {
            let mid = (lo + hi) / 2
            if let r = place(mid) { found = r; lo = mid + 1 } else { hi = mid - 1 }
        }
        return found
    }

    /// Default minimum frames: enough for super-resolution, never more than most of the burst.
    public static func defaultMinimumFrames(frameCount n: Int) -> Int {
        max(1, min(8, Int(ceil(Double(n) * 0.6))))
    }
}
