import XCTest
@testable import LenticularCore

/// Dense alignment and capture sharpening on controlled inputs.
final class AlignmentTests: XCTestCase {
    /// A smooth, lens-blurred looking scene in proxy pixels.
    func scene(_ x: Double, _ y: Double) -> Double {
        var v = 0.3 + 0.08 * sin(x * 0.23 + 1) * cos(y * 0.19) + 0.06 * sin(x * 0.09 + y * 0.13) + 0.04 * cos(x * 0.31 - y * 0.27)
        if x + 0.3 * y > 180 { v += 0.15 }      // a soft step (a subject edge)
        return v
    }

    func render(width W: Int, height H: Int, noise: Double, seed: UInt64, warp: (Double, Double) -> (Double, Double)) -> Plane {
        var p = Plane(width: W, height: H)
        var rng = SplitMix64(seed: seed)
        for y in 0..<H {
            for x in 0..<W {
                var acc = 0.0
                for (sx, sy) in [(0.25, 0.25), (0.75, 0.25), (0.25, 0.75), (0.75, 0.75)] {
                    let (qx, qy) = warp(Double(x) + sx, Double(y) + sy)
                    acc += scene(qx, qy)
                }
                p[x, y] = Float(acc / 4 + noise * rng.gaussian())
            }
        }
        return p
    }

    /// Residual motion that no homography explains (a lens-distortion-like bulge of up to ~0.7 px)
    /// is recovered to a small fraction of a pixel; where there's none, none is invented.
    func testDenseAlignmentRecoversResidualMotion() {
        let W = 320, H = 220
        let cx = Double(W) / 2, cy = Double(H) / 2
        // frame content = scene displaced by d(x): frame(x) = scene(x - d(x))
        func d(_ x: Double, _ y: Double) -> (Double, Double) {
            let rx = (x - cx) / cx, ry = (y - cy) / cy
            let k = 1.2 * (rx * rx + ry * ry) / 2
            return (k * rx, k * ry)
        }
        let ref = render(width: W, height: H, noise: 0.0008, seed: 1) { ($0, $1) }
        let frame = render(width: W, height: H, noise: 0.0008, seed: 2) { x, y in
            let (dx, dy) = d(x, y)
            return (x - dx, y - dy)
        }
        let fr = FlowReference(proxy: ref)
        let zero = FlowField.zero(proxyWidth: W, proxyHeight: H)
        let flow = DenseAlign.refine(reference: fr, frame: frame, H: .identity, initial: zero)
        // the flow maps reference -> frame: W(x + u) = R(x), so u should equal d at x (to first order)
        var errs = [Double](), truthMags = [Double]()
        for y in stride(from: 24.0, to: Double(H) - 24, by: 12) {
            for x in stride(from: 24.0, to: Double(W) - 24, by: 12) {
                let u = flow.displacement(x, y), t = d(x, y)
                errs.append(((u.x - t.0) * (u.x - t.0) + (u.y - t.1) * (u.y - t.1)).squareRoot())
                truthMags.append((t.0 * t.0 + t.1 * t.1).squareRoot())
            }
        }
        errs.sort(); truthMags.sort()
        let median = errs[errs.count / 2], p90 = errs[errs.count * 9 / 10]
        XCTAssertGreaterThan(truthMags[truthMags.count * 9 / 10], 0.3, "the test needs real residual motion")
        XCTAssertLessThan(median, 0.08, "median error \(median) px")
        XCTAssertLessThan(p90, 0.2, "90th percentile error \(p90) px")

        // the same frame seen through its exact motion leaves nothing to fix
        let still = render(width: W, height: H, noise: 0.0008, seed: 3) { ($0, $1) }
        let none = DenseAlign.refine(reference: fr, frame: still, H: .identity, initial: zero)
        var mags = (0..<none.dx.count).map { Double((none.dx[$0] * none.dx[$0] + none.dy[$0] * none.dy[$0]).squareRoot()) }
        mags.sort()
        XCTAssertLessThan(mags[mags.count * 9 / 10], 0.05, "invented motion: \(mags[mags.count * 9 / 10]) px")
    }

    /// Capture sharpening steepens edges, leaves flat noisy areas alone and keeps every value sane.
    func testCaptureSharpening() {
        let W = 160, H = 96
        var img = RGBImage(width: W, height: H)
        var rng = SplitMix64(seed: 9)
        func edge(_ x: Double) -> Double { 0.2 + 0.4 / (1 + exp(-(x - 80.3) / 0.45)) }     // an edge as soft as a merge leaves it
        for y in 0..<H {
            for x in 0..<W {
                let v = edge(Double(x)) + 0.002 * rng.gaussian()
                for c in 0..<3 { img.data[(y * W + x) * 3 + c] = Float(v * [0.9, 1.0, 0.8][c]) }
            }
        }
        let before = img
        CaptureSharpen.apply(&img, parameters: .forMerge(scale: 1.5, strength: 1))
        func slope(_ im: RGBImage) -> Float {
            var m: Float = 0
            for x in 70..<90 { m = max(m, im.data[(48 * W + x + 1) * 3 + 1] - im.data[(48 * W + x) * 3 + 1]) }
            return m
        }
        XCTAssertGreaterThan(slope(img), slope(before) * 1.15, "edge not sharper: \(slope(before)) → \(slope(img))")
        func flatSD(_ im: RGBImage) -> Double {
            var s = 0.0, s2 = 0.0, n = 0.0
            for y in 10..<86 { for x in 10..<50 { let v = Double(im.data[(y * W + x) * 3 + 1]); s += v; s2 += v * v; n += 1 } }
            return (s2 / n - (s / n) * (s / n)).squareRoot()
        }
        XCTAssertLessThan(flatSD(img), flatSD(before) * 1.15, "noise in flat areas was sharpened")
        XCTAssertFalse(img.data.contains { !$0.isFinite || $0 < 0 })
        // colour ratios are kept
        let i = (48 * W + 82) * 3
        XCTAssertEqual(img.data[i] / img.data[i + 1], before.data[i] / before.data[i + 1], accuracy: 1e-3)
    }
}
