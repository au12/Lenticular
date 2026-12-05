import XCTest
@testable import LenticularCore

/// Smooth areas stay smooth (no patchwork of rejections), water that never stops is handled as a
/// whole (frozen as the reference saw it, or blended like a long exposure), and none of that
/// touches still detail or things passing through.
final class MotionTests: XCTestCase {
    func inputs(_ burst: Synthetic.Burst) -> [StackInput] {
        burst.mosaics.enumerated().map { k, m in
            var info = FrameInfo(id: "f\(k)", fileName: "f\(k).raw")
            info.width = m.width; info.height = m.height; info.fNumber = 5.6
            return StackInput(mosaic: m, info: info)
        }
    }

    func merge(_ spec: Synthetic.Spec, smooth: Bool = false, removeMoving: Bool = false) throws -> (StackResult, Synthetic.Burst) {
        let burst = Synthetic.makeBurst(spec)
        var settings = StackSettings()
        settings.scale = 2
        settings.referenceIndex = 0
        settings.sharpen = 0
        settings.smoothMotion = smooth
        settings.removeMovingObjects = removeMoving
        return (try StackPipeline().run(inputs(burst), settings: settings), burst)
    }

    /// PSNR against `truth` over the output pixels whose scene point passes `keep` (with a margin).
    func psnr(_ img: RGBImage, _ truth: RGBImage, result r: StackResult, burst: Synthetic.Burst,
              keep: (Double, Double) -> Bool) -> Double {
        let toScene = burst.truth[r.referenceIndex].inverse ?? .identity
        let W = Double(burst.spec.width)
        var se = 0.0, n = 0
        for oy in stride(from: 0, to: img.height, by: 2) {
            for ox in stride(from: 0, to: img.width, by: 2) {
                let X = (Double(ox + r.outputRect.x) + 0.5) / r.scale, Y = (Double(oy + r.outputRect.y) + 0.5) / r.scale
                let s = toScene.apply(Vec2(X, Y))
                guard keep(s.x / W, s.y / W) else { continue }
                for c in 0..<3 {
                    let i = (oy * img.width + ox) * 3 + c
                    let d = Double(min(img.data[i], 1) - min(truth.data[i], 1))
                    se += d * d; n += 1
                }
            }
        }
        return n > 0 ? 10 * log10(1 / max(se / Double(n), 1e-12)) : 0
    }

    func insideWater(_ u: Double, _ v: Double) -> Bool { u > 0.78 && u < 0.94 && v > 0.48 && v < 0.61 }
    func farFromWater(_ u: Double, _ v: Double) -> Bool { !(u > 0.70 && v > 0.40) }

    // MARK: no motion where nothing moves by itself

    func testAliasingAndPassersByAreNotMotion() throws {
        var spec = Synthetic.Spec()
        spec.width = 512; spec.height = 340; spec.movingObject = true
        let (r, _) = try merge(spec)
        // the resolution chart aliases differently in every frame; the passer-by covers each point
        // for a few frames only: neither may be taken for water
        XCTAssertLessThan(r.motionCoverage, 0.005, "motion found where nothing flows: \(r.motionCoverage)")
        XCTAssertFalse(r.quality.details.contains { $0.contains("long exposure") })
    }

    func testDriftingSkyIsAveragedNotRejected() throws {
        var spec = Synthetic.Spec()
        spec.width = 512; spec.height = 340; spec.cloudDrift = 0.05
        let (r, _) = try merge(spec)
        // the sky changes smoothly by up to ±5% between frames: every frame should still count
        // there (rejected patch by patch, it turns into blotches with steps between them)
        let t = r.trustMap
        var sum: Float = 0, n: Float = 0
        for y in Int(Double(t.height) * 0.08)..<Int(Double(t.height) * 0.30) {
            for x in Int(Double(t.width) * 0.05)..<Int(Double(t.width) * 0.25) { sum += t[x, y]; n += 1 }
        }
        let mean = sum / max(1, n)
        XCTAssertGreaterThan(mean, Float(r.mergedFrameCount) * 0.95, "sky trust \(mean) of \(r.mergedFrameCount) frames")
        XCTAssertLessThan(r.motionCoverage, 0.005)
    }

