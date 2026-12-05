import Dispatch
import Foundation
import LenticularCore
import LenticularRaw

/// One merge, start to finish: decode → stack → export → viewer previews → report.json.
enum Stack {
    static let software = "Lenticular \(ServerBuild.version)"

    static func run(jobDir: URL) -> Int32 {
        let out = WorkerOutput.shared
        let started = Date()
        let token = Signals.token
        do {
            let spec = try JSON.read(JobSpec.self, from: jobDir.appendingPathComponent("job.json"))
            guard spec.sources.count == spec.files.count, !spec.sources.isEmpty else { throw Failure("The job lists no frames.") }

            // 1. decode, a few files at a time
            out.progress("Reading RAW files", 0, "0 of \(spec.sources.count)", force: true)
            let decoded = decodeAll(spec.sources, token: token) { i, ok, msg, n in
                out.frame(i, ok ? "decoded" : "failed", msg)
                out.progress("Reading RAW files", 0.15 * Double(n) / Double(spec.sources.count), "\(n) of \(spec.sources.count)")
            }
            if token.isCancelled { throw StackError.cancelled }
            let order = (0..<spec.sources.count).filter { decoded[$0] != nil }
            var inputs = order.map { decoded[$0]! }
            guard inputs.count >= 3 else {
                let failed = spec.sources.count - inputs.count
                throw Failure(failed > 0 ? "Only \(inputs.count) of \(spec.sources.count) RAW files could be read; a merge needs at least 3."
                                         : "A merge needs at least 3 frames.")
            }

            // 2. stack
            let cache = jobDir.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("cache/cuda", isDirectory: true)
            let engine = Engines.make(useGPU: spec.useGPU, cache: cache) { out.warning($0) }
            out.send(WorkerMessage(t: "engine", msg: engine.name))
            var settings = spec.options.stackSettings(first: inputs.first?.info)
            if let ref = spec.reference, let k = order.firstIndex(where: { spec.files[$0] == ref }) { settings.referenceIndex = k }
            let pipeline = StackPipeline(engine: engine)
            var result = try pipeline.run(inputs, settings: settings, cancel: token) { p in
                out.progress(p.stage.rawValue, 0.15 + 0.7 * p.fraction, p.detail, force: p.stage == .done)
            }
            out.send(WorkerMessage(t: "engine", msg: engine.name))
            for f in result.frames where f.index < order.count {
                out.frame(order[f.index], f.kept ? "aligned" : "rejected", f.kept ? nil : (f.reason ?? "Left out"))
            }
            let reference = inputs[result.referenceIndex]
            let referenceMosaic = reference.mosaic
            let sourceNames = inputs.map(\.info.fileName)
            inputs.removeAll()      // the frames are no longer needed: give their memory back

            // 3. export
            guard let formats = Formats.parse(spec.formats) else { throw Failure("Unknown export format.") }
            let outputDir = URL(fileURLWithPath: spec.outputDir, isDirectory: true)
            var outputs = [OutputFile]()
            if !formats.isEmpty {
                do {
                    try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
                } catch {
                    throw Failure("Can't create \(outputDir.path): \(describe(error)). Check that the output folder is writable by the container's user (PUID/PGID).")
                }
            }
            let context = ExportContext(result: result, software: software, sourceFiles: sourceNames)
            let base = (reference.info.fileName as NSString).deletingPathExtension
            for (k, format) in formats.enumerated() {
                if token.isCancelled { throw StackError.cancelled }
                let url = unique(outputDir.appendingPathComponent(Exporter.fileName(base: base, scale: result.scale, format: format)))
                out.progress("Writing files", 0.85 + 0.07 * Double(k) / Double(formats.count), url.lastPathComponent, force: true)
                do {
                    if format == .jpeg {
                        try writeJPEG(result.image, context: context, to: url)
                    } else {
                        try Exporter.write(result.image, format: format, context: context, to: url)
                    }
                } catch {
                    try? FileManager.default.removeItem(at: url)
                    throw Failure("Writing \(url.lastPathComponent) failed: \(describe(error))")
                }
                let bytes = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
                outputs.append(OutputFile(name: url.lastPathComponent, path: url.path, format: format.rawValue, bytes: bytes))
            }

            if !spec.previews {
                // an export of more formats: only the files
                try JSON.write(outputs, to: jobDir.appendingPathComponent("exports.json"))
                out.progress("Done", 1, "", force: true)
                out.send(WorkerMessage(t: "done"))
                return 0
            }

            // 4. viewer previews
            out.progress("Making previews", 0.92, "Merged image", force: true)
            let orientation = max(1, min(8, reference.info.orientation))
            let exposure = ToneMap.autoExposure(result.image.fitted(longSide: 2400), wb: result.color.whiteBalance)
            let (su, sv) = mostDetailed(result.image)
            let best = displayPoint(su, sv, orientation: orientation)
            let previewsDir = jobDir.appendingPathComponent("tiles", isDirectory: true)
            try? FileManager.default.removeItem(at: previewsDir)
            let merged8 = PixelOps.upright(Pixels(width: result.image.width, height: result.image.height, channels: 3,
                                                  data: ToneMap.render8(result.image, color: result.color, space: .sRGB, exposure: exposure)),
                                           orientation: orientation)
            let levels = try Tiles.write(merged8, to: previewsDir.appendingPathComponent("merged"), cancelled: { token.isCancelled })
            try writePreviewImages(merged8, to: jobDir)
            let displayW = merged8.width, displayH = merged8.height
            let mergedW = result.image.width, mergedH = result.image.height
            result.image = RGBImage(width: 1, height: 1)      // free the merged pixels before rendering the single frame
            if token.isCancelled { throw StackError.cancelled }

            out.progress("Making previews", 0.95, "Single frame for comparison", force: true)
            let before8 = renderBefore(referenceMosaic, result: result, width: mergedW, height: mergedH, exposure: exposure)
            _ = try Tiles.write(PixelOps.upright(before8, orientation: orientation), to: previewsDir.appendingPathComponent("before"),
                                cancelled: { token.isCancelled })
            let hasTrust = writeTrust(result, orientation: orientation, to: jobDir.appendingPathComponent("trust.jpg"))

            // 5. report
            let kept = result.frames.filter(\.kept)
            let shift = kept.map(\.shift).max() ?? 0, rotation = kept.map { abs($0.rotation) }.max() ?? 0
            let rotated = orientation >= 5
            let report = MergeReport(
                width: displayW, height: displayH,
                sourceWidth: rotated ? referenceMosaic.height : referenceMosaic.width,
                sourceHeight: rotated ? referenceMosaic.width : referenceMosaic.height,
                scale: result.scale, advisorScale: result.advice.recommended,
                frames: result.frames, inputs: sourceNames,
                mergedFrameCount: result.mergedFrameCount,
                referenceIndex: result.referenceIndex, referenceName: reference.info.fileName,
                quality: result.quality, warnings: result.warnings, notes: result.advice.notes,
                engine: result.engine, timings: result.timings,
                handShake: String(format: "up to %.1f px and %.2f°", shift, rotation),
                elapsed: Date().timeIntervalSince(started),
                outputs: outputs,
                tiles: TileInfo(size: Tiles.size, levels: levels, width: displayW, height: displayH, kinds: ["merged", "before"]),
                trust: hasTrust, best: [best.0, best.1],
                camera: reference.info.camera, lens: reference.info.lens, captureTime: reference.info.captureTime,
                sharpening: spec.options.sharpen, crop: spec.options.crop)
            try JSON.write(report, to: jobDir.appendingPathComponent("report.json"))
            out.progress("Done", 1, "", force: true)
            out.send(WorkerMessage(t: "done"))
            return 0
        } catch let e as StackError where e == .cancelled {
            out.error("Cancelled")
            return 3
        } catch {
            if token.isCancelled { out.error("Cancelled"); return 3 }
            out.error(describe(error))
            return 1
        }
    }

