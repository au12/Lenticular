import Foundation
import LenticularCore
import LenticularRaw
import LenticularDebug
#if canImport(LenticularKit)
import LenticularKit
#endif

let version = "1.0.0"

func eprint(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }

struct CLIError: Error, CustomStringConvertible { var description: String }

let usage = """
Lenticular \(version) — handheld multi-frame super-resolution for RAW bursts

USAGE
  lenticular stack [options] <files or folders>
  lenticular info <files or folders>
  lenticular synthetic [--frames N] [--width W] [--parallax] [--moving] [--exposure] [--blur] [--wild] [-o DIR]
  lenticular version

STACK OPTIONS
  -o, --output DIR      where to write (default: next to the first file)
  -f, --format LIST     dng, dngmosaic, tiff16, tiff16p3, tiff32, exr (default: dng,tiff16)
  -s, --scale N|auto    output scale, 1 to 3 (default: auto)
  --reference FILE      the frame to align everything to (default: chosen automatically)
  --aspect W:H          crop to this aspect ratio
  --min-frames N        frames that must cover every kept pixel
  --keep-blurry         don't drop soft frames
  --remove-moving       erase passers-by (compare against the burst's consensus)
  --no-crop             keep the reference frame's full area
  --no-verify           skip the verify-and-repair pass
  --debug               record telemetry; --report FILE writes the diagnostics bundle
"""

func collectFiles(_ paths: [String]) -> [URL] {
    var out = [URL]()
    for p in paths {
        let url = URL(fileURLWithPath: (p as NSString).expandingTildeInPath)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { eprint("not found: \(p)"); continue }
        if isDir.boolValue {
            let items = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
            out += items.filter { RawDecoder.extensions.contains($0.pathExtension.lowercased()) }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        } else {
            out.append(url)
        }
    }
    return out
}

func parseFormats(_ s: String) throws -> [ExportFormat] {
    try s.split(separator: ",").map { token -> ExportFormat in
        switch token.lowercased().trimmingCharacters(in: .whitespaces) {
        case "dng": return .dng
        case "dngmosaic", "mosaic", "cfa": return .dngMosaic
        case "tiff", "tiff16", "tif": return .tiff16
        case "tiff16p3", "p3": return .tiff16P3
        case "tiff32", "float": return .tiff32
        case "exr": return .exr
        default: throw CLIError(description: "unknown format '\(token)'")
        }
    }
}

final class ProgressPrinter {
    var lastStage = ""
    var lastDraw = Date.distantPast
    func update(_ p: StackProgress) {
        let now = Date()
        if p.stage.rawValue == lastStage && now.timeIntervalSince(lastDraw) < 0.25 && p.fraction < 1 { return }
        lastDraw = now
        let width = 30
        let filled = Int(p.fraction * Double(width))
        let bar = String(repeating: "█", count: filled) + String(repeating: "░", count: width - filled)
        let line = String(format: "\r%@ %3.0f%%  %@ %@", bar, p.fraction * 100, p.stage.rawValue, p.detail.isEmpty ? "" : "· " + p.detail)
        FileHandle.standardError.write(Data((line.padding(toLength: 100, withPad: " ", startingAt: 0)).utf8))
        if p.stage.rawValue != lastStage { lastStage = p.stage.rawValue }
        if p.stage == .done { eprint("") }
    }
}

func decodeAll(_ urls: [URL]) throws -> [StackInput] {
    var results = [Int: StackInput]()
    var errors = [String]()
    let lock = NSLock()
    let queue = OperationQueue()
    queue.maxConcurrentOperationCount = max(1, min(4, ProcessInfo.processInfo.activeProcessorCount / 2))
    for (i, u) in urls.enumerated() {
        queue.addOperation {
            do {
                let d = try Diagnostics.time("decode", ["file": .string(u.lastPathComponent)]) { try RawDecoder.decode(u) }
                lock.lock(); results[i] = StackInput(mosaic: d.mosaic, info: d.info); lock.unlock()
            } catch {
                lock.lock(); errors.append(error.localizedDescription); lock.unlock()
            }
        }
    }
    queue.waitUntilAllOperationsAreFinished()
    for e in errors { eprint("skipped: \(e)") }
    return (0..<urls.count).compactMap { results[$0] }
}

