import XCTest
@testable import LenticularCore

final class PipelineTests: XCTestCase {
    func inputs(_ burst: Synthetic.Burst) -> [StackInput] {
        burst.mosaics.enumerated().map { k, m in
            var info = FrameInfo(id: "f\(k)", fileName: "f\(k).raw")
            info.width = m.width; info.height = m.height; info.fNumber = 5.6
            return StackInput(mosaic: m, info: info)
        }
    }

    func run(_ spec: Synthetic.Spec, reference: Int? = 0, scale: Double = 2) throws -> (StackResult, Double, Double, Synthetic.Burst) {
        let burst = Synthetic.makeBurst(spec)
        var settings = StackSettings()
        settings.scale = scale
        settings.referenceIndex = reference
        let r = try StackPipeline().run(inputs(burst), settings: settings)
        let gt = Synthetic.groundTruth(spec: spec, scale: r.scale, rect: r.outputRect, toScene: burst.truth[r.referenceIndex].inverse ?? .identity, frame: r.referenceIndex)
        let base = Synthetic.baseline(burst.mosaics[r.referenceIndex], scale: r.scale, rect: r.outputRect)
        return (r, Synthetic.psnr(r.image, gt), Synthetic.psnr(base, gt), burst)
    }

    func testSuperResolutionBeatsASingleFrame() throws {
        var spec = Synthetic.Spec()
        spec.width = 512; spec.height = 340
        let (r, merged, single, _) = try run(spec)
        XCTAssertEqual(r.mergedFrameCount, spec.frames)
        XCTAssertGreaterThan(merged, single + 4, "merged \(merged) dB vs single frame \(single) dB")
    }

    func testAlignmentIsSubPixel() throws {
        var spec = Synthetic.Spec()
        spec.width = 512; spec.height = 340; spec.frames = 8
        let (r, _, _, burst) = try run(spec)
        let ref = r.referenceIndex
        for (k, H) in r.transforms {
            let T = burst.truth[k] * (burst.truth[ref].inverse ?? .identity)
            var err = 0.0, n = 0.0
            for y in stride(from: 20.0, to: 150.0, by: 30) {
                for x in stride(from: 20.0, to: 240.0, by: 30) {
                    let p = H.apply(Vec2(x, y)), t = T.apply(Vec2(2 * x, 2 * y))
                    err += (Vec2(2 * p.x, 2 * p.y) - t).length; n += 1
                }
            }
            XCTAssertLessThan(err / n, 0.3, "frame \(k) misaligned by \(err / n) px")
        }
    }

    func testMovingObjectIsRejected() throws {
        var spec = Synthetic.Spec()
        spec.width = 512; spec.height = 340; spec.movingObject = true
        let (_, merged, single, _) = try run(spec)
        XCTAssertGreaterThan(merged, single + 4)
    }

    func testEraseMovingObjects() throws {
        var spec = Synthetic.Spec()
        spec.width = 600; spec.height = 400; spec.movingObject = true
        let burst = Synthetic.makeBurst(spec)
        var settings = StackSettings()
        settings.scale = 2
        settings.removeMovingObjects = true
        let r = try StackPipeline().run(inputs(burst), settings: settings)
        // where the reference saw the (yellow) object, the merge must show the background
        let oc = Synthetic.objectCenter(frame: r.referenceIndex)
        let p = burst.truth[r.referenceIndex].apply(Vec2(oc.x * Double(spec.width), oc.y * Double(spec.width)))
        let x = Int(p.x * r.scale) - r.outputRect.x, y = Int(p.y * r.scale) - r.outputRect.y
        XCTAssert(x >= 0 && y >= 0 && x < r.image.width && y < r.image.height)
        let (red, _, blue) = r.image.pixel(x, y)
        XCTAssertGreaterThan(blue / max(red, 1e-6), 0.5, "the passer-by is still there (r \(red), b \(blue))")
    }

