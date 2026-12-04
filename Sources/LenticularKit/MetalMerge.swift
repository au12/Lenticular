import Foundation
import Metal
import LenticularCore

/// The merge on the GPU. Mirrors `CPUMerge.mergePixel` operation for operation (the CPU engine is
/// the reference; a self-test compares them on first use and falls back to the CPU if they differ).
public final class MetalMergeEngine: MergeEngine {
    public let device: MTLDevice
    let queue: MTLCommandQueue
    let pipeline: MTLComputePipelineState
    public var name: String { "GPU (\(device.name))" }

    // buffers kept between calls of one stack run (main render, then verify's patches)
    private var mosaicBuffer: MTLBuffer?
    private var mosaicKey: [Int] = []

    public init?() {
        guard let d = MTLCreateSystemDefaultDevice(), let q = d.makeCommandQueue() else { return nil }
        do {
            let options = MTLCompileOptions()
            options.fastMathEnabled = false            // keep exp() and divisions faithful to the CPU reference
            let lib = try d.makeLibrary(source: MetalMergeEngine.source, options: options)
            guard let fn = lib.makeFunction(name: "lenticularMerge") else { return nil }
            pipeline = try d.makeComputePipelineState(function: fn)
        } catch {
            Diagnostics.log(.error, "Metal merge kernel failed to build: \(error)")
            return nil
        }
        device = d
        queue = q
    }

    public func finish() {
        mosaicBuffer = nil
        mosaicKey = []
    }

    enum GPUError: Error { case buffer(String), commandBuffer(String), unsupported(String) }

    /// Identifies the frames' pixel data cheaply, so verify's re-renders reuse the uploaded mosaics.
    private func key(_ frames: [MergeFrame]) -> [Int] {
        var k = [frames.count]
        for f in frames {
            let m = f.mosaic
            k += [m.width, m.height, m.data.count]
            let n = m.data.count
            for j in 0..<8 { k.append(Int(Float(m.data[(n / 9) * (j + 1)]) * 1_000_000)) }
        }
        return k
    }

    public func render(frames: [MergeFrame], precision: PrecisionMap, settings: MergeSettings, rect: PixelRect,
                       defects: DefectMap?, progress: @escaping (Double) -> Void, cancelled: @escaping () -> Bool) throws -> RGBImage {
        try renderPatches(frames: frames, precision: precision, settings: settings, rects: [rect], defects: defects,
                          progress: progress, cancelled: cancelled)[0]
    }