func runStack(_ args: [String]) throws {
    var files = [String]()
    var output: String? = nil
    var formats: [ExportFormat] = [.dng, .tiff16]
    var settings = StackSettings()
    var referenceName: String? = nil
    var report: String? = nil
    var i = 0
    func next() throws -> String {
        i += 1
        guard i < args.count else { throw CLIError(description: "\(args[i - 1]) needs a value") }
        return args[i]
    }
    while i < args.count {
        let a = args[i]
        switch a {
        case "-o", "--output": output = try next()
        case "-f", "--format": formats = try parseFormats(try next())
        case "-s", "--scale":
            let v = try next()
            if v != "auto" {
                guard let s = Double(v), s >= 1, s <= 3 else { throw CLIError(description: "scale must be 1–3 or auto") }
                settings.scale = s
            }
        case "--reference": referenceName = try next()
        case "--aspect":
            let parts = try next().split(separator: ":").compactMap { Double($0) }
            guard parts.count == 2, parts[1] > 0 else { throw CLIError(description: "aspect must look like 3:2") }
            settings.aspectLock = parts[0] / parts[1]
        case "--min-frames": settings.minimumFrames = Int(try next())
        case "--keep-blurry": settings.dropBlurryFrames = false
        case "--remove-moving": settings.removeMovingObjects = true
        case "--no-crop": settings.crop = false
        case "--no-verify": settings.verify = false
        case "--debug": DebugRecorder.shared.start()
        case "--report": report = try next(); DebugRecorder.shared.start()
        default:
            if a.hasPrefix("-") { throw CLIError(description: "unknown option \(a)") }
            files.append(a)
        }
        i += 1
    }
    let urls = collectFiles(files)
    guard urls.count >= 3 else { throw CLIError(description: "need at least 3 RAW files (got \(urls.count))") }
    eprint("Decoding \(urls.count) files with FlashRaw \(RawDecoder.version)…")
    let t0 = Date()
    let inputs = try decodeAll(urls)
    eprint(String(format: "Decoded %d frames in %.1f s (%@, %d×%d)", inputs.count, Date().timeIntervalSince(t0),
                  inputs.first?.info.camera ?? "?", inputs.first?.mosaic.width ?? 0, inputs.first?.mosaic.height ?? 0))
    if let r = referenceName {
        if let idx = Int(r), idx >= 0, idx < inputs.count { settings.referenceIndex = idx }
        else if let idx = inputs.firstIndex(where: { $0.info.fileName == r || $0.info.fileName.hasPrefix(r) }) { settings.referenceIndex = idx }
        else { throw CLIError(description: "reference \(r) is not among the decoded frames") }
    }
    let progress = ProgressPrinter()
    let t1 = Date()
    let result: StackResult
    do {
        result = try StackPipeline().run(inputs, settings: settings) { progress.update($0) }
    } catch {
        Diagnostics.event("stack.failed", ["error": .string(error.localizedDescription)])
        throw error
    }
    eprint(String(format: "Merged %d of %d frames in %.1f s → %d×%d (%.1f MP) at %.1fx",
                  result.mergedFrameCount, inputs.count, Date().timeIntervalSince(t1), result.image.width, result.image.height,
                  Double(result.image.width * result.image.height) / 1e6, result.scale))
    eprint("Quality \(result.quality.score)/100: \(result.quality.summary)")
    for d in result.quality.details { eprint("  · \(d)") }
    for f in result.frames where !f.kept { eprint("  ✗ \(f.name): \(f.reason ?? "dropped")") }

    let outDir = URL(fileURLWithPath: output.map { ($0 as NSString).expandingTildeInPath } ?? urls[0].deletingLastPathComponent().path)
    try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
    let base = (result.referenceInfo.fileName as NSString).deletingPathExtension
    let ctx = ExportContext(result: result, software: "Lenticular \(version)", sourceFiles: inputs.map { $0.info.fileName })
    for f in formats {
        let url = outDir.appendingPathComponent(Exporter.fileName(base: base, scale: result.scale, format: f))
        let t = Date()
        try Exporter.write(result.image, format: f, context: ctx, to: url)
        let size = ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)??.doubleValue ?? 0) / 1e6
        eprint(String(format: "Wrote %@ (%.0f MB, %.1f s)", url.path, size, Date().timeIntervalSince(t)))
        Diagnostics.event("export.done", ["format": .string(f.rawValue), "mb": .double(size)])
    }
    if let r = report {
        let url = URL(fileURLWithPath: (r as NSString).expandingTildeInPath)
        try DebugReport.export(to: url)
        eprint("Diagnostics: \(url.path)")
    }
}