    struct Failure: Error, CustomStringConvertible {
        var description: String
        init(_ d: String) { description = d }
    }

    // MARK: decode

    static func decodeAll(_ paths: [String], token: CancelToken,
                          progress: @escaping @Sendable (Int, Bool, String?, Int) -> Void) -> [Int: StackInput] {
        let lock = NSLock()
        var decoded = [Int: StackInput]()
        let done = AtomicCounter(), next = AtomicCounter()
        let lanes = max(1, min(4, ProcessInfo.processInfo.activeProcessorCount / 2))
        DispatchQueue.concurrentPerform(iterations: lanes) { _ in
            while !token.isCancelled {
                let i = next.increment() - 1
                guard i < paths.count else { break }
                let url = URL(fileURLWithPath: paths[i])
                do {
                    let d = try RawDecoder.decode(url)
                    lock.lock(); decoded[i] = StackInput(mosaic: d.mosaic, info: d.info); lock.unlock()
                    progress(i, true, nil, done.increment())
                } catch {
                    progress(i, false, describe(error), done.increment())
                }
            }
        }
        return decoded
    }

    /// "name.dng", or "name 2.dng" … when it exists.
    static func unique(_ url: URL) -> URL {
        guard FileManager.default.fileExists(atPath: url.path) else { return url }
        let base = url.deletingPathExtension().lastPathComponent, ext = url.pathExtension
        for n in 2..<10_000 {
            let u = url.deletingLastPathComponent().appendingPathComponent("\(base) \(n).\(ext)")
            if !FileManager.default.fileExists(atPath: u.path) { return u }
        }
        return url
    }

