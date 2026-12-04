import Foundation
import Metal
import LenticularCore

/// Picks the merge engine: the GPU when there is one, it is allowed, and it passed the self-test
/// on this machine; the CPU otherwise.
public enum Engines {
    public struct GPUStatus: Sendable {
        public var available: Bool
        public var name: String
        public var detail: String
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cached: (engine: MetalMergeEngine?, status: GPUStatus)?

    /// Builds the Metal engine and runs its self-test once per launch.
    public static func gpu() -> (engine: MetalMergeEngine?, status: GPUStatus) {
        lock.lock()
        defer { lock.unlock() }
        if let c = cached { return c }
        guard let e = MetalMergeEngine() else {
            let s = GPUStatus(available: false, name: MTLCreateSystemDefaultDevice()?.name ?? "none", detail: "Metal is not available; merging on the CPU.")
            cached = (nil, s)
            Diagnostics.event("gpu.unavailable", [:])
            return cached!
        }
        let t = Date()
        let test = e.selfTest()
        Diagnostics.event("gpu.selftest", ["device": .string(e.device.name), "passed": .bool(test.passed), "detail": .string(test.detail),
                                           "s": .double(Date().timeIntervalSince(t))])
        if test.passed {
            cached = (e, GPUStatus(available: true, name: e.device.name, detail: "Verified against the CPU (\(test.detail))."))
        } else {
            Diagnostics.log(.error, "GPU self-test failed (\(test.detail)); using the CPU")
            cached = (nil, GPUStatus(available: false, name: e.device.name, detail: "Self-test failed (\(test.detail)); merging on the CPU."))
        }
        return cached!
    }

    public static func best(allowGPU: Bool) -> MergeEngine {
        if allowGPU, let e = gpu().engine { return FallbackMergeEngine(primary: e) }
        return CPUMergeEngine()
    }
}

/// The GPU engine with the CPU behind it: if a GPU render fails (a buffer too large for this Mac,
/// a command buffer error), the same render runs on the CPU instead of failing the merge.
public final class FallbackMergeEngine: MergeEngine {
    let primary: MergeEngine
    let fallback = CPUMergeEngine()
    private(set) var usedFallback = false

    public init(primary: MergeEngine) { self.primary = primary }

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
                Diagnostics.log(.error, "GPU merge failed (\(error)); merging on the CPU")
                Diagnostics.event("gpu.fallback", ["error": .string(String(describing: error))])
                usedFallback = true
                primary.finish()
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
                Diagnostics.log(.error, "GPU patch merge failed (\(error)); merging on the CPU")
                usedFallback = true
                primary.finish()
            }
        }
        return try fallback.renderPatches(frames: frames, precision: precision, settings: settings, rects: rects, defects: defects,
                                          progress: progress, cancelled: cancelled)
    }

    public func finish() { primary.finish() }
}
