import CLenticularCUDA
import Foundation
import LenticularCore

public struct CUDAError: Error, CustomStringConvertible, Sendable {
    public var description: String
    public init(_ d: String) { description = d }
}

public struct CUDADevice: Sendable {
    public var ordinal: Int
    public var name: String
    public var major: Int
    public var minor: Int
    public var multiprocessors: Int
    public var totalMemory: Int
    public var arch: Int { major * 10 + minor }
}

/// Is there an NVIDIA GPU here, and which one should merge?
public struct CUDAProbe: Sendable {
    public var driverPresent = false
    public var driverVersion: String?
    public var device: CUDADevice?
    public var message = ""

    public static func run() -> CUDAProbe {
        var p = CUDAProbe()
        var err = [CChar](repeating: 0, count: 512)
        let rc = lc_driver_load(&err, err.count)
        guard rc == 0 else {
            p.driverPresent = rc != -1
            p.message = String(cString: err)
            return p
        }
        p.driverPresent = true
        let v = Int(lc_driver_version())
        if v > 0 { p.driverVersion = "\(v / 1000).\((v % 1000) / 10)" }
        let n = Int(lc_device_count())
        guard n > 0 else {
            p.message = "The NVIDIA driver is loaded but no GPU is visible (check NVIDIA_VISIBLE_DEVICES)."
            return p
        }
        var devices = [CUDADevice]()
        for i in 0..<n {
            var d = lc_device()
            guard lc_device_get(Int32(i), &d) == 0 else { continue }
            let name = withUnsafeBytes(of: d.name) { raw -> String in
                let bytes = raw.bindMemory(to: UInt8.self)
                let end = bytes.firstIndex(of: 0) ?? bytes.count
                return String(decoding: bytes[0..<end], as: UTF8.self)
            }
            devices.append(CUDADevice(ordinal: i, name: name.isEmpty ? "NVIDIA GPU" : name, major: Int(d.major), minor: Int(d.minor),
                                      multiprocessors: Int(d.multiprocessors), totalMemory: Int(d.total_memory)))
        }
        if let pick = ProcessInfo.processInfo.environment["LENTICULAR_CUDA_DEVICE"].flatMap(Int.init),
           let d = devices.first(where: { $0.ordinal == pick }) {
            p.device = d
        } else {
            p.device = devices.max { $0.totalMemory < $1.totalMemory }
        }
        if p.device == nil { p.message = "No usable NVIDIA GPU was found." }
        else if let d = p.device, d.major < 5 { p.device = nil; p.message = "\(d.name) is too old for CUDA 12 (compute capability \(d.major).\(d.minor))." }
        return p
    }
}

/// Whether NVRTC is installed and compiles the kernel (no GPU needed).
public enum CUDACompileCheck {
    public static func run(arch: Int) -> (ok: Bool, message: String) {
        var err = [CChar](repeating: 0, count: 512)
        guard lc_nvrtc_load(&err, err.count) == 0 else { return (false, String(cString: err)) }
        var major: Int32 = 0, minor: Int32 = 0
        _ = lc_nvrtc_version(&major, &minor)
        var out: UnsafeMutableRawPointer?
        var size = 0
        var log = [CChar](repeating: 0, count: 16384)
        let rc = CUDAKernel.source.withCString { lc_compile($0, Int32(arch), 1, &out, &size, &log, log.count) }
        if let o = out { lc_free(o) }
        guard rc == 0 else { return (false, "NVRTC \(major).\(minor) failed for sm_\(arch): \(String(cString: log))") }
        return (true, "NVRTC \(major).\(minor) compiled the merge kernel for sm_\(arch) (\(size) bytes)")
    }
}

/// Where the kernel runs: the GPU, or (in tests) the same source compiled for the CPU.
public protocol MergeBackend: AnyObject {
    /// Bytes that can still be allocated.
    func freeMemory() -> Int
    func alloc(_ bytes: Int) throws -> UInt64
    func release(_ ptr: UInt64)
    func upload(_ dst: UInt64, _ src: UnsafeRawPointer, _ bytes: Int) throws
    func download(_ dst: UnsafeMutableRawPointer, _ src: UInt64, _ bytes: Int) throws
    func launch(width: Int, height: Int, params: inout lc_params, mosaics: UInt64, robust: UInt64, flows: UInt64, frames: UInt64,
                precision: UInt64, defects: UInt64, out: UInt64, gains: UInt64) throws
}

