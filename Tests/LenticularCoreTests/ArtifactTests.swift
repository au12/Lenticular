import XCTest
@testable import LenticularCore

/// The things that make a merge look processed: colour fringes, colour speckles, halos.
final class ArtifactTests: XCTestCase {
    /// A neutral texture with structure in every direction (so red, green and blue line up tile by tile).
    static func texture(_ x: Double, _ y: Double) -> Double {
        0.32 + 0.12 * sin(0.21 * x + 0.13 * y) + 0.09 * sin(0.07 * x - 0.19 * y)
            + 0.07 * sin(0.31 * x + 0.05 * y) * cos(0.11 * y) + 0.05 * sin(0.43 * x - 0.37 * y)
    }

    /// A mosaic whose red and blue see the scene scaled about the centre by 1 + κ (lateral CA).
    static func fringedMosaic(width W: Int, height H: Int, red kr: Double, blue kb: Double) -> Mosaic {
        var m = Mosaic(width: W, height: H, cfa: .rggb)
        let cx = Double(W) / 2, cy = Double(H) / 2
        for y in 0..<H {
            for x in 0..<W {
                let c = m.cfa.color(x, y)
                let k = c == 0 ? kr : (c == 2 ? kb : 0)
                let px = Double(x) + 0.5, py = Double(y) + 0.5
                let sx = cx + (px - cx) * (1 + k), sy = cy + (py - cy) * (1 + k)
                let gain = c == 0 ? 0.8 : (c == 2 ? 0.6 : 1.0)
                m.data[y * W + x] = Float16(texture(sx, sy) * gain)
            }
        }
        return m
    }

    func testLateralChromaticAberrationIsMeasured() throws {
        let W = 512, H = 384
        let m = Self.fringedMosaic(width: W, height: H, red: 0.004, blue: -0.003)
        let ca = try XCTUnwrap(LateralCA.estimate(m))
        let corner = (Double(W * W + H * H)).squareRoot() / 2
        let worst = ca.maxShift
        XCTAssertEqual(worst.red, 0.004 * corner, accuracy: 0.2, "red \(ca.red)")
        XCTAssertEqual(worst.blue, 0.003 * corner, accuracy: 0.2, "blue \(ca.blue)")
        // red is imaged larger: to find red's view of a point, look nearer the centre
        let o = ca.offset(channel: 0, x: Double(W) - 10, y: Double(H) / 2)
        XCTAssertLessThan(o.0, -0.5)
        XCTAssertNil(LateralCA.estimate(Self.fringedMosaic(width: W, height: H, red: 0, blue: 0)), "no fringing reported as some")
    }

    func testMergeCorrectsLateralChromaticAberration() throws {
        let W = 512, H = 384
        let m = Self.fringedMosaic(width: W, height: H, red: 0.004, blue: -0.003)
        let ca = try XCTUnwrap(LateralCA.estimate(m))
        let pw = m.proxyWidth, ph = m.proxyHeight
        let frames = (0..<3).map { k in
            MergeFrame(mosaic: m, H: .identity, flow: .zero(proxyWidth: pw, proxyHeight: ph), gain: 1,
                       robustness: [UInt8](repeating: 255, count: pw * ph), isReference: k == 0)
        }
        let precision = PrecisionMap(width: pw, height: ph, isotropic: 0.6)
        var settings = MergeSettings()
        settings.scale = 1
        let rect = PixelRect(x: 0, y: 0, width: W, height: H)
        let plain = CPUMerge.render(frames: frames, precision: precision, settings: settings, rect: rect)
        settings.chromaticAberration = ca
        let fixed = CPUMerge.render(frames: frames, precision: precision, settings: settings, rect: rect)
        // in the corners, red and blue (normalised) should follow green once corrected
        func misfit(_ img: RGBImage) -> Double {
            var e = 0.0, n = 0.0
            for (x0, y0) in [(8, 8), (W - 72, 8), (8, H - 72), (W - 72, H - 72)] {
                for y in y0..<(y0 + 64) {
                    for x in x0..<(x0 + 64) {
                        let i = (y * W + x) * 3
                        let g = Double(img.data[i + 1])
                        let dr = Double(img.data[i]) / 0.8 - g, db = Double(img.data[i + 2]) / 0.6 - g
                        e += dr * dr + db * db; n += 2
                    }
                }
            }
            return (e / n).squareRoot()
        }
        XCTAssertLessThan(misfit(fixed), misfit(plain) * 0.5, "corrected \(misfit(fixed)) vs plain \(misfit(plain))")
    }

