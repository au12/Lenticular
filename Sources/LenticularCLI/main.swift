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
    let results = Locked([Int: StackInput]())
    let errors = Locked([String]())
    let queue = OperationQueue()
    queue.maxConcurrentOperationCount = max(1, min(4, ProcessInfo.processInfo.activeProcessorCount / 2))
    for (i, u) in urls.enumerated() {
        queue.addOperation {
            do {
                let d = try Diagnostics.time("decode", ["file": .string(u.lastPathComponent)]) { try RawDecoder.decode(u) }
                results.with { $0[i] = StackInput(mosaic: d.mosaic, info: d.info) }
            } catch {
                Diagnostics.log(.warning, "decode failed: \(error.localizedDescription)")
                errors.with { $0.append(error.localizedDescription) }
            }
        }
    }
    queue.waitUntilAllOperationsAreFinished()
    for e in errors.current { eprint("skipped: \(e)") }
    let r = results.current
    return (0..<urls.count).compactMap { r[$0] }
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
    var removeMoving = false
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
        case "--remove-moving": removeMoving = true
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
    settings.removeMovingObjects = removeMoving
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

/// A realistic test: one real RAW file becomes the "scene", a camera with half its resolution
/// shoots a handheld burst of it, and the merge is scored against the original.
func runSimulate(_ args: [String]) throws {
    guard let path = args.first(where: { !$0.hasPrefix("-") }) else { throw CLIError(description: "simulate needs a RAW file") }
    var frames = 12, shift = 6.0, rotation = 0.8, noVerify = false, removeMoving = false
    var i = 0
    while i < args.count {
        switch args[i] {
        case "--frames": i += 1; frames = Int(args[i]) ?? frames
        case "--shift": i += 1; shift = Double(args[i]) ?? shift
        case "--rotation": i += 1; rotation = Double(args[i]) ?? rotation
        case "--no-verify": noVerify = true
        case "--remove-moving": removeMoving = true
        default: break
        }
        i += 1
    }
    let decoded = try RawDecoder.decode(URL(fileURLWithPath: (path as NSString).expandingTildeInPath))
    let m = decoded.mosaic
    let scene = Demosaic.render(m, scale: 1, rect: PixelRect(x: 0, y: 0, width: m.width, height: m.height))
    let W = (m.width / 2) & ~1, H = (m.height / 2) & ~1
    print("Scene \(m.width)×\(m.height) from \(decoded.info.fileName); simulated camera \(W)×\(H), \(frames) frames")
    func sampleScene(_ x: Double, _ y: Double, _ c: Int) -> Float {
        let fx = min(max(x - 0.5, 0), Double(scene.width - 2)), fy = min(max(y - 0.5, 0), Double(scene.height - 2))
        let x0 = Int(fx), y0 = Int(fy)
        let ax = Float(fx - Double(x0)), ay = Float(fy - Double(y0))
        func v(_ xx: Int, _ yy: Int) -> Float { scene.data[(yy * scene.width + xx) * 3 + c] }
        return (v(x0, y0) * (1 - ax) + v(x0 + 1, y0) * ax) * (1 - ay) + (v(x0, y0 + 1) * (1 - ax) + v(x0 + 1, y0 + 1) * ax) * ay
    }
    var rng = SplitMix64(seed: 42)
    var inputs = [StackInput]()
    let cfa = CFAPattern.rggb
    let center = Vec2(Double(W) / 2, Double(H) / 2)
    for k in 0..<frames {
        let T = k == 0 ? Mat3.identity : Mat3.similarity(angle: (rng.nextDouble() * 2 - 1) * rotation * .pi / 180, scale: 1,
                                                         translation: Vec2((rng.nextDouble() * 2 - 1) * shift, (rng.nextDouble() * 2 - 1) * shift), center: center)
        guard let inv = T.inverse else { continue }
        var mos = Mosaic(width: W, height: H, cfa: cfa)
        var noiseRng = SplitMix64(seed: UInt64(1000 + k))
        var noise = [Double](repeating: 0, count: W * H)
        for j in 0..<(W * H) { noise[j] = noiseRng.gaussian() }
        mos.data.withUnsafeMutableBufferPointer { db in
            let d = db.baseAddress!
            Parallel.bands(H) { rows in
                for iy in rows {
                    for ix in 0..<W {
                        let c = cfa.color(ix, iy)
                        var acc: Float = 0
                        for (sx, sy) in [(0.25, 0.25), (0.75, 0.25), (0.25, 0.75), (0.75, 0.75)] {
                            let p = inv.apply(Vec2(Double(ix) + sx, Double(iy) + sy))
                            acc += sampleScene(2 * p.x, 2 * p.y, c)
                        }
                        var v = Double(acc / 4)
                        v += (0.0002 * max(v, 0) + 0.0004 * 0.0004).squareRoot() * noise[iy * W + ix]
                        d[iy * W + ix] = Float16(Float(min(1, v)))
                    }
                }
            }
        }
        var info = decoded.info
        info.id = "sim-\(k)"; info.fileName = "sim-\(k).raw"; info.width = W; info.height = H
        inputs.append(StackInput(mosaic: mos, info: info))
    }
    var settings = StackSettings()
    settings.scale = 2
    settings.referenceIndex = 0
    settings.verify = !noVerify
    settings.removeMovingObjects = removeMoving
    let t = Date()
    let r = try StackPipeline().run(inputs, settings: settings) { _ in }
    let o = r.outputRect
    var gt = RGBImage(width: o.width, height: o.height)
    for y in 0..<o.height { for x in 0..<o.width { for c in 0..<3 {
        gt.data[(y * o.width + x) * 3 + c] = scene.data[(min(scene.height - 1, o.y + y) * scene.width + min(scene.width - 1, o.x + x)) * 3 + c]
    } } }
    let base = Demosaic.render(inputs[0].mosaic, scale: 2, rect: o)
    print(String(format: "Merged %d frames in %.1f s → %d×%d · PSNR %.2f dB vs single frame upscaled %.2f dB · quality %d",
                 r.mergedFrameCount, Date().timeIntervalSince(t), o.width, o.height, Synthetic.psnr(r.image, gt), Synthetic.psnr(base, gt), r.quality.score))
    for (k, v) in r.timings.sorted(by: { $0.value > $1.value }).prefix(6) { print(String(format: "  %@ %.2f s", k, v)) }
    for d in r.quality.details { print("  · \(d)") }
    for f in r.frames where !f.kept { print("  ✗ \(f.name): \(f.reason ?? "")") }
    if let i = args.firstIndex(of: "--crops"), i + 1 < args.count {
        // single frame | merge | truth, around the most detailed tile, brightened
        let size = 360
        var best = (0, 0), bestE: Float = 0
        for ty in stride(from: 0, to: o.height - size, by: size / 2) {
            for tx in stride(from: 0, to: o.width - size, by: size / 2) {
                var e: Float = 0
                for y in stride(from: ty + 1, to: ty + size - 1, by: 3) { for x in stride(from: tx + 1, to: tx + size - 1, by: 3) {
                    let a = gt.data[(y * o.width + x) * 3 + 1], b = gt.data[(y * o.width + x + 1) * 3 + 1]
                    e += (a - b) * (a - b)
                } }
                if e > bestE { bestE = e; best = (tx, ty) }
            }
        }
        let rect = PixelRect(x: best.0, y: best.1, width: size, height: size)
        let parts = [base.cropped(rect), r.image.cropped(rect), gt.cropped(rect)]
        let ex = ToneMap.autoExposure(parts[2], wb: decoded.info.whiteBalance)
        var ppm = Data("P6\n\(size * 3) \(size)\n255\n".utf8)
        let rows = parts.map { ToneMap.render8($0, color: decoded.info.color, exposure: ex) }
        for y in 0..<size { for p in rows { ppm.append(contentsOf: p[(y * size * 3)..<((y + 1) * size * 3)]) } }
        try ppm.write(to: URL(fileURLWithPath: args[i + 1]))
        print("crops at \(rect): single frame | Lenticular | truth → \(args[i + 1])")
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
    case "simulate": try runSimulate(Array(argv.dropFirst()))
    case "version", "--version", "-v": print("Lenticular \(version) (FlashRaw \(RawDecoder.version))")
    default: print(usage)
    }
    if DebugRecorder.shared.isRunning { DebugRecorder.shared.stop() }
} catch {
    eprint("error: \(error)")
    if DebugRecorder.shared.isRunning { DebugRecorder.shared.stop() }
    exit(1)
}