/// The NVIDIA GPU through the driver API.
final class DriverBackend: MergeBackend {
    let context: OpaquePointer

    init(context: OpaquePointer) { self.context = context }
    deinit { lc_context_destroy(context) }

    private func check(_ rc: Int32, _ what: String) throws {
        if rc != 0 { throw CUDAError("\(what): \(String(cString: lc_error(rc)))") }
    }
    func freeMemory() -> Int {
        var free = 0, total = 0
        return lc_mem_info(context, &free, &total) == 0 ? free : 0
    }
    func alloc(_ bytes: Int) throws -> UInt64 {
        var p: UInt64 = 0
        try check(lc_alloc(context, max(16, bytes), &p), "GPU memory (\(bytes / 1_048_576) MB)")
        return p
    }
    func release(_ ptr: UInt64) { _ = lc_dealloc(context, ptr) }
    func upload(_ dst: UInt64, _ src: UnsafeRawPointer, _ bytes: Int) throws {
        try check(lc_upload(context, dst, src, bytes), "upload")
    }
    func download(_ dst: UnsafeMutableRawPointer, _ src: UInt64, _ bytes: Int) throws {
        try check(lc_download(context, dst, src, bytes), "download")
    }
    func launch(width: Int, height: Int, params: inout lc_params, mosaics: UInt64, robust: UInt64, flows: UInt64, frames: UInt64,
                precision: UInt64, defects: UInt64, out: UInt64, gains: UInt64) throws {
        try check(lc_launch_merge(context, UInt32(width), UInt32(height), &params, mosaics, robust, flows, frames, precision, defects, out, gains),
                  "merge kernel")
    }
}

/// Kernel-regression merge on an NVIDIA GPU: the CPU merge, pixel for pixel (checked by `selfTest`).
///
/// Memory: the per-pixel maps (trust, flow, kernel shape) are uploaded whole; the frames' pixels go
/// up in horizontal bands holding only the rows each frame needs for that part of the output, so a
/// 4 GB card merges bursts much bigger than its memory.
public final class CUDAMergeEngine: MergeEngine {
    public let deviceName: String
    public let compilerVersion: String
    let backend: MergeBackend
    /// Tests: pretend the GPU has this much free memory (forces several bands).
    public var memoryBudgetOverride: Int?
    /// Output pixels per kernel launch (short launches keep a display attached to the GPU responsive).
    public var tileSize = 1024

    public var name: String { "GPU (\(deviceName))" }