func runInfo(_ args: [String]) throws {
    let urls = collectFiles(args)
    var infos = [FrameInfo]()
    for u in urls {
        do {
            let i = try RawDecoder.info(u)
            infos.append(i)
            print("\(i.fileName): \(i.camera) · \(i.width)×\(i.height) · \(i.exposureLabel) · \(i.lens) · CFA \(CFAPattern(colors: i.cfa)) · WB \(i.whiteBalance.map { String(format: "%.2f", $0) }.joined(separator: "/"))\(i.isFullRaw ? "" : " · not a full RAW")")
        } catch {
            print("\(u.lastPathComponent): \(error.localizedDescription)")
        }
    }
    let bursts = Bursts.group(infos)
    if bursts.count > 0 {
        print("\n\(bursts.count) burst\(bursts.count == 1 ? "" : "s"):")
        for b in bursts { print("  \(b.title) — \(Bursts.verdict(b).message)") }
    }
}

func runSynthetic(_ args: [String]) throws {
    var spec = Synthetic.Spec()
    var out: String? = nil
    var noVerify = false
    var previewPath: String? = nil
    var i = 0
    while i < args.count {
        switch args[i] {
        case "--frames": i += 1; spec.frames = Int(args[i]) ?? spec.frames
        case "--width": i += 1; spec.width = Int(args[i]) ?? spec.width; spec.height = spec.width * 2 / 3
        case "--parallax": spec.parallax = 6
        case "--moving": spec.movingObject = true
        case "--exposure": spec.exposureDrift = 0.5
        case "--blur": spec.blurredFrames = [3, 7]
        case "--foreign": spec.foreignFrame = 5
        case "--wild": spec.maxShift = 40; spec.maxRotation = 3; spec.scaleJitter = 0.01
        case "-o", "--output": i += 1; out = args[i]
        case "--debug": DebugRecorder.shared.start()
        case "--no-verify": noVerify = true
        case "--save-preview": i += 1; previewPath = args[i]
        default: throw CLIError(description: "unknown option \(args[i])")
        }
        i += 1
    }
    let burst = Synthetic.makeBurst(spec)
    let inputs = burst.mosaics.enumerated().map { k, m -> StackInput in
        var info = FrameInfo(id: "synthetic-\(k)", fileName: "synthetic-\(k).raw")
        info.width = m.width; info.height = m.height; info.fNumber = 5.6; info.camera = "Synthetic"
        return StackInput(mosaic: m, info: info)
    }
    var settings = StackSettings()
    settings.scale = 2
    settings.verify = !noVerify
    let progress = ProgressPrinter()
    let t = Date()
    let result = try StackPipeline().run(inputs, settings: settings) { progress.update($0) }
    let gt = Synthetic.groundTruth(spec: spec, scale: result.scale, rect: result.outputRect,
                                   toScene: burst.truth[result.referenceIndex].inverse ?? .identity, frame: result.referenceIndex)
    let base = Synthetic.baseline(burst.mosaics[result.referenceIndex], scale: result.scale, rect: result.outputRect)
    print(String(format: "%d frames %d×%d → %d×%d in %.2f s · PSNR %.2f dB (single frame %.2f dB) · quality %d",
                 spec.frames, spec.width, spec.height, result.image.width, result.image.height, Date().timeIntervalSince(t),
                 Synthetic.psnr(result.image, gt), Synthetic.psnr(base, gt), result.quality.score))
    for f in result.frames where !f.kept { print("  dropped \(f.name): \(f.reason ?? "")") }
    for d in result.quality.details { print("  · \(d)") }
    if let p = previewPath {
        // merged | ground truth, 8-bit PPM
        let img = result.image, w = img.width, h = img.height
        var ppm = Data("P6\n\(w * 2) \(h)\n255\n".utf8)
        for y in 0..<h {
            for src in [img, gt] {
                for x in 0..<w {
                    let (r, g, b) = src.pixel(x, y)
                    for v in [r, g, b] { ppm.append(UInt8(max(0, min(255, pow(max(0, v), 1 / 2.2) * 255)))) }
                }
            }
        }
        try ppm.write(to: URL(fileURLWithPath: p))
    }
    if let o = out {
        let dir = URL(fileURLWithPath: o)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let ctx = ExportContext(result: result, software: "Lenticular \(version)", sourceFiles: inputs.map { $0.info.fileName })
        for f in [ExportFormat.dng, .tiff16, .tiff32, .exr, .dngMosaic] {
            let url = dir.appendingPathComponent(Exporter.fileName(base: "synthetic", scale: result.scale, format: f))
            try Exporter.write(result.image, format: f, context: ctx, to: url)
            print("wrote \(url.path)")
        }
    }
}

