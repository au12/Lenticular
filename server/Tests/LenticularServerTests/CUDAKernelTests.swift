import CLenticularCUDA
import Foundation
import LenticularCore
@testable import LenticularCUDA
import XCTest

/// The CUDA merge without a GPU: the kernel source compiled as C++ for the CPU, driven by the real
/// engine (band planning, uploads, records, tiling), checked against CPUMerge.
final class CUDAKernelTests: XCTestCase {
    typealias HostKernel = @convention(c) (UInt32, UInt32, UnsafeRawPointer, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64, UInt64) -> Void

    /// Host memory standing in for the GPU's.
    final class HostBackend: MergeBackend {
        let kernel: HostKernel
        var blocks: [UInt64: Int] = [:]
        var peak = 0, live = 0, launches = 0
        init(kernel: HostKernel) { self.kernel = kernel }
        deinit { for p in blocks.keys { free(UnsafeMutableRawPointer(bitPattern: UInt(p))) } }
        func freeMemory() -> Int { 1 << 40 }
        func alloc(_ bytes: Int) throws -> UInt64 {
            var p: UnsafeMutableRawPointer?
            guard posix_memalign(&p, 256, max(16, bytes)) == 0, let q = p else { throw CUDAError("host alloc") }
            memset(q, 0xA5, max(16, bytes))        // garbage, like fresh GPU memory
            let k = UInt64(UInt(bitPattern: q))
            blocks[k] = bytes
            live += bytes; peak = max(peak, live)
            return k
        }
        func release(_ ptr: UInt64) {
            guard let n = blocks.removeValue(forKey: ptr) else { return }
            live -= n
            free(UnsafeMutableRawPointer(bitPattern: UInt(ptr)))
        }
        func upload(_ dst: UInt64, _ src: UnsafeRawPointer, _ bytes: Int) throws {
            memcpy(UnsafeMutableRawPointer(bitPattern: UInt(dst))!, src, bytes)
        }
        func download(_ dst: UnsafeMutableRawPointer, _ src: UInt64, _ bytes: Int) throws {
            memcpy(dst, UnsafeRawPointer(bitPattern: UInt(src))!, bytes)
        }
        func launch(width: Int, height: Int, params: inout lc_params, mosaics: UInt64, robust: UInt64, flows: UInt64, frames: UInt64,
                    precision: UInt64, defects: UInt64, out: UInt64, gains: UInt64) throws {
            launches += 1
            withUnsafePointer(to: &params) { p in
                kernel(UInt32(width), UInt32(height), UnsafeRawPointer(p), mosaics, robust, flows, frames, precision, defects, out, gains)
            }
        }
    }

    static var compiled: HostKernel?
    static var compileError: String?

