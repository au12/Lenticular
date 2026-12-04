import Foundation

public struct ScaleAdvice: Codable, Sendable {
    public var recommended: Double
    /// Share of the 2x sub-pixel grid that the burst's frames land on (0...1).
    public var coverage2x: Double
    public var coverage15x: Double
    public var diffractionLimited: Bool
    public var airyToPixel: Double
    public var notes: [String]
}

/// Picks the output scale the burst can actually support: how evenly the frames' sub-pixel
/// offsets cover the output grid, and whether diffraction has already blurred away the detail.
public enum ScaleAdvisor {
    /// - Parameters:
    ///   - H: reference proxy -> frame proxy, for every kept frame (the reference included).
    ///   - pixelPitch: sensor pixel pitch in micrometres, if known.
    public static func advise(H: [Mat3], proxyWidth: Int, proxyHeight: Int, fNumber: Double?, pixelPitch: Double?) -> ScaleAdvice {
        var notes = [String]()
        let pts: [Vec2] = (0..<5).flatMap { j in (0..<5).map { i in
            Vec2(Double(proxyWidth) * (Double(i) + 0.5) / 5, Double(proxyHeight) * (Double(j) + 0.5) / 5)
        } }
        func coverage(_ cells: Int) -> Double {
            var total = 0.0
            for p in pts {
                var occupied = Set<Int>()
                for h in H {
                    let q = h.apply(p)
                    // phase of the frame's raw sample grid under this reference point, mod 2 (one Bayer period)
                    var fx = (2 * q.x).truncatingRemainder(dividingBy: 2), fy = (2 * q.y).truncatingRemainder(dividingBy: 2)
                    if fx < 0 { fx += 2 }
                    if fy < 0 { fy += 2 }
                    let cx = min(cells - 1, Int(fx / 2 * Double(cells))), cy = min(cells - 1, Int(fy / 2 * Double(cells)))
                    occupied.insert(cy * cells + cx)
                }
                total += Double(occupied.count) / Double(cells * cells)
            }
            return total / Double(pts.count)
        }
        let c2 = coverage(4)
        let c15 = coverage(3)
        var rec: Double
        // 12 frames at random phases fill about 54% of the 4×4 grid and 2x already works well;
        // the bar is "enough distinct phases", not "all of them"
        if c2 >= 0.45 && H.count >= 7 { rec = 2 } else if c15 >= 0.45 { rec = 1.5 } else { rec = 1 }
        if rec < 2 {
            notes.append(rec == 1
                ? "The frames barely moved between shots, so there is little sub-pixel detail to recover. Clean 1x will still cut noise."
                : "The frames moved a little but not enough for a full 2x; 1.5x is the honest ceiling.")
        }
        var diffraction = false
        var ratio = 0.0
        if let n = fNumber, let p = pixelPitch, n > 0, p > 0 {
            let airy = 2.44 * 0.55 * n          // micrometres, green light
            ratio = airy / p
            if ratio > 3.2 {
                diffraction = true
                if rec > 1.5 { rec = 1.5 }
                notes.append(String(format: "At f/%.1f diffraction blurs detail across about %.1f pixels, so 2x would add little. Shoot around f/4-f/5.6 for the most detail.", n, ratio))
            }
        }
        return ScaleAdvice(recommended: rec, coverage2x: c2, coverage15x: c15, diffractionLimited: diffraction,
                           airyToPixel: ratio, notes: notes)
    }

    /// Pixel pitch in micrometres from the sensor width (full frame by default) and pixel count.
    public static func pixelPitch(model: String, rawWidth: Int) -> Double {
        let apsc = ["R7", "R10", "R50", "R100", "90D", "80D", "7D", "77D", "M50", "M6", "200D", "250D", "850D", "SL3", "T8i", "R50 V"]
        let m = model.uppercased()
        let isAPSC = apsc.contains { m.hasSuffix(" " + $0.uppercased()) || m.contains(" " + $0.uppercased() + " ") }
        let sensorWidthMM = isAPSC ? 22.3 : 36.0
        return sensorWidthMM * 1000 / Double(max(1, rawWidth))
    }
}