    // MARK: water

    func testFlowingWaterIsFrozenAsTheReferenceSawIt() throws {
        var spec = Synthetic.Spec()
        spec.width = 512; spec.height = 340; spec.water = true
        let (r, burst) = try merge(spec)
        XCTAssertGreaterThan(r.motionCoverage, 0.05, "the water wasn't found")
        XCTAssert(r.quality.details.contains { $0.contains("as the reference frame saw it") })
        let toScene = burst.truth[r.referenceIndex].inverse ?? .identity
        let reference = Synthetic.groundTruth(spec: spec, scale: r.scale, rect: r.outputRect, toScene: toScene, frame: r.referenceIndex)
        // one moment, coherently: close to the reference's water, not a mix of every frame's
        let water = psnr(r.image, reference, result: r, burst: burst, keep: insideWater)
        XCTAssertGreaterThan(water, 26, "frozen water is \(water) dB from the reference's")
    }

    func testLongExposureBlendsWaterAndLeavesTheRestAlone() throws {
        var spec = Synthetic.Spec()
        spec.width = 512; spec.height = 340; spec.water = true
        let (frozen, burst) = try merge(spec)
        let (smooth, _) = try merge(spec, smooth: true)
        XCTAssert(smooth.quality.details.contains { $0.contains("long exposure") })
        XCTAssertEqual(frozen.outputRect, smooth.outputRect)
        let toScene = burst.truth[smooth.referenceIndex].inverse ?? .identity
        // what a long exposure would see: the water of every frame, averaged
        var mean = RGBImage(width: smooth.image.width, height: smooth.image.height)
        for k in 0..<spec.frames {
            let gt = Synthetic.groundTruth(spec: spec, scale: smooth.scale, rect: smooth.outputRect, toScene: toScene, frame: k)
            for i in 0..<mean.data.count { mean.data[i] += gt.data[i] / Float(spec.frames) }
        }
        let smoothWater = psnr(smooth.image, mean, result: smooth, burst: burst, keep: insideWater)
        let frozenWater = psnr(frozen.image, mean, result: frozen, burst: burst, keep: insideWater)
        XCTAssertGreaterThan(smoothWater, frozenWater + 3, "long exposure \(smoothWater) dB vs frozen \(frozenWater) dB from the average")
        // the rest of the picture is the same merge
        let reference = Synthetic.groundTruth(spec: spec, scale: smooth.scale, rect: smooth.outputRect, toScene: toScene, frame: smooth.referenceIndex)
        let stillSmooth = psnr(smooth.image, reference, result: smooth, burst: burst, keep: farFromWater)
        let stillFrozen = psnr(frozen.image, reference, result: frozen, burst: burst, keep: farFromWater)
        XCTAssertEqual(stillSmooth, stillFrozen, accuracy: 0.3)
    }

    func testPassersByAreNotBlendedIntoTheLongExposure() throws {
        var spec = Synthetic.Spec()
        spec.width = 600; spec.height = 400; spec.movingObject = true; spec.water = true
        let (r, burst) = try merge(spec, smooth: true)
        // where the reference saw the (yellow) passer-by, it is still there, solid
        let oc = Synthetic.objectCenter(frame: r.referenceIndex)
        let p = burst.truth[r.referenceIndex].apply(Vec2(oc.x * Double(spec.width), oc.y * Double(spec.width)))
        let x = Int(p.x * r.scale) - r.outputRect.x, y = Int(p.y * r.scale) - r.outputRect.y
        XCTAssert(x >= 0 && y >= 0 && x < r.image.width && y < r.image.height)
        let (red, green, blue) = r.image.pixel(x, y)
        XCTAssertGreaterThan(red, 0.6, "the passer-by faded (r \(red), g \(green), b \(blue))")
        XCTAssertLessThan(blue / max(red, 1e-6), 0.3, "the passer-by was blended with the background")
    }