    /// A pale line over green keeps its own colour, a lone colour speckle goes, luminance stays.
    func testFalseColorKeepsThinLinesAndLuminance() {
        let W = 64, H = 48
        var img = RGBImage(width: W, height: H)
        let bg: (Float, Float, Float) = (0.2, 0.5, 0.15)
        for y in 0..<H { for x in 0..<W { let i = (y * W + x) * 3; img.data[i] = bg.0; img.data[i + 1] = bg.1; img.data[i + 2] = bg.2 } }
        for y in 0..<H { let i = (y * W + 30) * 3; img.data[i] = 0.6; img.data[i + 1] = 0.6; img.data[i + 2] = 0.6 }   // thin pale line
        let sp = (20 * W + 10) * 3
        img.data[sp] = 0.4                                                                                           // red speckle
        func lum(_ im: RGBImage, _ i: Int) -> Float { (im.data[i] + 2 * im.data[i + 1] + im.data[i + 2]) / 4 }
        let before = img
        FalseColor.suppress(&img, scale: 2)
        let li = (24 * W + 30) * 3
        XCTAssertEqual(img.data[li], img.data[li + 1], accuracy: 0.01, "the line took the background's colour")
        XCTAssertEqual(img.data[li + 2], img.data[li + 1], accuracy: 0.01)
        XCTAssertEqual(img.data[sp] - img.data[sp + 1], bg.0 - bg.1, accuracy: 0.01, "speckle left")
        for i in [li, sp, (5 * W + 5) * 3] { XCTAssertEqual(lum(img, i), lum(before, i), accuracy: 1e-5) }
    }

    /// Sharpening a bright line on grey: crisper, without a dark rim beside it.
    func testSharpeningKeepsHalosDown() {
        let W = 96, H = 64
        var img = RGBImage(width: W, height: H)
        for y in 0..<H {
            for x in 0..<W {
                // a 2 px bright line at x = 48, blurred like a merge leaves it
                var v = 0.0
                for k in 0..<2 { let d = Double(x) - (47.5 + Double(k)); v += exp(-d * d / 2) / (2.0 * Double.pi).squareRoot() }
                let value = Float(0.3 + 0.5 * v)
                for c in 0..<3 { img.data[(y * W + x) * 3 + c] = value }
            }
        }
        let before = img
        CaptureSharpen.apply(&img, parameters: .forMerge(scale: 2, strength: 1.35))
        let row = 32
        func at(_ im: RGBImage, _ x: Int) -> Float { im.data[(row * W + x) * 3 + 1] }
        XCTAssertGreaterThan(at(img, 48), at(before, 48) * 1.03, "line not crisper")
        var lowest: Float = 1
        for x in 38..<58 { lowest = min(lowest, at(img, x)) }
        XCTAssertGreaterThan(lowest, 0.3 - 0.03 * 0.5, "dark halo: \(lowest)")
    }

    func testReferenceFillsInSmoothly() {
        let s = MergeSettings()
        XCTAssertEqual(s.fallbackBoost(trust: 10), 1)
        XCTAssertEqual(s.fallbackBoost(trust: s.frameThreshold), 1)
        XCTAssertEqual(s.fallbackBoost(trust: 0), s.referenceBoost, accuracy: 1e-6)
        var last: Float = 0
        for t in stride(from: Float(4), through: 0, by: -0.25) {
            let b = s.fallbackBoost(trust: t)
            XCTAssertGreaterThanOrEqual(b, last)
            last = b
        }
    }
}