    public func renderPatches(frames: [MergeFrame], precision: PrecisionMap, settings: MergeSettings, rects: [PixelRect],
                              defects: DefectMap?, progress: @escaping (Double) -> Void,
                              cancelled: @escaping () -> Bool) throws -> [RGBImage] {
        guard let refIndex = frames.firstIndex(where: { $0.isReference }) else { return rects.map { RGBImage(width: $0.width, height: $0.height) } }
        let ref = frames[refIndex].mosaic
        let mw = ref.width, mh = ref.height, pw = ref.proxyWidth, ph = ref.proxyHeight
        let flow0 = frames[refIndex].flow
        for f in frames where f.mosaic.width != mw || f.mosaic.height != mh || f.flow.gridWidth != flow0.gridWidth
            || f.flow.gridHeight != flow0.gridHeight || f.flow.tileSize != flow0.tileSize || f.robustness.count != pw * ph {
            throw GPUError.unsupported("frames differ in size")
        }

        // mosaics: one buffer of halves, uploaded once per run
        let k = key(frames)
        if mosaicBuffer == nil || k != mosaicKey {
            mosaicBuffer = nil
            let bytes = frames.count * mw * mh * 2
            guard bytes <= device.maxBufferLength, let buf = device.makeBuffer(length: bytes, options: .storageModeShared) else {
                throw GPUError.buffer("mosaics (\(bytes / 1_048_576) MB)")
            }
            let dst = buf.contents()
            for (i, f) in frames.enumerated() {
                f.mosaic.data.withUnsafeBytes { src in
                    (dst + i * mw * mh * 2).copyMemory(from: src.baseAddress!, byteCount: mw * mh * 2)
                }
            }
            mosaicBuffer = buf
            mosaicKey = k
        }
        guard let mosaics = mosaicBuffer else { throw GPUError.buffer("mosaics") }

        // trust maps, flows, frame records, precision, defects
        var robust = [UInt8]()
        robust.reserveCapacity(frames.count * pw * ph)
        for f in frames { robust += f.robustness }
        // flows: interleaved dx, dy per cell, written straight into the GPU buffer (dense fields are big)
        let cells = flow0.dx.count
        let flowBytes = max(16, frames.count * cells * 2 * MemoryLayout<Float>.stride)
        guard flowBytes <= device.maxBufferLength, let flowBuf = device.makeBuffer(length: flowBytes, options: .storageModeShared) else {
            throw GPUError.buffer("flow (\(flowBytes / 1_048_576) MB)")
        }
        let flowPtr = flowBuf.contents().bindMemory(to: Float.self, capacity: frames.count * cells * 2)
        for (k, f) in frames.enumerated() {
            let base = flowPtr + k * cells * 2
            f.flow.dx.withUnsafeBufferPointer { dx in
                f.flow.dy.withUnsafeBufferPointer { dy in
                    for i in 0..<cells { base[2 * i] = dx[i]; base[2 * i + 1] = dy[i] }
                }
            }
        }
        // brightness corrections: one grid per frame (ones where there's none), all the same size
        let unitGain = GainField.unit(proxyWidth: pw, proxyHeight: ph)
        var gainValues = [Float]()
        gainValues.reserveCapacity(frames.count * unitGain.values.count)
        for f in frames {
            if let g = f.localGain, g.gridWidth == unitGain.gridWidth, g.gridHeight == unitGain.gridHeight, g.cell == unitGain.cell {
                gainValues += g.values
            } else {
                if f.localGain != nil { throw GPUError.unsupported("brightness grids differ in size") }
                gainValues += unitGain.values
            }
        }
        var records = [UInt32]()
        for (i, f) in frames.enumerated() {
            let t = f.precisionTransform(proxyWidth: pw, proxyHeight: ph)
            for v in f.H.m { records.append(Float(v).bitPattern) }
            for v in [t.0, t.1, t.2, t.3] { records.append(v.bitPattern) }
            records.append(f.gain.bitPattern)
            records.append(f.isReference ? 1 : 0)
            records.append(UInt32(i * mw * mh))
            records.append(UInt32(i * pw * ph))
            records.append(UInt32(i * flow0.dx.count))
            records.append(UInt32(i * unitGain.values.count))
            records.append(0)
        }
        let prec = precision.xx + precision.yy + precision.xy
        var defectWords: [UInt32] = [0]
        if let d = defects, d.count > 0 {
            defectWords = d.bits.flatMap { [UInt32(truncatingIfNeeded: $0), UInt32(truncatingIfNeeded: $0 >> 32)] }
        }
        func buffer<T>(_ a: [T], _ what: String) throws -> MTLBuffer {
            let len = max(16, a.count * MemoryLayout<T>.stride)
            guard len <= device.maxBufferLength else { throw GPUError.buffer(what) }
            let b = a.withUnsafeBytes { raw -> MTLBuffer? in
                raw.count > 0 ? device.makeBuffer(bytes: raw.baseAddress!, length: raw.count, options: .storageModeShared)
                              : device.makeBuffer(length: 16, options: .storageModeShared)
            }
            guard let buf = b else { throw GPUError.buffer(what) }
            return buf
        }
        let robustBuf = try buffer(robust, "trust")
        let frameBuf = try buffer(records, "frames")
        let precBuf = try buffer(prec, "precision")
        let defectBuf = try buffer(defectWords, "defects")
        let gainBuf = try buffer(gainValues, "brightness")
        let cfa = ref.cfa.colors.map { UInt32($0) }
        // lateral chromatic aberration: flag, centre, radius, then red and blue (tx, ty, a, b)
        var caParams = [UInt32](repeating: 0, count: 12)
        if let ca = settings.chromaticAberration {
            let values: [Double] = [ca.cx, ca.cy, ca.radius, ca.red.tx, ca.red.ty, ca.red.a, ca.red.b,
                                    ca.blue.tx, ca.blue.ty, ca.blue.a, ca.blue.b]
            caParams = [1]
            for v in values { caParams.append(Float(v).bitPattern) }
        }

        // render each rect in tiles (short command buffers keep the display responsive)
        let tileSize = 1024
        var results = [RGBImage]()
        let totalPixels = max(1, rects.reduce(0) { $0 + $1.width * $1.height })
        var donePixels = 0
        let outBytes = tileSize * tileSize * 3 * 4
        guard let outBuf = device.makeBuffer(length: outBytes, options: .storageModeShared) else { throw GPUError.buffer("output") }
        for rect in rects {
            var image = RGBImage(width: rect.width, height: rect.height)
            var ty = 0
            while ty < rect.height {
                var tx = 0
                while tx < rect.width {
                    if cancelled() { throw StackError.cancelled }
                    let w = min(tileSize, rect.width - tx), h = min(tileSize, rect.height - ty)
                    var params: [UInt32] = [
                        UInt32(frames.count), UInt32(mw), UInt32(mh), UInt32(pw), UInt32(ph),
                        UInt32(flow0.gridWidth), UInt32(flow0.gridHeight), UInt32(flow0.tileSize),
                        UInt32(rect.x + tx), UInt32(rect.y + ty), UInt32(w), UInt32(h),
                        Float(settings.scale).bitPattern, settings.frameThreshold.bitPattern, settings.referenceBoost.bitPattern,
                        defects.map { $0.count > 0 ? 1 : 0 } ?? 0,
                        cfa[0], cfa[1], cfa[2], cfa[3],
                        UInt32(unitGain.gridWidth), UInt32(unitGain.gridHeight), unitGain.cell.bitPattern,
                    ]
                    params += caParams
                    guard let cb = queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else {
                        throw GPUError.commandBuffer("could not create a command buffer")
                    }
                    enc.setComputePipelineState(pipeline)
                    enc.setBuffer(mosaics, offset: 0, index: 0)
                    enc.setBuffer(robustBuf, offset: 0, index: 1)
                    enc.setBuffer(flowBuf, offset: 0, index: 2)
                    enc.setBuffer(frameBuf, offset: 0, index: 3)
                    enc.setBuffer(precBuf, offset: 0, index: 4)
                    enc.setBuffer(defectBuf, offset: 0, index: 5)
                    params.withUnsafeBytes { enc.setBytes($0.baseAddress!, length: $0.count, index: 6) }
                    enc.setBuffer(outBuf, offset: 0, index: 7)
                    enc.setBuffer(gainBuf, offset: 0, index: 8)
                    let tg = MTLSize(width: 16, height: 16, depth: 1)
                    enc.dispatchThreads(MTLSize(width: w, height: h, depth: 1), threadsPerThreadgroup: tg)
                    enc.endEncoding()
                    cb.commit()
                    cb.waitUntilCompleted()
                    if let e = cb.error { throw GPUError.commandBuffer(e.localizedDescription) }
                    let src = outBuf.contents().bindMemory(to: Float.self, capacity: w * h * 3)
                    image.data.withUnsafeMutableBufferPointer { dst in
                        for y in 0..<h {
                            (dst.baseAddress! + ((ty + y) * rect.width + tx) * 3).update(from: src + y * w * 3, count: w * 3)
                        }
                    }
                    donePixels += w * h
                    progress(Double(donePixels) / Double(totalPixels))
                    tx += tileSize
                }
                ty += tileSize
            }
            results.append(image)
        }
        return results
    }

