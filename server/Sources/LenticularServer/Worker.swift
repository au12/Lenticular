import Dispatch
import Foundation
import LenticularCore
import LenticularCUDA
import LenticularRaw

/// The worker side: one process per scan, merge or GPU check, so a crash or a memory spike never
/// takes the server down, and all the memory goes back to the system when the job ends.
/// It talks to the server with one JSON object per line on stdout.
enum Worker {
    static func main(_ args: [String]) -> Int32 {
        guard let command = args.first else {
            FileHandle.standardError.write(Data("usage: lenticular-server worker scan|stack <job dir>|selftest\n".utf8))
            return 64
        }
        Signals.install()
        switch command {
        case "scan": return Scan.run()
        case "stack":
            guard args.count >= 2 else { return 64 }
            return Stack.run(jobDir: URL(fileURLWithPath: args[1], isDirectory: true))
        case "selftest":
            return SelfTest.run(cache: option("--cache", in: args).map { URL(fileURLWithPath: $0, isDirectory: true) })
        case "compile-check":
            // CI and support: can this image compile the merge kernel? (No GPU needed.)
            let r = CUDACompileCheck.run(arch: option("--arch", in: args).flatMap(Int.init) ?? 86)
            print(r.message)
            return r.ok ? 0 : 1
        default:
            FileHandle.standardError.write(Data("unknown worker command \(command)\n".utf8))
            return 64
        }
    }

    static func option(_ name: String, in args: [String]) -> String? {
        guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
        return args[i + 1]
    }
}

/// Serialised JSON lines on stdout.
final class WorkerOutput: @unchecked Sendable {
    static let shared = WorkerOutput()
    private let lock = NSLock()
    private var lastProgress = DispatchTime.now()
    private var lastStage = ""

    func send(_ m: WorkerMessage) {
        guard var data = try? JSONEncoder.workerLines.encode(m) else { return }
        data.append(0x0A)
        lock.lock()
        FileHandle.standardOutput.write(data)
        lock.unlock()
    }

    /// Progress, at most ~10 a second (always on a stage change).
    func progress(_ stage: String, _ fraction: Double, _ detail: String = "", force: Bool = false) {
        lock.lock()
        let now = DispatchTime.now()
        let due = force || stage != lastStage || now.uptimeNanoseconds - lastProgress.uptimeNanoseconds > 100_000_000
        if due { lastProgress = now; lastStage = stage }
        lock.unlock()
        if due { send(WorkerMessage(t: "progress", stage: stage, f: max(0, min(1, fraction)), d: detail)) }
    }

    func log(_ msg: String) { send(WorkerMessage(t: "log", msg: msg)) }
    func warning(_ msg: String) { send(WorkerMessage(t: "warning", msg: msg)) }
    func frame(_ i: Int, _ state: String, _ msg: String? = nil) { send(WorkerMessage(t: "frame", i: i, state: state, msg: msg)) }
    func error(_ msg: String) { send(WorkerMessage(t: "error", msg: msg)) }
}

extension JSONEncoder {
    static let workerLines: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }()
}

/// SIGTERM / SIGINT cancel the running job cleanly.
enum Signals {
    static let token = CancelToken()
    nonisolated(unsafe) private static var sources: [DispatchSourceSignal] = []

    static func install() {
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let s = DispatchSource.makeSignalSource(signal: sig, queue: .global())
            s.setEventHandler { token.cancel() }
            s.resume()
            sources.append(s)
        }
    }
}

// MARK: - scan

/// Reads metadata, a thumbnail and the scene fingerprint of each listed file.
/// stdin: {"folder": "/abs/path", "thumbDir": "/abs/path", "files": [{"name": "...", "key": "..."}]}
enum Scan {
    struct Request: Decodable {
        struct File: Decodable { var name: String; var key: String }
        var folder: String
        var thumbDir: String
        var files: [File]
    }

    static let thumbSide = 480

    static func run() -> Int32 {
        let out = WorkerOutput.shared
        let input = FileHandle.standardInput.readDataToEndOfFile()
        guard let req = try? JSONDecoder().decode(Request.self, from: input) else {
            out.error("bad scan request")
            return 64
        }
        let folder = URL(fileURLWithPath: req.folder, isDirectory: true)
        let thumbs = URL(fileURLWithPath: req.thumbDir, isDirectory: true)
        try? FileManager.default.createDirectory(at: thumbs, withIntermediateDirectories: true)
        let total = req.files.count
        let done = AtomicCounter()
        // Spinning disks prefer a few readers at a time.
        let lanes = max(1, min(4, ProcessInfo.processInfo.activeProcessorCount))
        let next = AtomicCounter()
        DispatchQueue.concurrentPerform(iterations: lanes) { _ in
            while !Signals.token.isCancelled {
                let i = next.increment() - 1
                guard i < total else { break }
                let f = req.files[i]
                out.send(WorkerMessage(t: "file", file: scanOne(folder.appendingPathComponent(f.name), name: f.name, key: f.key, thumbs: thumbs)))
                let n = done.increment()
                out.progress("Scanning", Double(n) / Double(max(1, total)), "\(n) of \(total)")
            }
        }
        out.send(WorkerMessage(t: "done"))
        return Signals.token.isCancelled ? 3 : 0
    }

