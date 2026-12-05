import Foundation
import CFlashRaw
import LenticularCore

public enum RawError: Error, LocalizedError, Equatable {
    case open(String, String)
    case decode(String, String)
    case unsupported(String, String)

    public var errorDescription: String? {
        switch self {
        case .open(let f, let m): return "\(f): could not be opened (\(m))."
        case .decode(let f, let m): return "\(f): could not be decoded (\(m))."
        case .unsupported(let f, let m): return "\(f): \(m)"
        }
    }
}

public struct DecodedRaw: Sendable {
    public var mosaic: Mosaic
    public var info: FrameInfo
}

/// RAW files through FlashRaw (Rust, statically linked). Canon CR3/CR2 and every other format
/// FlashRaw reads; Lenticular needs Bayer data, so sRAW/mRAW and X-Trans are reported, not merged.
public enum RawDecoder {
    public static let extensions: Set<String> = ["cr3", "cr2", "crw", "dng", "nef", "nrw", "arw", "srf", "sr2", "raf", "orf",
                                                 "rw2", "pef", "srw", "3fr", "fff", "iiq", "erf", "mef", "mos", "x3f", "raw", "rwl", "kdc", "dcr"]

    public static var version: String { String(cString: flashraw_version()) }

    static func lastError() -> String {
        if let m = flashraw_last_error_message() { return String(cString: m) }
        return "unknown error"
    }

    static func open(_ url: URL) throws -> OpaquePointer {
        var file: OpaquePointer?
        let status = url.path.withCString { flashraw_open_path($0, nil, &file) }
        guard status == 0, let f = file else {
            throw RawError.open(url.lastPathComponent, lastError())
        }
        return f
    }