func runGPU() throws {
    #if canImport(LenticularKit)
    let (engine, status) = Engines.gpu()
    print("GPU: \(status.name) — \(status.detail)")
    guard let gpu = engine else {
        if status.name == "none" { print("No Metal device here; nothing to check."); return }
        throw CLIError(description: "the GPU merge did not pass its self-test")
    }
    var spec = Synthetic.Spec()
    spec.width = 1200; spec.height = 800; spec.frames = 12
    let burst = Synthetic.makeBurst(spec)
    let inputs = burst.mosaics.enumerated().map { k, m -> StackInput in
        var info = FrameInfo(id: "s\(k)", fileName: "s\(k).raw")
        info.width = m.width; info.height = m.height
        return StackInput(mosaic: m, info: info)
    }
    var settings = StackSettings()
    settings.scale = 2
    settings.referenceIndex = 0
    var t = Date()
    let g = try StackPipeline(engine: gpu).run(inputs, settings: settings)
    let gpuTime = Date().timeIntervalSince(t)
    t = Date()
    let c = try StackPipeline(engine: CPUMergeEngine()).run(inputs, settings: settings)
    let cpuTime = Date().timeIntervalSince(t)
    guard g.image.width == c.image.width, g.image.height == c.image.height else { throw CLIError(description: "GPU and CPU sizes differ") }
    let agreement = Synthetic.psnr(g.image, c.image)
    let gt = Synthetic.groundTruth(spec: spec, scale: g.scale, rect: g.outputRect)
    print(String(format: "Whole stack: GPU %.2f s (merge %.2f s), CPU %.2f s (merge %.2f s)", gpuTime, g.timings["merge"] ?? 0, cpuTime, c.timings["merge"] ?? 0))
    print(String(format: "GPU vs CPU agreement %.1f dB · PSNR vs truth: GPU %.2f dB, CPU %.2f dB", agreement, Synthetic.psnr(g.image, gt), Synthetic.psnr(c.image, gt)))
    if agreement < 50 { throw CLIError(description: "GPU and CPU merges disagree (\(agreement) dB)") }
    #else
    print("The GPU merge is part of the Mac build.")
    #endif
}

let argv = Array(CommandLine.arguments.dropFirst())
do {
    switch argv.first {
    case "stack": try runStack(Array(argv.dropFirst()))
    case "info": try runInfo(Array(argv.dropFirst()))
    case "synthetic": try runSynthetic(Array(argv.dropFirst()))
    case "gpu": try runGPU()
    case "version", "--version", "-v": print("Lenticular \(version) (FlashRaw \(RawDecoder.version))")
    default: print(usage)
    }
    if DebugRecorder.shared.isRunning { DebugRecorder.shared.stop() }
} catch {
    eprint("error: \(error)")
    if DebugRecorder.shared.isRunning { DebugRecorder.shared.stop() }
    exit(1)
}