    static func scanOne(_ url: URL, name: String, key: String, thumbs: URL) -> ScannedFile {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        var result = ScannedFile(name: name, size: size, mtime: mtime)
        do {
            let r = try RawDecoder.scan(url, minPreviewSide: thumbSide)
            var info = r.info
            info.id = name
            result.info = info
            if let jpeg = r.preview, let px = try? JPEG.decode(jpeg, minSide: thumbSide) {
                // fingerprint in sensor orientation, like the Mac app (another orientation is another burst)
                let gray = PixelOps.gray(px)
                gray.data.withUnsafeBufferPointer { b in
                    if let s = SceneSignature(gray: b, width: gray.width, height: gray.height, bytesPerRow: gray.width) {
                        result.sig = SignatureCoding.encode(s)
                    }
                }
                let o = r.previewOrientation != 1 ? r.previewOrientation : info.orientation
                let thumb = PixelOps.upright(PixelOps.fit(px, longSide: thumbSide), orientation: o)
                if let data = try? JPEG.encode(thumb, quality: 80) {
                    let file = key + ".jpg"
                    if (try? data.write(to: thumbs.appendingPathComponent(file), options: .atomic)) != nil { result.thumb = file }
                }
            }
        } catch {
            result.error = describe(error)
        }
        return result
    }
}

/// A short, readable reason for an error.
func describe(_ error: Error) -> String {
    if error is LocalizedError || (error as NSError).domain == NSCocoaErrorDomain || (error as NSError).domain == NSPOSIXErrorDomain {
        let s = error.localizedDescription
        if !s.isEmpty { return s }
    }
    return String(describing: error)
}

// MARK: - GPU check

enum SelfTest {
    static func run(cache: URL?) -> Int32 {
        let report = Engines.check(cache: cache)
        WorkerOutput.shared.send(WorkerMessage(t: "selftest", gpu: report))
        return 0
    }
}

/// The merge engine for a job: the GPU when it's there, allowed and verified, the CPU otherwise.
enum Engines {
    static var disabledByEnvironment: Bool {
        let v = (ProcessInfo.processInfo.environment["LENTICULAR_GPU"] ?? "auto").lowercased()
        return ["off", "0", "false", "no", "cpu"].contains(v)
    }

    static func check(cache: URL?) -> GPUReport {
        var report = GPUReport()
        if disabledByEnvironment {
            report.detail = "Turned off with LENTICULAR_GPU."
            return report
        }
        let probe = CUDAProbe.run()
        guard let device = probe.device else {
            report.detail = probe.message
            return report
        }
        report.available = true
        report.device = device.name
        report.memoryMB = device.totalMemory / 1_048_576
        report.computeCapability = "\(device.major).\(device.minor)"
        report.driver = probe.driverVersion
        do {
            let engine = try CUDAMergeEngine(device: device, cacheDirectory: cache)
            report.nvrtc = engine.compilerVersion
            let test = engine.selfTest()
            report.passed = test.passed
            report.gpuMilliseconds = test.gpuSeconds * 1000
            report.cpuMilliseconds = test.cpuSeconds * 1000
            report.detail = test.passed ? "Verified against the CPU (\(test.detail))." : "Self-test failed (\(test.detail)); merging on the CPU."
        } catch {
            report.detail = "The GPU merge could not start: \(describe(error))"
        }
        return report
    }

    static func make(useGPU: Bool, cache: URL?, log: @escaping (String) -> Void) -> MergeEngine {
        guard useGPU, !disabledByEnvironment else { return CPUMergeEngine() }
        let probe = CUDAProbe.run()
        guard let device = probe.device else {
            if probe.driverPresent { log("GPU not used: \(probe.message)") }
            return CPUMergeEngine()
        }
        do {
            let engine = try CUDAMergeEngine(device: device, cacheDirectory: cache)
            let test = engine.selfTest()
            guard test.passed else {
                log("GPU self-test failed (\(test.detail)); merging on the CPU")
                return CPUMergeEngine()
            }
            return GPUFallbackEngine(primary: engine) { log("GPU merge failed (\($0)); finishing on the CPU") }
        } catch {
            log("GPU not used: \(describe(error))")
            return CPUMergeEngine()
        }
    }
}