    func testBadFramesAreLeftOut() throws {
        var spec = Synthetic.Spec()
        spec.width = 512; spec.height = 340; spec.blurredFrames = [3]; spec.foreignFrame = 6
        let (r, _, _, _) = try run(spec)
        let dropped = Set(r.frames.filter { !$0.kept }.map(\.index))
        XCTAssertTrue(dropped.contains(3), "blurry frame kept: \(r.frames.map { ($0.index, $0.reason ?? "") })")
        XCTAssertTrue(dropped.contains(6), "foreign frame kept")
    }

    func testAutoReferenceAndLargeShakes() throws {
        var spec = Synthetic.Spec()
        spec.width = 512; spec.height = 340; spec.maxShift = 30; spec.maxRotation = 3
        let (r, merged, single, _) = try run(spec, reference: nil)
        XCTAssertGreaterThan(merged, single + 4)
        XCTAssertGreaterThan(r.outputRect.width, 700)
    }

    func testCropIsCoveredEverywhere() throws {
        var spec = Synthetic.Spec()
        spec.width = 480; spec.height = 320; spec.maxShift = 25
        let (r, _, _, _) = try run(spec)
        // every proxy cell inside the crop must be covered by enough frames
        let c = r.coverage
        let scaleToProxy = 2 * r.scale
        let x0 = Double(r.outputRect.x) / scaleToProxy, y0 = Double(r.outputRect.y) / scaleToProxy
        let x1 = Double(r.outputRect.maxX) / scaleToProxy, y1 = Double(r.outputRect.maxY) / scaleToProxy
        for cy in 0..<c.height {
            for cx in 0..<c.width {
                let px = (Double(cx) + 0.5) * Double(c.step), py = (Double(cy) + 0.5) * Double(c.step)
                if px > x0 + Double(c.step) && px < x1 - Double(c.step) && py > y0 + Double(c.step) && py < y1 - Double(c.step) {
                    XCTAssertGreaterThanOrEqual(Int(c.counts[cy * c.width + cx]), r.minimumFrames)
                }
            }
        }
    }

    func testCancellation() {
        var spec = Synthetic.Spec()
        spec.width = 480; spec.height = 320
        let burst = Synthetic.makeBurst(spec)
        let token = CancelToken()
        token.cancel()
        XCTAssertThrowsError(try StackPipeline().run(inputs(burst), settings: StackSettings(), cancel: token)) { e in
            XCTAssertEqual(e as? StackError, .cancelled)
        }
    }

    func testTooFewFrames() {
        var spec = Synthetic.Spec()
        spec.width = 320; spec.height = 220; spec.frames = 2
        let burst = Synthetic.makeBurst(spec)
        XCTAssertThrowsError(try StackPipeline().run(inputs(burst), settings: StackSettings()))
    }
}

final class GeometryTests: XCTestCase {
    func testHomographyRecoversWithOutliers() {
        let truth = Mat3.similarity(angle: 0.03, scale: 1.01, translation: Vec2(12, -7), center: Vec2(200, 150))
        var rng = SplitMix64(seed: 9)
        var pairs = [PointPair]()
        for i in 0..<300 {
            let p = Vec2(rng.nextDouble() * 400, rng.nextDouble() * 300)
            var q = truth.apply(p)
            if i % 4 == 0 { q = Vec2(rng.nextDouble() * 400, rng.nextDouble() * 300) }   // 25% outliers
            pairs.append(PointPair(p, q))
        }
        guard let fit = Homography.estimate(pairs, threshold: 1.5, width: 400, height: 300, seed: 1) else { return XCTFail("no fit") }
        for p in [Vec2(10, 10), Vec2(390, 290), Vec2(200, 150)] {
            XCTAssertLessThan((fit.transform.apply(p) - truth.apply(p)).length, 0.2)
        }
    }

    func testBurstGrouping() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        func frame(_ i: Int, _ dt: Double) -> FrameInfo {
            var f = FrameInfo(id: "\(i)", fileName: "IMG_\(i).CR3")
            f.model = "EOS R6"; f.width = 6000; f.height = 4000; f.captureTime = t0.addingTimeInterval(dt)
            return f
        }
        let groups = Bursts.group([frame(1, 0), frame(2, 0.2), frame(3, 0.4), frame(4, 10), frame(5, 10.1), frame(6, 10.3)])
        XCTAssertEqual(groups.map { $0.frames.count }, [3, 3])
    }
}