    /// Compiles (or loads the cached) kernel for `device` and opens a context on it.
    public init(device: CUDADevice, cacheDirectory: URL?) throws {
        var err = [CChar](repeating: 0, count: 1024)
        guard lc_nvrtc_load(&err, err.count) == 0 else { throw CUDAError(String(cString: err)) }
        var major: Int32 = 0, minor: Int32 = 0
        _ = lc_nvrtc_version(&major, &minor)
        let version = "\(major).\(minor)"
        var archList = [Int32](repeating: 0, count: 64)
        let count = Int(lc_nvrtc_archs(&archList, Int32(archList.count)))
        let supported = archList.prefix(count).map(Int.init)
        // machine code for this GPU when the compiler knows it; PTX for the newest one it knows otherwise
        var plans: [(arch: Int, cubin: Bool)] = []
        if supported.isEmpty || supported.contains(device.arch) { plans.append((device.arch, true)) }
        if let lower = supported.filter({ $0 <= device.arch }).max() { plans.append((lower, false)) }
        if plans.isEmpty { throw CUDAError("NVRTC \(version) can't compile for compute capability \(device.major).\(device.minor).") }

        var lastError = ""
        var context: OpaquePointer?
        for plan in plans {
            let key = Self.hash("\(CUDAKernel.source)|\(plan.arch)|\(plan.cubin)|\(version)")
            let cached = cacheDirectory?.appendingPathComponent("merge-\(key).\(plan.cubin ? "cubin" : "ptx")")
            var image: Data? = cached.flatMap { try? Data(contentsOf: $0) }
            if image == nil {
                var out: UnsafeMutableRawPointer?
                var size = 0
                var log = [CChar](repeating: 0, count: 16384)
                let rc = CUDAKernel.source.withCString { lc_compile($0, Int32(plan.arch), plan.cubin ? 1 : 0, &out, &size, &log, log.count) }
                guard rc == 0, let o = out, size > 0 else {
                    lastError = "compiling for \(plan.cubin ? "sm" : "compute")_\(plan.arch) failed: \(String(cString: log).trimmingCharacters(in: .whitespacesAndNewlines))"
                    continue
                }
                var bytes = Data(bytes: o, count: size)
                lc_free(o)
                if !plan.cubin, bytes.last != 0 { bytes.append(0) }       // PTX is text the driver reads to its NUL
                image = bytes
                if let c = cached {
                    try? FileManager.default.createDirectory(at: c.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try? bytes.write(to: c, options: .atomic)
                }
            }
            guard let img = image else { continue }
            var ctx: OpaquePointer?
            let rc = img.withUnsafeBytes { raw in
                lc_context_create(Int32(device.ordinal), raw.baseAddress, CUDAKernel.name, &ctx, &err, err.count)
            }
            if rc == 0, let c = ctx { context = c; break }
            lastError = String(cString: err)
            if let c = cached { try? FileManager.default.removeItem(at: c) }    // stale cache: compile afresh next time
        }
        guard let ctx = context else { throw CUDAError(lastError.isEmpty ? "the kernel would not load" : lastError) }
        backend = DriverBackend(context: ctx)
        deviceName = device.name
        compilerVersion = version
    }

    /// Any backend (tests use the kernel compiled for the CPU).
    public init(backend: MergeBackend, name: String) {
        self.backend = backend
        deviceName = name
        compilerVersion = "host"
    }

    /// FNV-1a, 64 bits: names cache files.
    static func hash(_ s: String) -> String {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in s.utf8 { h = (h ^ UInt64(b)) &* 0x0000_0100_0000_01b3 }
        return String(h, radix: 16)
    }

    public func finish() {}

    public func render(frames: [MergeFrame], precision: PrecisionMap, settings: MergeSettings, rect: PixelRect,
                       defects: DefectMap?, progress: @escaping (Double) -> Void, cancelled: @escaping () -> Bool) throws -> RGBImage {
        try renderPatches(frames: frames, precision: precision, settings: settings, rects: [rect], defects: defects,
                          progress: progress, cancelled: cancelled)[0]
    }

    public func renderPatches(frames: [MergeFrame], precision: PrecisionMap, settings: MergeSettings, rects: [PixelRect],
                              defects: DefectMap?, progress: @escaping (Double) -> Void,
                              cancelled: @escaping () -> Bool) throws -> [RGBImage] {
        guard let refIndex = frames.firstIndex(where: { $0.isReference }) else {
            return rects.map { RGBImage(width: $0.width, height: $0.height) }
        }
        let ref = frames[refIndex].mosaic
        let mw = ref.width, mh = ref.height, pw = ref.proxyWidth, ph = ref.proxyHeight
        let flow0 = frames[refIndex].flow
        for f in frames where f.mosaic.width != mw || f.mosaic.height != mh || f.flow.gridWidth != flow0.gridWidth
            || f.flow.gridHeight != flow0.gridHeight || f.flow.tileSize != flow0.tileSize || f.robustness.count != pw * ph {
            throw CUDAError("frames differ in size")
        }
        guard precision.width == pw, precision.height == ph else { throw CUDAError("kernel map size") }

        var allocations = [UInt64]()
        defer { for a in allocations { backend.release(a) } }
        func upload<T>(_ array: [T], _ what: String) throws -> UInt64 {
            let bytes = array.count * MemoryLayout<T>.stride
            let p = try backend.alloc(max(16, bytes))
            allocations.append(p)
            if bytes > 0 { try array.withUnsafeBytes { try backend.upload(p, $0.baseAddress!, bytes) } }
            return p
        }

        // the per-pixel maps, whole
        var robust = [UInt8]()
        robust.reserveCapacity(frames.count * pw * ph)
        for f in frames { robust += f.robustness }
        let robustPtr = try upload(robust, "trust")
        robust = []
        let cells = flow0.dx.count
        var flows = [Float](repeating: 0, count: frames.count * cells * 2)
        for (k, f) in frames.enumerated() {
            let base = k * cells * 2
            for i in 0..<cells { flows[base + 2 * i] = f.flow.dx[i]; flows[base + 2 * i + 1] = f.flow.dy[i] }
        }
        let flowPtr = try upload(flows, "flow")
        flows = []
        let unitGain = GainField.unit(proxyWidth: pw, proxyHeight: ph)
        var gainValues = [Float]()
        gainValues.reserveCapacity(frames.count * unitGain.values.count)
        for f in frames {
            if let g = f.localGain, g.gridWidth == unitGain.gridWidth, g.gridHeight == unitGain.gridHeight, g.cell == unitGain.cell {
                gainValues += g.values
            } else {
                if f.localGain != nil { throw CUDAError("brightness grids differ in size") }
                gainValues += unitGain.values
            }
        }
        let gainPtr = try upload(gainValues, "brightness")
        let precPtr = try upload(precision.xx + precision.yy + precision.xy, "precision")
        var defectWords: [UInt32] = [0]
        let hasDefects = (defects?.count ?? 0) > 0
        if let d = defects, hasDefects {
            guard d.width == mw, d.height == mh else { throw CUDAError("defect map size") }
            defectWords = d.bits.flatMap { [UInt32(truncatingIfNeeded: $0), UInt32(truncatingIfNeeded: $0 >> 32)] }
        }
        let defectPtr = try upload(defectWords, "defects")
        defectWords = []

        var records = [lc_frame]()
        for (i, f) in frames.enumerated() {
            let t = f.precisionTransform(proxyWidth: pw, proxyHeight: ph)
            var r = lc_frame()
            let h = f.H.m.map { Float($0) }
            r.h = (h[0], h[1], h[2], h[3], h[4], h[5], h[6], h[7], h[8])
            r.pt = (t.0, t.1, t.2, t.3)
            r.gain = f.gain
            r.isRef = f.isReference ? 1 : 0
            r.robustOffset = UInt32(i * pw * ph)
            r.flowOffset = UInt32(i * cells)
            r.gainOffset = UInt32(i * unitGain.values.count)
            records.append(r)
        }
        let recordPtr = try backend.alloc(records.count * MemoryLayout<lc_frame>.stride)
        allocations.append(recordPtr)

        var params = lc_params()
        params.frameCount = UInt32(frames.count)
        params.mosaicWidth = UInt32(mw); params.mosaicHeight = UInt32(mh)
        params.proxyWidth = UInt32(pw); params.proxyHeight = UInt32(ph)
        params.flowGridWidth = UInt32(flow0.gridWidth); params.flowGridHeight = UInt32(flow0.gridHeight)
        params.flowTile = UInt32(flow0.tileSize)
        params.scale = Float(settings.scale)
        params.frameThreshold = settings.frameThreshold
        params.referenceBoost = settings.referenceBoost
        params.hasDefects = hasDefects ? 1 : 0
        let cfa = ref.cfa.colors.map { UInt32($0) }
        params.cfa = (cfa[0], cfa[1], cfa[2], cfa[3])
        params.gainGridWidth = UInt32(unitGain.gridWidth); params.gainGridHeight = UInt32(unitGain.gridHeight)
        params.gainCell = unitGain.cell
        var caShift = 0.0
        if let ca = settings.chromaticAberration {
            params.hasCA = 1
            params.caCx = Float(ca.cx); params.caCy = Float(ca.cy); params.caRadius = Float(ca.radius)
            params.caRed = (Float(ca.red.tx), Float(ca.red.ty), Float(ca.red.a), Float(ca.red.b))
            params.caBlue = (Float(ca.blue.tx), Float(ca.blue.ty), Float(ca.blue.a), Float(ca.blue.b))
            caShift = max(ca.maxShift.red, ca.maxShift.blue)
        }

        let tile = max(64, tileSize)
        let outPtr = try backend.alloc(tile * tile * 3 * MemoryLayout<Float>.stride)
        allocations.append(outPtr)
        var tileBuffer = [Float](repeating: 0, count: tile * tile * 3)

        // rows of each frame a band of output needs (homography + residual flow + kernel reach + CA)
        let flowReach = frames.map { $0.flow.maxMagnitude }
        let margin = 4 + Int(caShift.rounded(.up))
        func rows(_ rect: PixelRect, y0: Int, y1: Int) -> [(Int, Int)] {
            let s = settings.scale
            let X0 = Double(rect.x) / s / 2, X1 = Double(rect.x + rect.width) / s / 2
            let Y0 = Double(y0) / s / 2, Y1 = Double(y1) / s / 2
            return frames.enumerated().map { k, f in
                let e = flowReach[k] + 1
                var lo = Double.infinity, hi = -Double.infinity
                for (px, py) in [(X0 - e, Y0 - e), (X1 + e, Y0 - e), (X0 - e, Y1 + e), (X1 + e, Y1 + e),
                                 ((X0 + X1) / 2, Y0 - e), ((X0 + X1) / 2, Y1 + e), (X0 - e, (Y0 + Y1) / 2), (X1 + e, (Y0 + Y1) / 2)] {
                    let q = f.H.apply(Vec2(px, py))
                    guard q.y.isFinite else { lo = 0; hi = Double(mh); break }
                    lo = min(lo, 2 * q.y); hi = max(hi, 2 * q.y)
                }
                let r0 = max(0, min(mh, Int(lo.rounded(.down)) - margin))
                let r1 = max(r0, min(mh, Int(hi.rounded(.up)) + margin))
                return (r0, r1)
            }
        }

        let totalPixels = max(1, rects.reduce(0) { $0 + $1.width * $1.height })
        var donePixels = 0
        var results = [RGBImage]()
        var mosaicPtr: UInt64 = 0
        var mosaicCapacity = 0
        for rect in rects {
            var image = RGBImage(width: rect.width, height: rect.height)
            guard rect.width > 0, rect.height > 0 else { results.append(image); continue }
            // bands: as tall as the free memory allows
            let reserve = 128 * 1_048_576
            let budget = memoryBudgetOverride ?? max(0, backend.freeMemory() + mosaicCapacity - reserve)
            func bytes(_ r: [(Int, Int)]) -> Int { r.reduce(0) { $0 + ($1.1 - $1.0) * mw * 2 } }
            func plan(_ bandHeight: Int) -> [(y0: Int, y1: Int, rows: [(Int, Int)])] {
                var bands = [(y0: Int, y1: Int, rows: [(Int, Int)])]()
                var y = 0
                while y < rect.height {
                    let h = min(bandHeight, rect.height - y)
                    bands.append((y, y + h, rows(rect, y0: rect.y + y, y1: rect.y + y + h)))
                    y += h
                }
                return bands
            }
            var bandHeight = rect.height
            var bands = plan(bandHeight)
            var need = bands.map { bytes($0.rows) }.max() ?? 0
            while need > budget, bandHeight > 8 {
                bandHeight = (bandHeight + 1) / 2
                bands = plan(bandHeight)
                need = bands.map { bytes($0.rows) }.max() ?? 0
            }
            if need > budget { throw CUDAError("not enough GPU memory for this burst") }
            if need > mosaicCapacity {
                if mosaicPtr != 0 { backend.release(mosaicPtr); allocations.removeAll { $0 == mosaicPtr } }
                mosaicPtr = try backend.alloc(max(16, need))
                allocations.append(mosaicPtr)
                mosaicCapacity = need
            }
            for band in bands {
                if cancelled() { throw StackError.cancelled }
                // this band's rows of every frame, one after another
                var offset = 0
                for (k, f) in frames.enumerated() {
                    let (r0, r1) = band.rows[k]
                    let count = (r1 - r0) * mw
                    if count > 0 {
                        try f.mosaic.data.withUnsafeBytes { raw in
                            try backend.upload(mosaicPtr + UInt64(offset * 2), raw.baseAddress! + r0 * mw * 2, count * 2)
                        }
                    }
                    let base = Int64(offset) - Int64(r0) * Int64(mw)
                    let bits = UInt64(bitPattern: base)
                    records[k].mosaicLo = UInt32(truncatingIfNeeded: bits)
                    records[k].mosaicHi = UInt32(truncatingIfNeeded: bits >> 32)
                    records[k].rowMin = UInt32(r0)
                    records[k].rowMax = UInt32(r1)
                    offset += count
                }
                try records.withUnsafeBytes { try backend.upload(recordPtr, $0.baseAddress!, $0.count) }
                var ty = band.y0
                while ty < band.y1 {
                    let h = min(tile, band.y1 - ty)
                    var tx = 0
                    while tx < rect.width {
                        if cancelled() { throw StackError.cancelled }
                        let w = min(tile, rect.width - tx)
                        params.rectX = UInt32(rect.x + tx); params.rectY = UInt32(rect.y + ty)
                        params.rectWidth = UInt32(w); params.rectHeight = UInt32(h)
                        try backend.launch(width: w, height: h, params: &params, mosaics: mosaicPtr, robust: robustPtr, flows: flowPtr,
                                           frames: recordPtr, precision: precPtr, defects: defectPtr, out: outPtr, gains: gainPtr)
                        try tileBuffer.withUnsafeMutableBytes { try backend.download($0.baseAddress!, outPtr, w * h * 3 * 4) }
                        image.data.withUnsafeMutableBufferPointer { dst in
                            tileBuffer.withUnsafeBufferPointer { src in
                                for row in 0..<h {
                                    (dst.baseAddress! + ((ty + row) * rect.width + tx) * 3).update(from: src.baseAddress! + row * w * 3, count: w * 3)
                                }
                            }
                        }
                        donePixels += w * h
                        progress(Double(donePixels) / Double(totalPixels))
                        tx += tile
                    }
                    ty += tile
                }
            }
            results.append(image)
        }
        return results
    }

    // MARK: self-test

    public struct SelfTestResult: Sendable {
        public var passed: Bool
        public var maxError: Float
        public var detail: String
        public var gpuSeconds: Double
        public var cpuSeconds: Double
    }

    /// Renders a small synthetic burst on the GPU and the CPU and compares them, once in one piece
    /// and once in narrow bands (the path big bursts take).
    public func selfTest() -> SelfTestResult {
        let (frames, precision, settings, rect, defects) = Self.testScene()
        let t0 = Date()
        let cpu = CPUMerge.render(frames: frames, precision: precision, settings: settings, rect: rect, defects: defects)
        let cpuTime = Date().timeIntervalSince(t0)
        var worst = SelfTestResult(passed: true, maxError: 0, detail: "", gpuSeconds: 0, cpuSeconds: cpuTime)
        let savedBudget = memoryBudgetOverride, savedTile = tileSize
        defer { memoryBudgetOverride = savedBudget; tileSize = savedTile }
        for banded in [false, true] {
            if banded {
                // a budget of ~30 frame rows, and small tiles: several bands and tiles per band
                memoryBudgetOverride = 30 * frames[0].mosaic.width * 2 * frames.count
                tileSize = 64
            }
            let t1 = Date()
            let gpu: RGBImage
            do {
                gpu = try render(frames: frames, precision: precision, settings: settings, rect: rect, defects: defects,
                                 progress: { _ in }, cancelled: { false })
            } catch {
                return SelfTestResult(passed: false, maxError: .infinity, detail: "GPU render failed: \(error)", gpuSeconds: 0, cpuSeconds: cpuTime)
            }
            if !banded { worst.gpuSeconds = Date().timeIntervalSince(t1) }
            let c = Self.compare(cpu, gpu)
            if !c.passed || c.maxError > worst.maxError || worst.detail.isEmpty {
                worst.passed = worst.passed && c.passed
                worst.maxError = max(worst.maxError, c.maxError)
                worst.detail = c.detail + (banded ? " in bands" : "")
            }
        }
        return worst
    }

    /// CPU and GPU agree when only a handful of pixels differ (a sample landing exactly on a rounding
    /// boundary can pick a neighbouring window in Float but not in Double).
    public static func compare(_ cpu: RGBImage, _ gpu: RGBImage) -> (passed: Bool, maxError: Float, detail: String) {
        guard cpu.data.count == gpu.data.count, !cpu.data.isEmpty else { return (false, .infinity, "size mismatch") }
        var maxErr: Float = 0, sum: Float = 0, outliers = 0
        for i in 0..<cpu.data.count {
            let e = abs(cpu.data[i] - gpu.data[i])
            maxErr = max(maxErr, e.isNaN ? .infinity : e)
            if !(e < 5e-3) { outliers += 1 }
            sum += e.isFinite ? e : 1
        }
        let mean = sum / Float(cpu.data.count)
        let ok = maxErr.isFinite && outliers <= cpu.data.count / 1000 && mean < 2e-4
        return (ok, maxErr, String(format: "max %.2e, mean %.2e, %d off", maxErr, mean, outliers))
    }

    /// The Metal engine's test scene: sub-pixel motion, residual flow, uneven trust, a gain, a
    /// brightness grid, lateral CA and two hot pixels.
    public static func testScene(width: Int = 192, height: Int = 128, frameCount: Int = 5)
        -> ([MergeFrame], PrecisionMap, MergeSettings, PixelRect, DefectMap) {
        var spec = Synthetic.Spec()
        spec.width = width; spec.height = height; spec.frames = frameCount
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
        var g = GainField.unit(proxyWidth: pw, proxyHeight: ph)
        for i in 0..<g.values.count { g.values[i] = 0.9 + 0.2 * Float(i % 7) / 6 }
        if frames.count > 3 { frames[3].localGain = g }
        let precision = PrecisionMap(reference: burst.mosaics[0], parameters: .forSNR(16), noiseSigma: burst.mosaics[0].sqrtNoiseSigma())
        var settings = MergeSettings()
        settings.scale = 2
        settings.chromaticAberration = LateralCA(red: .init(tx: 0.12, ty: -0.07, a: 3e-3, b: 2e-3),
                                                 blue: .init(tx: -0.1, ty: 0.08, a: -4e-3, b: -1e-3),
                                                 cx: Double(width) / 2, cy: Double(height) / 2,
                                                 radius: (Double(width * width + height * height)).squareRoot() / 2)
        let rect = PixelRect(x: 40, y: 30, width: min(200, 2 * width - 40), height: min(150, 2 * height - 30))
        var defects = DefectMap(width: width, height: height)
        defects.set(min(100, width - 1), min(60, height - 1)); defects.set(min(101, width - 1), min(61, height - 1))
        return (frames, precision, settings, rect, defects)
    }
}

/// The GPU with the CPU behind it: if a GPU render fails, the same render runs on the CPU instead of
/// failing the merge.
public final class GPUFallbackEngine: MergeEngine {
    let primary: MergeEngine
    let fallback = CPUMergeEngine()
    let onFallback: (String) -> Void
    private(set) var usedFallback = false