    /// Compiles the kernel source with the host C++ compiler once.
    func hostKernel() throws -> HostKernel {
        if let k = Self.compiled { return k }
        if let e = Self.compileError { throw XCTSkip(e) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lenticular-kernel-\(getpid())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let src = dir.appendingPathComponent("kernel.cpp"), lib = dir.appendingPathComponent("libkernel.so")
        try (CUDAKernel.hostPrelude + "\n" + CUDAKernel.source + "\n" + CUDAKernel.hostDriver).write(to: src, atomically: true, encoding: .utf8)
        let compilers = ["clang++", "g++", "c++"]
        let path = (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin") + ":/usr/bin"
        guard let cxx = compilers.lazy.compactMap({ c in path.split(separator: ":").map { "\($0)/\(c)" }.first { FileManager.default.isExecutableFile(atPath: $0) } }).first else {
            Self.compileError = "no C++ compiler"
            throw XCTSkip("no C++ compiler")
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: cxx)
        // -ffp-contract=off: no fused multiply-adds, like --fmad=false on the GPU
        p.arguments = ["-O2", "-std=c++17", "-shared", "-fPIC", "-ffp-contract=off", "-Wall", "-Werror", "-Wno-unused-function", "-o", lib.path, src.path]
        let err = Pipe()
        p.standardError = err
        try p.run()
        p.waitUntilExit()
        let log = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        guard p.terminationStatus == 0 else { XCTFail("kernel didn't compile as C++:\n\(log)"); throw CUDAError(log) }
        guard let h = dlopen(lib.path, RTLD_NOW), let sym = dlsym(h, "lenticular_merge_host") else { throw CUDAError("dlopen failed") }
        let k = unsafeBitCast(sym, to: HostKernel.self)
        Self.compiled = k
        return k
    }

    func testSelfTestPassesOnHostKernel() throws {
        let engine = CUDAMergeEngine(backend: HostBackend(kernel: try hostKernel()), name: "host")
        let r = engine.selfTest()
        XCTAssertTrue(r.passed, r.detail)
    }

    func testBigShiftsRotationAndBands() throws {
        let backend = HostBackend(kernel: try hostKernel())
        let engine = CUDAMergeEngine(backend: backend, name: "host")
        var (frames, precision, settings, _, defects) = CUDAMergeEngine.testScene(width: 256, height: 160, frameCount: 6)
        // a rotated, shifted frame and a stronger flow, so the bands' row ranges matter
        let c = Vec2(64, 40)
        frames[4].H = Mat3.similarity(angle: 0.02, translation: Vec2(1.3, -2.1), center: c)
        for i in 0..<frames[5].flow.dx.count { frames[5].flow.dx[i] = 1.5 * sin(Float(i)); frames[5].flow.dy[i] = -1.2 * cos(Float(i) * 0.7) }
        for scale in [1.5, 2.0] {
            settings.scale = scale
            let rect = PixelRect(x: 3, y: 5, width: Int(256 * scale) - 9, height: Int(160 * scale) - 12)
            let cpu = CPUMerge.render(frames: frames, precision: precision, settings: settings, rect: rect, defects: defects)
            for budget in [nil, 48 * 256 * 2 * frames.count] {
                engine.memoryBudgetOverride = budget
                engine.tileSize = budget == nil ? 1024 : 96
                let gpu = try engine.render(frames: frames, precision: precision, settings: settings, rect: rect, defects: defects,
                                            progress: { _ in }, cancelled: { false })
                let c = CUDAMergeEngine.compare(cpu, gpu)
                XCTAssertTrue(c.passed, "scale \(scale), budget \(budget.map(String.init) ?? "all"): \(c.detail)")
            }
        }
        XCTAssertEqual(backend.live, 0, "every GPU allocation is released")
    }

    func testPatchesMatchSeparateRenders() throws {
        let engine = CUDAMergeEngine(backend: HostBackend(kernel: try hostKernel()), name: "host")
        let (frames, precision, settings, _, defects) = CUDAMergeEngine.testScene()
        let rects = [PixelRect(x: 0, y: 0, width: 40, height: 30), PixelRect(x: 200, y: 100, width: 64, height: 48), PixelRect(x: 380, y: 250, width: 4, height: 6)]
        let patches = try engine.renderPatches(frames: frames, precision: precision, settings: settings, rects: rects, defects: defects,
                                               progress: { _ in }, cancelled: { false })
        for (r, p) in zip(rects, patches) {
            let cpu = CPUMerge.render(frames: frames, precision: precision, settings: settings, rect: r, defects: defects)
            XCTAssertTrue(CUDAMergeEngine.compare(cpu, p).passed, "\(r)")
        }
    }

    func testCancelStops() throws {
        let engine = CUDAMergeEngine(backend: HostBackend(kernel: try hostKernel()), name: "host")
        engine.tileSize = 64
        let (frames, precision, settings, rect, defects) = CUDAMergeEngine.testScene()
        var calls = 0
        XCTAssertThrowsError(try engine.render(frames: frames, precision: precision, settings: settings, rect: rect, defects: defects,
                                               progress: { _ in }, cancelled: { calls += 1; return calls > 2 })) { e in
            XCTAssertEqual(e as? StackError, .cancelled)
        }
    }

    func testFallbackEngineFinishesOnCPU() throws {
        final class Broken: MergeEngine {
            var name: String { "broken" }
            func render(frames: [MergeFrame], precision: PrecisionMap, settings: MergeSettings, rect: PixelRect, defects: DefectMap?,
                        progress: @escaping (Double) -> Void, cancelled: @escaping () -> Bool) throws -> RGBImage { throw CUDAError("boom") }
        }
        var reported = ""
        let engine = GPUFallbackEngine(primary: Broken()) { reported = $0 }
        let (frames, precision, settings, rect, defects) = CUDAMergeEngine.testScene()
        let img = try engine.render(frames: frames, precision: precision, settings: settings, rect: rect, defects: defects, progress: { _ in }, cancelled: { false })
        XCTAssertEqual(img.width, rect.width)
        XCTAssertTrue(reported.contains("boom"))
        XCTAssertTrue(engine.name.contains("after a GPU error"))
    }

    /// NVRTC compiles the kernel for real GPUs (machine code and PTX). Needs libnvrtc: set
    /// LENTICULAR_NVRTC, or `pip install nvidia-cuda-nvrtc-cu12`.
    func testNVRTCCompilesKernel() throws {
        var err = [CChar](repeating: 0, count: 512)
        if ProcessInfo.processInfo.environment["LENTICULAR_NVRTC"] == nil, let found = Self.findPipNVRTC() { setenv("LENTICULAR_NVRTC", found, 1) }
        guard lc_nvrtc_load(&err, err.count) == 0 else { throw XCTSkip("NVRTC not available: \(String(cString: err))") }
        var major: Int32 = 0, minor: Int32 = 0
        _ = lc_nvrtc_version(&major, &minor)
        var archs = [Int32](repeating: 0, count: 64)
        let n = Int(lc_nvrtc_archs(&archs, 64))
        print("NVRTC \(major).\(minor), archs \(archs.prefix(n).map(String.init).joined(separator: " "))")
        for (arch, cubin) in [(86, true), (75, true), (89, true), (75, false)] where n == 0 || archs.prefix(n).contains(Int32(arch)) {
            var out: UnsafeMutableRawPointer?
            var size = 0
            var log = [CChar](repeating: 0, count: 16384)
            let rc = CUDAKernel.source.withCString { lc_compile($0, Int32(arch), cubin ? 1 : 0, &out, &size, &log, log.count) }
            XCTAssertEqual(rc, 0, "\(cubin ? "sm" : "compute")_\(arch): \(String(cString: log))")
            XCTAssertGreaterThan(size, 1000)
            if let o = out { lc_free(o) }
        }
    }

    static func findPipNVRTC() -> String? {
        let roots = ["/usr/local/lib", "/usr/lib", NSHomeDirectory() + "/.local/lib"]
        for r in roots {
            guard let items = try? FileManager.default.contentsOfDirectory(atPath: r) else { continue }
            for py in items where py.hasPrefix("python3") {
                for site in ["site-packages", "dist-packages"] {
                    let dir = "\(r)/\(py)/\(site)/nvidia/cuda_nvrtc/lib"
                    if let libs = try? FileManager.default.contentsOfDirectory(atPath: dir),
                       let so = libs.filter({ $0.hasPrefix("libnvrtc.so") && !$0.contains("builtins") }).sorted().last {
                        return "\(dir)/\(so)"
                    }
                }
            }
        }
        return nil
    }
}