    // MARK: pieces

    func testTileWeightsChangeSmoothly() {
        // one soft tile among sharp ones: its weight must fade in, not step at the tile's edges
        let tile = 64, tx = 4, ty = 3
        var weights = [Float](repeating: 1, count: tx * ty)
        weights[1 * tx + 1] = 0.2
        let w = tx * tile, h = ty * tile
        var map = [UInt8](repeating: 255, count: w * h)
        StackPipeline.applyTileWeights(&map, weights: weights, tile: tile, tilesX: tx, tilesY: ty, width: w, height: h, motion: nil)
        var worst = 0
        for y in 0..<h {
            for x in 1..<w { worst = max(worst, abs(Int(map[y * w + x]) - Int(map[y * w + x - 1]))) }
        }
        XCTAssertLessThanOrEqual(worst, 4, "the weight jumps by \(worst) between neighbours")
        XCTAssertLessThan(map[(tile + tile / 2) * w + tile + tile / 2], 70)      // the soft tile's centre
        XCTAssertEqual(map[(tile / 2) * w + 3 * tile + tile / 2], 255)            // far from it
    }

    func testRejectionsFadeOut() {
        // a single rejected pixel: rejected itself and two pixels around it (the min filter), then
        // fading back in over the next few instead of stopping at a hard square
        let w = 41, h = 41
        var raw = [Float](repeating: 1, count: w * h)
        raw[20 * w + 20] = 0
        let out = Robustness.spread(raw, width: w, height: h, minRadius: 2, feather: 2)
        XCTAssertEqual(out[20 * w + 20], 0, accuracy: 1e-6)
        XCTAssertEqual(out[22 * w + 22], 0, accuracy: 1e-6)
        XCTAssertGreaterThan(out[20 * w + 24], 0.1)
        XCTAssertLessThan(out[20 * w + 24], 0.9)
        XCTAssertLessThan(out[20 * w + 23], out[20 * w + 24])
        XCTAssertLessThan(out[20 * w + 24], out[20 * w + 25])
        XCTAssertEqual(out[20 * w + 27], 1, accuracy: 1e-6)
    }

    func testPreviewsAreDithered() {
        // a very gentle ramp, the kind a clean merge leaves in the sky: undithered it is a few
        // flat bands; dithered, every column averages out to its true level
        let w = 256, h = 64
        var img = RGBImage(width: w, height: h)
        for y in 0..<h {
            for x in 0..<w {
                let v = 0.30 + 0.02 * Float(x) / Float(w)
                let i = (y * w + x) * 3
                img.data[i] = v; img.data[i + 1] = v; img.data[i + 2] = v
            }
        }
        let color = CameraColor.identity
        let flat = ToneMap.render8(img, color: color, exposure: 1, dither: false)
        let dithered = ToneMap.render8(img, color: color, exposure: 1)
        func column(_ px: [UInt8], _ x: Int) -> Double {
            var s = 0.0
            for y in 0..<h { s += Double(px[(y * w + x) * 3 + 1]) }
            return s / Double(h)
        }
        // undithered: whole runs of columns share one value (the bands)
        var longest = 0, run = 1
        for x in 1..<w {
            if flat[x * 3 + 1] == flat[(x - 1) * 3 + 1] { run += 1; longest = max(longest, run) } else { run = 1 }
        }
        XCTAssertGreaterThan(longest, 20)
        // dithered: column means follow the ramp smoothly, within a fraction of a step
        var maxJump = 0.0
        for x in 8..<w { maxJump = max(maxJump, abs(column(dithered, x) - column(dithered, x - 8))) }
        XCTAssertLessThan(maxJump, 0.9, "dithered columns still step by \(maxJump)")
        let meanFlat = (0..<w).map { column(flat, $0) }.reduce(0, +) / Double(w)
        let meanDither = (0..<w).map { column(dithered, $0) }.reduce(0, +) / Double(w)
        XCTAssertEqual(meanDither, meanFlat, accuracy: 0.3)
    }
}
