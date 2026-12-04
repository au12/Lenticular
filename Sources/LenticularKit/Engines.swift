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
        if allowGPU, let e = gpu().engine { return e }
        return CPUMergeEngine()
    }
}