    // MARK: JPEG export

    /// sRGB JPEG with the reference's EXIF (in sensor orientation, with the orientation tag, like the Mac app).
    static func writeJPEG(_ img: RGBImage, context: ExportContext, to url: URL) throws {
        let exposure = ToneMap.autoExposure(img.fitted(longSide: 2400), wb: context.color.whiteBalance)
        let rgb = ToneMap.render8(img, color: context.color, space: .sRGB, exposure: exposure)
        var data = try JPEG.encode(Pixels(width: img.width, height: img.height, channels: 3, data: rgb), quality: 92, chroma444: true)
        data = EXIF.insert(EXIF.make(info: context.referenceInfo, software: context.software), into: data)
        try data.write(to: url, options: .atomic)
    }

    // MARK: previews

    /// preview.jpg (fast first paint in the viewer) and thumb.jpg (lists).
    static func writePreviewImages(_ img: Pixels, to dir: URL) throws {
        let preview = PixelOps.fit(img, longSide: 1600)
        try JPEG.encode(preview, quality: 85).write(to: dir.appendingPathComponent("preview.jpg"), options: .atomic)
        try JPEG.encode(PixelOps.fit(preview, longSide: 480), quality: 80).write(to: dir.appendingPathComponent("thumb.jpg"), options: .atomic)
    }

    /// The reference frame demosaiced at the merge's scale and crop, with the same capture sharpening:
    /// the "before" of the comparison. Rendered in bands to keep memory down.
    static func renderBefore(_ mosaic: Mosaic, result: StackResult, width W: Int, height H: Int, exposure: Float) -> Pixels {
        var out = Pixels(width: W, height: H, channels: 3)
        let o = result.outputRect
        let band = 768, margin = 24
        var y = 0
        while y < H {
            let h = min(band, H - y)
            let top = min(margin, y), bottom = min(margin, H - (y + h))
            var img = Demosaic.render(mosaic, scale: result.scale, rect: PixelRect(x: o.x, y: o.y + y - top, width: W, height: h + top + bottom))
            if let sp = result.sharpening { CaptureSharpen.apply(&img, parameters: sp, wb: result.color.whiteBalance) }
            let rows = img.cropped(PixelRect(x: 0, y: top, width: W, height: h))
            let rgb = ToneMap.render8(rows, color: result.color, space: .sRGB, exposure: exposure)
            out.data.withUnsafeMutableBufferPointer { d in
                rgb.withUnsafeBufferPointer { s in
                    (d.baseAddress! + y * W * 3).update(from: s.baseAddress!, count: min(s.count, h * W * 3))
                }
            }
            y += h
        }
        return out
    }

    /// Trust (share of frames that contributed) over the output area, as a gray JPEG the viewer colours.
    static func writeTrust(_ result: StackResult, orientation: Int, to url: URL) -> Bool {
        let tm = result.trustMap, o = result.outputRect
        let cell = 16.0 * result.scale
        let x0 = Int(Double(o.x) / cell), y0 = Int(Double(o.y) / cell)
        let tw = max(1, min(tm.width - x0, Int((Double(o.width) / cell).rounded(.up))))
        let th = max(1, min(tm.height - y0, Int((Double(o.height) / cell).rounded(.up))))
        guard x0 >= 0, y0 >= 0, x0 + tw <= tm.width, y0 + th <= tm.height, tw > 0, th > 0 else { return false }
        var gray = Pixels(width: tw, height: th, channels: 1)
        let n = Float(max(1, result.mergedFrameCount))
        for y in 0..<th {
            for x in 0..<tw {
                let t = max(0, min(1, tm[x0 + x, y0 + y] / n))
                gray.data[y * tw + x] = UInt8((t * 255).rounded())
            }
        }
        guard let data = try? JPEG.encode(PixelOps.upright(gray, orientation: orientation), quality: 95) else { return false }
        return (try? data.write(to: url, options: .atomic)) != nil
    }