    static func string(_ f: OpaquePointer, _ key: Int32) -> String {
        guard let p = flashraw_file_string(f, key) else { return "" }
        return String(cString: p).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static func parseDate(_ s: String) -> Date? {
        guard !s.isEmpty else { return nil }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let d = isoFormatter.date(from: s) ?? plain.date(from: s) { return d }
        // no time zone: treat as local time
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        for fmt in ["yyyy-MM-dd'T'HH:mm:ss.SSS", "yyyy-MM-dd'T'HH:mm:ss"] {
            df.dateFormat = fmt
            if let d = df.date(from: s) { return d }
        }
        return nil
    }

    /// Metadata only (fast: no pixels are decoded).
    public static func info(_ url: URL) throws -> FrameInfo {
        let f = try open(url)
        defer { flashraw_file_free(f) }
        return metadata(f, url: url)
    }

    static func metadata(_ f: OpaquePointer, url: URL) -> FrameInfo {
        var info = FrameInfo(id: url.path, fileName: url.lastPathComponent)
        info.format = string(f, 5)
        info.make = string(f, 2).isEmpty ? string(f, 0) : string(f, 2)
        info.model = string(f, 3).isEmpty ? string(f, 1) : string(f, 3)
        info.camera = string(f, 4).isEmpty ? "\(info.make) \(info.model)" : string(f, 4)
        info.serial = string(f, 9)
        info.lens = string(f, 14)
        info.captureTime = parseDate(string(f, 12))
        var iso: UInt32 = 0
        if flashraw_file_iso(f, &iso) { info.iso = Double(iso) }
        var t: Double = 0
        if flashraw_file_exposure_time(f, &t) { info.exposureTime = t }
        var fn: Float = 0
        if flashraw_file_f_number(f, &fn) { info.fNumber = Double(fn) }
        var fl: Float = 0
        if flashraw_file_focal_length(f, &fl) { info.focalLength = Double(fl) }
        info.orientation = Int(flashraw_file_orientation(f))
        info.width = Int(flashraw_file_width(f))
        info.height = Int(flashraw_file_height(f))
        info.isFullRaw = flashraw_file_sensor_layout(f) == Int32(FLASHRAW_LAYOUT_BAYER.rawValue) && !flashraw_file_white_balance_applied(f)
        var wb = [Float](repeating: 1, count: 4)
        if flashraw_file_white_balance(f, &wb), wb[1] > 0 {
            info.whiteBalance = [wb[0] / wb[1], 1, wb[2] / wb[1]]
        }
        info.xyzToCamera = colorMatrix { kind, i, out in flashraw_file_color_matrix(f, kind, i, out) }
            count: { flashraw_file_color_matrix_count(f, $0) } ?? Matrix3.identity.m
        info.whiteLevel = Int(flashraw_file_white_level_max(f))
        var cfa = flashraw_cfa()
        if flashraw_file_cfa(f, &cfa), cfa.width == 2, cfa.height == 2 {
            info.cfa = withUnsafeBytes(of: cfa.colors) { raw in (0..<4).map { raw[$0] } }
        }
        return info
    }

    /// The D65 colour matrix when there is one (the one Lenticular renders with), else the last.
    static func colorMatrix(_ get: (Int32, Int, UnsafeMutablePointer<flashraw_color_matrix>) -> Int32,
                            count: (Int32) -> Int) -> [Double]? {
        let n = count(0)
        guard n > 0 else { return nil }
        var best: [Double]? = nil
        for i in 0..<n {
            var m = flashraw_color_matrix()
            guard get(0, i, &m) == 0, m.rows == 3, m.cols == 3 else { continue }
            let v = withUnsafeBytes(of: m.values) { raw -> [Double] in
                let fp = raw.bindMemory(to: Float.self)
                return (0..<9).map { Double(fp[$0]) }
            }
            if m.illuminant == 21 || best == nil { best = v }
        }
        return best
    }

    /// Decodes the sensor data as a normalised mosaic (black 0, white 1), cropped to the camera's
    /// recommended area on an even boundary, with the CFA phase that lands there.
    public static func decode(_ url: URL) throws -> DecodedRaw {
        let name = url.lastPathComponent
        let f = try open(url)
        defer { flashraw_file_free(f) }
        var info = metadata(f, url: url)
        guard flashraw_file_sensor_layout(f) == Int32(FLASHRAW_LAYOUT_BAYER.rawValue) else {
            throw RawError.unsupported(name, "not a Bayer RAW (sRAW, mRAW, X-Trans and monochrome files can't be super-resolved)")
        }
        var opts = flashraw_decode_options()
        _ = flashraw_decode_options_init(&opts)
        opts.output = Int32(FLASHRAW_OUTPUT_RAW_U16.rawValue)
        opts.crop = 0
        var frame: OpaquePointer?
        let status = flashraw_decode(f, &opts, &frame)
        guard status == 0, let fr = frame else { throw RawError.decode(name, lastError()) }
        defer { flashraw_frame_free(fr) }
        guard flashraw_frame_cpp(fr) == 1, flashraw_frame_sample_type(fr) == 2 else {     // one uint16 sample per pixel
            throw RawError.unsupported(name, "unexpected sample layout (cpp \(flashraw_frame_cpp(fr)), type \(flashraw_frame_sample_type(fr)), bits \(flashraw_frame_bits_per_sample(fr)))")
        }
        let fw = Int(flashraw_frame_width(fr)), fh = Int(flashraw_frame_height(fr))
        guard fw > 64, fh > 64, let base = flashraw_frame_data(fr) else { throw RawError.decode(name, "empty frame") }
        let samples = base.assumingMemoryBound(to: UInt16.self)

        // area: the camera's crop, else the active area, else everything; even-aligned
        var rect = flashraw_rect(x: 0, y: 0, width: UInt32(fw), height: UInt32(fh))
        var crop = flashraw_rect()
        var active = flashraw_rect()
        if flashraw_frame_crop(fr, &crop) == 0, crop.width > 64, crop.height > 64,
           Int(crop.x + crop.width) <= fw, Int(crop.y + crop.height) <= fh {
            rect = crop
        } else if flashraw_frame_active_area(fr, &active) == 0, active.width > 64, active.height > 64,
                  Int(active.x + active.width) <= fw, Int(active.y + active.height) <= fh {
            rect = active
        }
        let x0 = Int(rect.x), y0 = Int(rect.y)
        let w = Int(rect.width) & ~1, h = Int(rect.height) & ~1

        // CFA phase at the crop origin
        var colors = [UInt8](repeating: 0, count: 4)
        for (k, (dx, dy)) in [(0, 0), (1, 0), (0, 1), (1, 1)].enumerated() {
            let c = flashraw_frame_color_at(fr, UInt32(x0 + dx), UInt32(y0 + dy))
            guard c >= 0 && c <= 2 else { throw RawError.unsupported(name, "unsupported colour filter") }
            colors[k] = UInt8(c)
        }
        let cfa = CFAPattern(colors: colors)
        guard cfa.isBayer else { throw RawError.unsupported(name, "not a 2×2 Bayer pattern") }

        // black (per CFA position, measured by the decoder) and white levels
        var bl = flashraw_black_level()
        let bcount = flashraw_frame_black_level(fr, &bl, nil, 0)
        var bvals = [Float](repeating: 0, count: max(1, bcount))
        if bcount > 0 { _ = flashraw_frame_black_level(fr, &bl, &bvals, bcount) }
        let rows = max(1, Int(bl.rows)), cols = max(1, Int(bl.cols)), spp = max(1, Int(bl.samples))
        func black(_ x: Int, _ y: Int) -> Float {
            guard bcount > 0 else { return 0 }
            let i = ((y % rows) * cols + (x % cols)) * spp
            return i < bvals.count ? bvals[i] : bl.mean
        }
        var wl = [UInt32](repeating: 0, count: 4)
        let wcount = flashraw_frame_white_level(fr, &wl, 4)
        let whiteMax = Float(wcount > 0 ? wl.prefix(wcount).max()! : UInt32(info.whiteLevel > 0 ? info.whiteLevel : 16383))
        // per-position scale for the 2×2 phase at the crop origin
        var offset = [Float](repeating: 0, count: 4), scale = [Float](repeating: 1, count: 4)
        for (k, (dx, dy)) in [(0, 0), (1, 0), (0, 1), (1, 1)].enumerated() {
            let b = black(x0 + dx, y0 + dy)
            var white = whiteMax
            if wcount == 4 { white = Float(wl[Int(colors[k])]) }
            offset[k] = b
            scale[k] = 1 / max(1, white - b)
        }
        info.blackLevel = Double(bcount > 0 ? bl.mean : 0)
        info.whiteLevel = Int(whiteMax)
        var wb = [Float](repeating: 1, count: 4)
        if flashraw_frame_white_balance(fr, &wb), wb[1] > 0 { info.whiteBalance = [wb[0] / wb[1], 1, wb[2] / wb[1]] }
        if let m = colorMatrix({ kind, i, out in flashraw_frame_color_matrix(fr, kind, i, out) },
                               count: { flashraw_frame_color_matrix_count(fr, $0) }) { info.xyzToCamera = m }

        var data = [Float16](repeating: 0, count: w * h)
        data.withUnsafeMutableBufferPointer { db in
            let d = db.baseAddress!
            Parallel.bands(h) { rowsRange in
                for y in rowsRange {
                    let src = samples + (y0 + y) * fw + x0
                    let dst = d + y * w
                    let k0 = (y & 1) * 2
                    for x in 0..<w {
                        let k = k0 + (x & 1)
                        let v = (Float(src[x]) - offset[k]) * scale[k]
                        dst[x] = Float16(max(-0.1, min(1.2, v)))
                    }
                }
            }
        }
        info.width = w
        info.height = h
        info.cfa = colors
        info.isFullRaw = true
        return DecodedRaw(mosaic: Mosaic(width: w, height: h, data: data, cfa: cfa), info: info)
    }

    /// The largest embedded JPEG preview (camera-rendered), for thumbnails and quick looks.
    public static func previewJPEG(_ url: URL) -> Data? {
        guard let f = try? open(url) else { return nil }
        defer { flashraw_file_free(f) }
        let n = flashraw_file_preview_count(f)
        var bestIndex = -1, bestPixels = 0
        for i in 0..<n {
            var p = flashraw_preview_info()
            p.size = UInt32(MemoryLayout<flashraw_preview_info>.size)
            guard flashraw_file_preview_info(f, i, &p) == 0, p.encoding == Int32(FLASHRAW_PREVIEW_JPEG.rawValue) else { continue }
            let px = Int(p.width) * Int(p.height)
            if px >= bestPixels { bestPixels = px; bestIndex = i }
        }
        guard bestIndex >= 0 else { return nil }
        var len = 0
        guard let bytes = flashraw_file_preview_bytes(f, bestIndex, &len), len > 0 else { return nil }
        return Data(bytes: bytes, count: len)
    }

    /// What a library scan needs from one file.
    public struct ScanResult: Sendable {
        public var info: FrameInfo
        /// A camera-rendered JPEG preview, if the file has one.
        public var preview: Data?
        /// EXIF orientation to apply to the preview's pixels (1 = as stored).
        public var previewOrientation: Int
    }

    /// Metadata and the smallest JPEG preview whose long side is at least `minPreviewSide` pixels
    /// (the largest when none is that big), from a single open of the file.
    public static func scan(_ url: URL, minPreviewSide: Int) throws -> ScanResult {
        let f = try open(url)
        defer { flashraw_file_free(f) }
        let info = metadata(f, url: url)
        var best = -1, bestSide = 0
        for i in 0..<flashraw_file_preview_count(f) {
            var p = flashraw_preview_info()
            p.size = UInt32(MemoryLayout<flashraw_preview_info>.size)
            guard flashraw_file_preview_info(f, i, &p) == 0, p.encoding == Int32(FLASHRAW_PREVIEW_JPEG.rawValue) else { continue }
            let side = Int(max(p.width, p.height))
            let better: Bool
            if best < 0 {
                better = true
            } else if bestSide >= minPreviewSide {
                better = side >= minPreviewSide && side < bestSide
            } else {
                better = side > bestSide
            }
            if better { best = i; bestSide = side }
        }
        var data: Data?
        var orientation = 1
        if best >= 0 {
            var p = flashraw_preview_info()
            p.size = UInt32(MemoryLayout<flashraw_preview_info>.size)
            if flashraw_file_preview_info(f, best, &p) == 0 { orientation = Int(p.orientation) }
            var len = 0
            if let bytes = flashraw_file_preview_bytes(f, best, &len), len > 0 { data = Data(bytes: bytes, count: len) }
        }
        return ScanResult(info: info, preview: data, previewOrientation: (1...8).contains(orientation) ? orientation : 1)
    }

    /// EXIF of the original as a TIFF stream (for carrying metadata into exports).
    public static func exif(_ url: URL) -> Data? {
        guard let f = try? open(url) else { return nil }
        defer { flashraw_file_free(f) }
        var len = 0
        guard let p = flashraw_file_exif_bytes(f, &len), len > 0 else { return nil }
        return Data(bytes: p, count: len)
    }
}