    // MARK: self-test

    /// Renders a small synthetic burst with both engines and compares them.
    public func selfTest() -> (passed: Bool, maxError: Float, detail: String) {
        var spec = Synthetic.Spec()
        spec.width = 192; spec.height = 128; spec.frames = 5
        let burst = Synthetic.makeBurst(spec)
        let pw = burst.mosaics[0].proxyWidth, ph = burst.mosaics[0].proxyHeight
        var frames = [MergeFrame]()
        for (k, m) in burst.mosaics.enumerated() {
            var flow = FlowField.zero(proxyWidth: pw, proxyHeight: ph)
            for i in 0..<flow.dx.count { flow.dx[i] = Float(i % 3) * 0.05; flow.dy[i] = -Float(i % 5) * 0.03 }
            var rob = [UInt8](repeating: 255, count: pw * ph)
            for i in stride(from: 0, to: rob.count, by: 7) { rob[i] = UInt8((i * 37) % 256) }
            frames.append(MergeFrame(mosaic: m, H: Mat3.scale(0.5, 0.5) * burst.truth[k] * Mat3.scale(2, 2),
                                     flow: k == 0 ? FlowField.zero(proxyWidth: pw, proxyHeight: ph) : flow,
                                     gain: k == 2 ? 1.05 : 1, robustness: rob, isReference: k == 0))
        }
        // one frame with a brightness correction, so that path is checked too
        var g = GainField.unit(proxyWidth: pw, proxyHeight: ph)
        for i in 0..<g.values.count { g.values[i] = 0.9 + 0.2 * Float(i % 7) / 6 }
        frames[3].localGain = g
        let precision = PrecisionMap(reference: burst.mosaics[0], parameters: .forSNR(16), noiseSigma: burst.mosaics[0].sqrtNoiseSigma())
        var settings = MergeSettings()
        settings.scale = 2
        // colour fringing big enough to move the red and blue windows, so that path is checked too
        settings.chromaticAberration = LateralCA(red: .init(tx: 0.12, ty: -0.07, a: 3e-3, b: 2e-3),
                                                 blue: .init(tx: -0.1, ty: 0.08, a: -4e-3, b: -1e-3),
                                                 cx: Double(spec.width) / 2, cy: Double(spec.height) / 2,
                                                 radius: (Double(spec.width * spec.width + spec.height * spec.height)).squareRoot() / 2)
        let rect = PixelRect(x: 40, y: 30, width: 200, height: 150)
        var defects = DefectMap(width: spec.width, height: spec.height)
        defects.set(100, 60); defects.set(101, 61)
        let cpu = CPUMerge.render(frames: frames, precision: precision, settings: settings, rect: rect, defects: defects)
        let gpu: RGBImage
        do {
            gpu = try render(frames: frames, precision: precision, settings: settings, rect: rect, defects: defects,
                             progress: { _ in }, cancelled: { false })
        } catch {
            finish()
            return (false, .infinity, "GPU render failed: \(error)")
        }
        finish()
        var maxErr: Float = 0, sum: Float = 0, outliers = 0
        for i in 0..<cpu.data.count {
            let e = abs(cpu.data[i] - gpu.data[i])
            maxErr = max(maxErr, e.isNaN ? .infinity : e)
            if !(e < 5e-3) { outliers += 1 }
            sum += e
        }
        let mean = sum / Float(cpu.data.count)
        // Float on the GPU, Double on the CPU: a sample position that lands right on a rounding
        // boundary can pick a neighbouring window in one engine and not the other. A handful of such
        // pixels is expected; a real mismatch is everywhere.
        let ok = maxErr.isFinite && outliers <= cpu.data.count / 1000 && mean < 2e-4
        return (ok, maxErr, String(format: "max %.2e, mean %.2e, %d off", maxErr, mean, outliers))
    }