    public init(primary: MergeEngine, onFallback: @escaping (String) -> Void = { _ in }) {
        self.primary = primary
        self.onFallback = onFallback
    }

    public var name: String { usedFallback ? "\(fallback.name), after a GPU error" : primary.name }

    public func render(frames: [MergeFrame], precision: PrecisionMap, settings: MergeSettings, rect: PixelRect, defects: DefectMap?,
                       progress: @escaping (Double) -> Void, cancelled: @escaping () -> Bool) throws -> RGBImage {
        if !usedFallback {
            do {
                return try primary.render(frames: frames, precision: precision, settings: settings, rect: rect, defects: defects,
                                          progress: progress, cancelled: cancelled)
            } catch let e as StackError where e == .cancelled {
                throw e
            } catch {
                usedFallback = true
                primary.finish()
                onFallback(String(describing: error))
            }
        }
        return try fallback.render(frames: frames, precision: precision, settings: settings, rect: rect, defects: defects,
                                   progress: progress, cancelled: cancelled)
    }

    public func renderPatches(frames: [MergeFrame], precision: PrecisionMap, settings: MergeSettings, rects: [PixelRect], defects: DefectMap?,
                              progress: @escaping (Double) -> Void, cancelled: @escaping () -> Bool) throws -> [RGBImage] {
        if !usedFallback {
            do {
                return try primary.renderPatches(frames: frames, precision: precision, settings: settings, rects: rects, defects: defects,
                                                 progress: progress, cancelled: cancelled)
            } catch let e as StackError where e == .cancelled {
                throw e
            } catch {
                usedFallback = true
                primary.finish()
                onFallback(String(describing: error))
            }
        }
        return try fallback.renderPatches(frames: frames, precision: precision, settings: settings, rects: rects, defects: defects,
                                          progress: progress, cancelled: cancelled)
    }

    public func finish() { primary.finish() }
}