    /// Where the image has the most fine detail (normalised sensor coordinates), as in the Mac app.
    static func mostDetailed(_ img: RGBImage) -> (Double, Double) {
        let small = img.fitted(longSide: 512)
        let w = small.width, h = small.height
        guard w > 16, h > 16 else { return (0.5, 0.5) }
        let cell = max(8, min(w, h) / 10)
        var best = (0.5, 0.5), bestE: Float = -1
        var y0 = cell / 2
        while y0 + cell < h - cell / 2 {
            var x0 = cell / 2
            while x0 + cell < w - cell / 2 {
                var e: Float = 0
                for y in y0..<(y0 + cell) {
                    let below = min(h - 1, y + 1)
                    for x in x0..<(x0 + cell - 1) {
                        let i0 = (y * w + x) * 3 + 1, i1 = i0 + 3, i2 = (below * w + x) * 3 + 1
                        let a = max(0, small.data[i0]).squareRoot()
                        let dx = a - max(0, small.data[i1]).squareRoot()
                        let dy = a - max(0, small.data[i2]).squareRoot()
                        e += dx * dx + dy * dy
                    }
                }
                if e > bestE {
                    bestE = e
                    best = ((Double(x0) + Double(cell) / 2) / Double(w), (Double(y0) + Double(cell) / 2) / Double(h))
                }
                x0 += cell / 2
            }
            y0 += cell / 2
        }
        return best
    }

    /// Normalised sensor position → normalised upright display position.
    static func displayPoint(_ su: Double, _ sv: Double, orientation: Int) -> (Double, Double) {
        switch orientation {
        case 2: return (1 - su, sv)
        case 3: return (1 - su, 1 - sv)
        case 4: return (su, 1 - sv)
        case 5: return (sv, su)
        case 6: return (1 - sv, su)
        case 7: return (1 - sv, 1 - su)
        case 8: return (sv, 1 - su)
        default: return (su, sv)
        }
    }
}

/// The viewer's tile pyramid: level 0 is full size, each level above halves it.
enum Tiles {
    static let size = 512

    /// Writes `<dir>/<level>/<x>_<y>.jpg`; returns the number of levels.
    static func write(_ image: Pixels, to dir: URL, cancelled: () -> Bool) throws -> Int {
        var level = 0
        var current = image
        while true {
            if cancelled() { throw StackError.cancelled }
            let levelDir = dir.appendingPathComponent(String(level), isDirectory: true)
            try FileManager.default.createDirectory(at: levelDir, withIntermediateDirectories: true)
            let cols = (current.width + size - 1) / size, rows = (current.height + size - 1) / size
            let img = current
            let fine = level <= 1
            let lock = NSLock()
            var failure: Error?
            DispatchQueue.concurrentPerform(iterations: cols * rows) { k in
                let tx = k % cols, ty = k / cols
                let tile = PixelOps.crop(img, x: tx * size, y: ty * size, width: size, height: size)
                do {
                    let data = try JPEG.encode(tile, quality: fine ? 88 : 84, chroma444: fine)
                    try data.write(to: levelDir.appendingPathComponent("\(tx)_\(ty).jpg"))
                } catch {
                    lock.lock(); failure = failure ?? error; lock.unlock()
                }
            }
            if let e = failure { throw Stack.Failure("Couldn't write the viewer's tiles: \(describe(e))") }
            if max(current.width, current.height) <= size { break }
            current = PixelOps.half(current)
            level += 1
        }
        return level + 1
    }
}

/// A minimal EXIF block (APP1) for exported JPEGs.
enum EXIF {
    private enum Value {
        case ascii(String), short(UInt16), long(UInt32), rational(UInt32, UInt32), undefined([UInt8])
    }

    private static func le32(_ v: UInt32) -> [UInt8] {
        [UInt8(truncatingIfNeeded: v), UInt8(truncatingIfNeeded: v >> 8), UInt8(truncatingIfNeeded: v >> 16), UInt8(truncatingIfNeeded: v >> 24)]
    }