    // MARK: kernel

    static let source = """
    #include <metal_stdlib>
    using namespace metal;

    struct Params {
        uint frameCount, mosaicWidth, mosaicHeight, proxyWidth, proxyHeight;
        uint flowGridWidth, flowGridHeight, flowTile;
        uint rectX, rectY, rectWidth, rectHeight;
        float scale, frameThreshold, referenceBoost;
        uint hasDefects;
        uint cfa0, cfa1, cfa2, cfa3;
        uint gainGridWidth, gainGridHeight;
        float gainCell;
        uint hasCA;
        float caCx, caCy, caRadius;
        float caRed[4];
        float caBlue[4];
    };

    struct FrameGPU {
        float h[9];
        float pt[4];
        float gain;
        uint isRef;
        uint mosaicOffset;
        uint robustOffset;
        uint flowOffset;
        uint gainOffset;
        uint pad1;
    };

    static float gainAt(device const float* g, constant Params& p, float2 P) {
        float gx = P.x / p.gainCell - 0.5f, gy = P.y / p.gainCell - 0.5f;
        float cx = clamp(gx, 0.0f, float(p.gainGridWidth - 1)), cy = clamp(gy, 0.0f, float(p.gainGridHeight - 1));
        int x0 = int(cx), y0 = int(cy);
        int x1 = min(x0 + 1, int(p.gainGridWidth) - 1), y1 = min(y0 + 1, int(p.gainGridHeight) - 1);
        float ax = cx - float(x0), ay = cy - float(y0);
        uint gw = p.gainGridWidth;
        float a = g[uint(y0) * gw + uint(x0)], b = g[uint(y0) * gw + uint(x1)];
        float c = g[uint(y1) * gw + uint(x0)], d = g[uint(y1) * gw + uint(x1)];
        return (a + (b - a) * ax) * (1.0f - ay) + (c + (d - c) * ax) * ay;
    }

    // where `channel`'s samples saw what green saw at raw (x, y): lateral chromatic aberration
    static float2 caOffset(constant Params& p, uint channel, float x, float y) {
        if (p.hasCA == 0u || channel == 1u) return float2(0.0f);
        float ux = x - p.caCx, uy = y - p.caCy;
        float r2 = (ux * ux + uy * uy) / (p.caRadius * p.caRadius);
        float tx, ty, s;
        if (channel == 0u) { tx = p.caRed[0]; ty = p.caRed[1]; s = p.caRed[2] + p.caRed[3] * r2; }
        else { tx = p.caBlue[0]; ty = p.caBlue[1]; s = p.caBlue[2] + p.caBlue[3] * r2; }
        return float2(tx + s * ux, ty + s * uy);
    }

    static float2 flowAt(device const float2* fl, constant Params& p, float2 P) {
        float gx = P.x / float(p.flowTile) - 0.5f, gy = P.y / float(p.flowTile) - 0.5f;
        float cx = clamp(gx, 0.0f, float(p.flowGridWidth - 1)), cy = clamp(gy, 0.0f, float(p.flowGridHeight - 1));
        int x0 = int(cx), y0 = int(cy);
        int x1 = min(x0 + 1, int(p.flowGridWidth) - 1), y1 = min(y0 + 1, int(p.flowGridHeight) - 1);
        float ax = cx - float(x0), ay = cy - float(y0);
        uint gw = p.flowGridWidth;
        float2 v00 = fl[uint(y0) * gw + uint(x0)], v10 = fl[uint(y0) * gw + uint(x1)];
        float2 v01 = fl[uint(y1) * gw + uint(x0)], v11 = fl[uint(y1) * gw + uint(x1)];
        return (v00 * (1.0f - ax) + v10 * ax) * (1.0f - ay) + (v01 * (1.0f - ax) + v11 * ax) * ay;
    }

    kernel void lenticularMerge(device const half* mosaics [[buffer(0)]],
                                device const uchar* robust [[buffer(1)]],
                                device const float2* flows [[buffer(2)]],
                                device const FrameGPU* frames [[buffer(3)]],
                                device const float* precision [[buffer(4)]],
                                device const uint* defects [[buffer(5)]],
                                constant Params& p [[buffer(6)]],
                                device float* out [[buffer(7)]],
                                device const float* gains [[buffer(8)]],
                                uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= p.rectWidth || gid.y >= p.rectHeight) return;
        float X = (float(gid.x + p.rectX) + 0.5f) / p.scale;
        float Y = (float(gid.y + p.rectY) + 0.5f) / p.scale;
        float2 P = float2(X * 0.5f, Y * 0.5f);
        // kernel shape and trust read bilinearly from the proxy grid (cell centres at i + 0.5)
        float gpx = clamp(P.x - 0.5f, 0.0f, float(p.proxyWidth - 1)), gpy = clamp(P.y - 0.5f, 0.0f, float(p.proxyHeight - 1));
        uint x0 = uint(gpx), y0 = uint(gpy);
        uint x1 = min(x0 + 1u, p.proxyWidth - 1u), y1 = min(y0 + 1u, p.proxyHeight - 1u);
        float bx = gpx - float(x0), by = gpy - float(y0);
        uint i00 = y0 * p.proxyWidth + x0, i10 = y0 * p.proxyWidth + x1, i01 = y1 * p.proxyWidth + x0, i11 = y1 * p.proxyWidth + x1;
        float w00 = (1.0f - bx) * (1.0f - by), w10 = bx * (1.0f - by), w01 = (1.0f - bx) * by, w11 = bx * by;
        uint plane = p.proxyWidth * p.proxyHeight;
        float pxx = precision[i00] * w00 + precision[i10] * w10 + precision[i01] * w01 + precision[i11] * w11;
        float pyy = precision[plane + i00] * w00 + precision[plane + i10] * w10 + precision[plane + i01] * w01 + precision[plane + i11] * w11;
        float pxy = precision[2 * plane + i00] * w00 + precision[2 * plane + i10] * w10 + precision[2 * plane + i01] * w01 + precision[2 * plane + i11] * w11;
        uint cfa[4] = { p.cfa0, p.cfa1, p.cfa2, p.cfa3 };
        float trust = 0.0f;
        for (uint k = 0; k < p.frameCount; k++) {
            uint o = frames[k].robustOffset;
            trust += (float(robust[o + i00]) * w00 + float(robust[o + i10]) * w10 + float(robust[o + i01]) * w01 + float(robust[o + i11]) * w11) / 255.0f;
        }
        float3 num = float3(0.0f), den = float3(0.0f);
        for (uint k = 0; k < p.frameCount; k++) {
            device const FrameGPU& f = frames[k];
            uint ro = f.robustOffset;
            float r = (float(robust[ro + i00]) * w00 + float(robust[ro + i10]) * w10 + float(robust[ro + i01]) * w01 + float(robust[ro + i11]) * w11) / 255.0f;
            float boost = 1.0f;
            if (f.isRef != 0 && trust < p.frameThreshold) {
                r = max(r, 0.5f);
                float deficit = min(1.0f, max(0.0f, 1.0f - trust / p.frameThreshold));
                boost = 1.0f + (p.referenceBoost - 1.0f) * deficit;
            }
            if (r < 0.004f) continue;
            float2 d = flowAt(flows + f.flowOffset, p, P);
            float ax = P.x + d.x, ay = P.y + d.y;
            float w = f.h[6] * ax + f.h[7] * ay + f.h[8];
            float qxf = (f.h[0] * ax + f.h[1] * ay + f.h[2]) / w;
            float qyf = (f.h[3] * ax + f.h[4] * ay + f.h[5]) / w;
            float fx = 2.0f * qxf, fy = 2.0f * qyf;
            if (fx < 0.0f || fy < 0.0f || fx >= float(p.mosaicWidth) || fy >= float(p.mosaicHeight)) continue;
            float gain = f.gain * gainAt(gains + f.gainOffset, p, P);
            float a = f.pt[0], b = f.pt[1], c = f.pt[2], dd = f.pt[3];
            float t11 = pxx * a + pxy * c, t12 = pxx * b + pxy * dd;
            float t21 = pxy * a + pyy * c, t22 = pxy * b + pyy * dd;
            float fxx = (a * t11 + c * t21) / boost;
            float fxy = (a * t12 + c * t22) / boost;
            float fyy = (b * t12 + dd * t22) / boost;
            int rad = boost > 2.0f ? 2 : 1;      // the widened fallback kernel needs a 5×5 neighbourhood
            for (uint channel = 0u; channel < 3u; channel++) {
                float2 off = caOffset(p, channel, fx, fy);
                float px = fx + off.x, py = fy + off.y;
                int cx = int(round(px - 0.5f)), cy = int(round(py - 0.5f));
                float n = 0.0f, dsum = 0.0f;
                for (int oy = -rad; oy <= rad; oy++) {
                    int iy = cy + oy;
                    if (iy < 0 || iy >= int(p.mosaicHeight)) continue;
                    float ddy = float(iy) + 0.5f - py;
                    for (int ox = -rad; ox <= rad; ox++) {
                        int ix = cx + ox;
                        if (ix < 0 || ix >= int(p.mosaicWidth)) continue;
                        if (cfa[(uint(iy) & 1u) * 2u + (uint(ix) & 1u)] != channel) continue;
                        uint pix = uint(iy) * p.mosaicWidth + uint(ix);
                        if (p.hasDefects != 0 && (defects[pix >> 5] & (1u << (pix & 31u))) != 0) continue;
                        float ddx = float(ix) + 0.5f - px;
                        float dist2 = max(0.0f, fxx * ddx * ddx + 2.0f * fxy * ddx * ddy + fyy * ddy * ddy);
                        float wt = r * exp(-0.5f * dist2);
                        if (wt < 1e-7f) continue;
                        n += wt * float(mosaics[f.mosaicOffset + pix]) * gain;
                        dsum += wt;
                    }
                }
                if (channel == 0u) { num.x += n; den.x += dsum; }
                else if (channel == 1u) { num.y += n; den.y += dsum; }
                else { num.z += n; den.z += dsum; }
            }
        }
        uint o = (gid.y * p.rectWidth + gid.x) * 3u;
        out[o] = den.x > 1e-9f ? num.x / den.x : 0.0f;
        out[o + 1] = den.y > 1e-9f ? num.y / den.y : 0.0f;
        out[o + 2] = den.z > 1e-9f ? num.z / den.z : 0.0f;
    }
    """
}