    static func make(info: FrameInfo, software: String) -> Data {
        var ifd0: [(UInt16, Value)] = []
        if !info.make.isEmpty { ifd0.append((0x010F, .ascii(info.make))) }
        if !info.model.isEmpty { ifd0.append((0x0110, .ascii(info.model))) }
        ifd0.append((0x0112, .short(UInt16(max(1, min(8, info.orientation))))))
        ifd0.append((0x0131, .ascii(software)))
        var exif: [(UInt16, Value)] = []
        if let t = info.exposureTime, t > 0 {
            exif.append((0x829A, t < 1 ? .rational(1, UInt32(max(1, (1 / t).rounded()))) : .rational(UInt32((t * 10).rounded()), 10)))
        }
        if let f = info.fNumber, f > 0 { exif.append((0x829D, .rational(UInt32((f * 10).rounded()), 10))) }
        if let iso = info.iso, iso > 0 { exif.append((0x8827, .short(UInt16(min(65535, iso.rounded()))))) }
        exif.append((0x9000, .undefined(Array("0230".utf8))))
        if let d = info.captureTime {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "yyyy:MM:dd HH:mm:ss"
            let s = f.string(from: d)
            ifd0.append((0x0132, .ascii(s)))
            exif.append((0x9003, .ascii(s)))
        }
        if let fl = info.focalLength, fl > 0 { exif.append((0x920A, .rational(UInt32((fl * 10).rounded()), 10))) }
        exif.append((0xA001, .short(1)))      // sRGB
        if !info.lens.isEmpty { exif.append((0xA434, .ascii(info.lens))) }
        ifd0.append((0x8769, .long(0)))        // Exif IFD pointer, patched below
        ifd0.sort { $0.0 < $1.0 }
        exif.sort { $0.0 < $1.0 }

        var tiff = [UInt8]([0x49, 0x49, 0x2A, 0x00, 0x08, 0x00, 0x00, 0x00])
        func u16(_ v: UInt16, at i: Int? = nil) { let b = [UInt8(v & 0xff), UInt8(v >> 8)]; if let i { tiff[i] = b[0]; tiff[i + 1] = b[1] } else { tiff += b } }
        func u32(_ v: UInt32, at i: Int? = nil) {
            let b = le32(v)
            if let i { for k in 0..<4 { tiff[i + k] = b[k] } } else { tiff += b }
        }
        // Writes an IFD at the end of `tiff`; returns where the Exif pointer's value sits (if present).
        func writeIFD(_ entries: [(UInt16, Value)]) -> Int? {
            let start = tiff.count
            let dataStart = start + 2 + entries.count * 12 + 4
            var data = [UInt8]()
            var pointerSlot: Int?
            u16(UInt16(entries.count))
            for (tag, value) in entries {
                u16(tag)
                var payload: [UInt8]
                let type: UInt16, count: UInt32
                switch value {
                case .ascii(let s):
                    payload = Array(s.utf8.prefix(200)) + [0]; type = 2; count = UInt32(payload.count)
                case .short(let v):
                    payload = [UInt8(v & 0xff), UInt8(v >> 8), 0, 0]; type = 3; count = 1
                case .long(let v):
                    payload = le32(v); type = 4; count = 1
                case .rational(let n, let d):
                    payload = le32(n) + le32(d); type = 5; count = 1
                case .undefined(let b):
                    payload = b; type = 7; count = UInt32(b.count)
                }
                u16(type); u32(count)
                if tag == 0x8769 { pointerSlot = tiff.count }
                if payload.count <= 4 {
                    tiff += payload + [UInt8](repeating: 0, count: 4 - payload.count)
                } else {
                    u32(UInt32(dataStart + data.count))
                    data += payload
                    if data.count % 2 == 1 { data.append(0) }
                }
            }
            u32(0)      // no next IFD
            tiff += data
            return pointerSlot
        }
        let slot = writeIFD(ifd0)
        if let s = slot { u32(UInt32(tiff.count), at: s) }
        _ = writeIFD(exif)
        return Data([0x45, 0x78, 0x69, 0x66, 0x00, 0x00] + tiff)       // "Exif\0\0" + TIFF
    }

    /// Puts an APP1 segment after the JPEG's SOI (and JFIF APP0, if any).
    static func insert(_ app1: Data, into jpeg: Data) -> Data {
        let b = [UInt8](jpeg)
        guard b.count > 4, b[0] == 0xFF, b[1] == 0xD8, app1.count + 2 <= 65535 else { return jpeg }
        var at = 2
        if b[2] == 0xFF, b[3] == 0xE0, b.count > 6 {
            let len = Int(b[4]) << 8 | Int(b[5])
            if 2 + 2 + len <= b.count { at = 2 + 2 + len }
        }
        let len = app1.count + 2
        var out = Data(b[0..<at])
        out += Data([0xFF, 0xE1, UInt8(len >> 8), UInt8(len & 0xff)])
        out += app1
        out += Data(b[at...])
        return out
    }
}
