import Foundation

/// Output file types. Several can be written from one merge.
public enum ExportFormat: String, Codable, CaseIterable, Identifiable, Sendable {
    case dng            // linear DNG: camera RGB, editable white balance, the raw editor does the rest
    case dngMosaic      // CFA DNG: the merge re-sampled to a Bayer mosaic (experimental)
    case tiff16         // 16-bit ProPhoto RGB TIFF
    case tiff16P3       // 16-bit Display P3 TIFF
    case tiff32         // 32-bit float linear Rec.2020 TIFF
    case exr            // half-float linear Rec.2020 OpenEXR
    case jpeg           // quick-look JPEG (macOS app)
    case heic           // 10-bit HEIF (macOS app)

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .dng: return "DNG (linear)"
        case .dngMosaic: return "DNG (mosaic, experimental)"
        case .tiff16: return "TIFF 16-bit ProPhoto RGB"
        case .tiff16P3: return "TIFF 16-bit Display P3"
        case .tiff32: return "TIFF 32-bit float"
        case .exr: return "OpenEXR (half float)"
        case .jpeg: return "JPEG preview"
        case .heic: return "HEIF 10-bit"
        }
    }

    public var subtitle: String {
        switch self {
        case .dng: return "Raw-like: white balance, exposure and colour stay fully editable in Lightroom, Camera Raw, Capture One, darktable and DxO PhotoLab."
        case .dngMosaic: return "Re-sampled to a Bayer pattern so the raw editor demosaics it itself (for DxO DeepPRIME trials). Large, and not every editor accepts it."
        case .tiff16: return "The safe universal choice: every editor opens it. Wide gamut, 16 bits per channel."
        case .tiff16P3: return "16-bit in the Display P3 space Apple screens use."
        case .tiff32: return "Linear light, nothing clipped. For compositing and HDR work."
        case .exr: return "Linear light in half floats, about half the size of 32-bit TIFF."
        case .jpeg: return "A rendered preview to share or check quickly."
        case .heic: return "A rendered 10-bit image, small and wide gamut."
        }
    }

    public var fileExtension: String {
        switch self {
        case .dng, .dngMosaic: return "dng"
        case .tiff16, .tiff16P3, .tiff32: return "tif"
        case .exr: return "exr"
        case .jpeg: return "jpg"
        case .heic: return "heic"
        }
    }

    /// Distinguishes outputs that share an extension.
    public var nameSuffix: String {
        switch self {
        case .dng: return ""
        case .dngMosaic: return "-mosaic"
        case .tiff16: return ""
        case .tiff16P3: return "-p3"
        case .tiff32: return "-float"
        case .exr, .jpeg, .heic: return ""
        }
    }

    /// Needs an Apple encoder (written by LenticularKit).
    public var needsPlatformEncoder: Bool { self == .jpeg || self == .heic }

    public static let presets: [(name: String, formats: [ExportFormat])] = [
        ("DxO PhotoLab", [.dng, .tiff16]),
        ("Lightroom / Camera Raw", [.dng]),
        ("Archive (everything kept)", [.dng, .tiff32]),
        ("Share", [.jpeg]),
    ]
}

/// What the exporter needs to know besides the pixels.
public struct ExportContext: Sendable {
    public var software: String
    public var referenceInfo: FrameInfo
    public var color: CameraColor
    public var sourceFiles: [String]
    public var mergedFrames: Int
    public var scale: Double
    public var quality: Int
    public var created: Date

    public init(software: String, referenceInfo: FrameInfo, color: CameraColor, sourceFiles: [String],
                mergedFrames: Int, scale: Double, quality: Int, created: Date = Date()) {
        self.software = software
        self.referenceInfo = referenceInfo
        self.color = color
        self.sourceFiles = sourceFiles
        self.mergedFrames = mergedFrames
        self.scale = scale
        self.quality = quality
        self.created = created
    }

    public init(result: StackResult, software: String, sourceFiles: [String]) {
        self.init(software: software, referenceInfo: result.referenceInfo, color: result.color, sourceFiles: sourceFiles,
                  mergedFrames: result.mergedFrameCount, scale: result.scale, quality: result.quality.score)
    }
}

public enum ExportError: Error, LocalizedError {
    case needsPlatformEncoder(ExportFormat)
    case empty

    public var errorDescription: String? {
        switch self {
        case .needsPlatformEncoder(let f): return "\(f.title) is written by the Mac app."
        case .empty: return "Nothing to export."
        }
    }
}

public enum Exporter {
    /// File name for `format`, e.g. "IMG_1234-lenticular-2x.dng".
    public static func fileName(base: String, scale: Double, format: ExportFormat) -> String {
        let s = scale == scale.rounded() ? String(format: "%.0fx", scale) : String(format: "%.1fx", scale)
        return "\(base)-lenticular-\(s)\(format.nameSuffix).\(format.fileExtension)"
    }

    public static func write(_ image: RGBImage, format: ExportFormat, context: ExportContext, to url: URL) throws {
        guard image.width > 0, image.height > 0 else { throw ExportError.empty }
        try Diagnostics.time("export.\(format.rawValue)", ["pixels": .int(image.width * image.height)]) {
            switch format {
            case .dng: try writeDNG(image, mosaic: false, context: context, to: url)
            case .dngMosaic: try writeDNG(image, mosaic: true, context: context, to: url)
            case .tiff16: try writeTIFF(image, space: .proPhoto, float: false, context: context, to: url)
            case .tiff16P3: try writeTIFF(image, space: .displayP3, float: false, context: context, to: url)
            case .tiff32: try writeTIFF(image, space: .rec2020, float: true, context: context, to: url)
            case .exr: try writeEXR(image, space: .rec2020, context: context, to: url)
            case .jpeg, .heic: throw ExportError.needsPlatformEncoder(format)
            }
        }
    }

    // MARK: rendering

    /// Camera RGB -> white-balanced linear RGB in `space`, row by row.
    public static func renderRow(_ image: RGBImage, y: Int, matrix M: Matrix3, wb: [Float]) -> [Float] {
        var out = [Float](repeating: 0, count: image.width * 3)
        let base = y * image.width * 3
        image.data.withUnsafeBufferPointer { src in
            let s = src.baseAddress! + base
            for x in 0..<image.width {
                let (r, g, b) = M.apply(s[x * 3] * wb[0], s[x * 3 + 1] * wb[1], s[x * 3 + 2] * wb[2])
                out[x * 3] = r; out[x * 3 + 1] = g; out[x * 3 + 2] = b
            }
        }
        return out
    }

    /// Soft shoulder for integer outputs: identity below 0.9, then rolls smoothly into 1.0, so
    /// bright saturated colours (red above the green clip after white balance) fade instead of banding.
    @inlinable public static func shoulder(_ x: Float) -> Float {
        if x <= 0.9 { return max(0, x) }
        return 0.9 + 0.1 * (1 - exp(-(x - 0.9) / 0.1))
    }

    // MARK: TIFF

    static func writeTIFF(_ image: RGBImage, space: ColorSpace, float: Bool, context: ExportContext, to url: URL) throws {
        let W = image.width, H = image.height
        let bps = float ? 4 : 2
        let curve: ICCProfile.Curve = float ? .linear : ICCProfile.standardCurve(space)
        let big = TIFFWriter.needsBigTIFF(pixelBytes: W * H * 3 * bps)
        let t = try TIFFWriter(url: url, bigTIFF: big)
        let M = context.color.cameraToRGB(space)
        let wb = context.color.whiteBalance
        let strips = try t.writeStrips(height: H, bytesPerRow: W * 3 * bps) { rows in
            let n = rows.count * W * 3
            if float {
                var buf = [Float](repeating: 0, count: n)
                buf.withUnsafeMutableBufferPointer { b in
                    let o = b.baseAddress!
                    Parallel.bands(rows.count, minBand: 4) { band in
                        for r in band {
                            let px = renderRow(image, y: rows.lowerBound + r, matrix: M, wb: wb)
                            for i in 0..<(W * 3) { o[r * W * 3 + i] = px[i].isFinite ? px[i] : 0 }
                        }
                    }
                }
                return buf.withUnsafeBytes { Data($0) }      // little-endian on every Apple and Linux target
            }
            var buf = [UInt16](repeating: 0, count: n)
            buf.withUnsafeMutableBufferPointer { b in
                let o = b.baseAddress!
                Parallel.bands(rows.count, minBand: 4) { band in
                    for r in band {
                        let px = renderRow(image, y: rows.lowerBound + r, matrix: M, wb: wb)
                        for i in 0..<(W * 3) {
                            let e = ICCProfile.encode(shoulder(px[i]), curve)
                            o[r * W * 3 + i] = UInt16(max(0, min(65535, (e * 65535).rounded())))
                        }
                    }
                }
            }
            return buf.withUnsafeBytes { Data($0) }
        }
        let exif = try t.writeIFD(exifEntries(context))
        var entries: [TIFFWriter.Entry] = [
            .long(254, [0]),
            .long(256, [UInt32(W)]), .long(257, [UInt32(H)]),
            .short(258, [UInt16(bps * 8), UInt16(bps * 8), UInt16(bps * 8)]),
            .short(259, [1]),
            .short(262, [2]),
            .short(274, [UInt16(max(1, min(8, context.referenceInfo.orientation)))]),
            .short(277, [3]),
            .short(284, [1]),
            .rational(282, [300]), .rational(283, [300]), .short(296, [2]),
            .ascii(305, context.software),
            .ascii(306, exifDate(context.created)),
            .short(339, float ? [3, 3, 3] : [1, 1, 1]),
            .data(34675, ICCProfile.data(space, curve: curve)),
            .data(700, Data(xmp(context).utf8), type: .byte),
        ]
        if !context.referenceInfo.make.isEmpty { entries.append(.ascii(271, context.referenceInfo.make)) }
        if !context.referenceInfo.model.isEmpty { entries.append(.ascii(272, context.referenceInfo.model)) }
        entries.append(big ? .long8(34665, [exif]) : .long(34665, [UInt32(exif)]))
        entries += t.stripEntries(rowsPerStrip: strips.rowsPerStrip, offsets: strips.offsets, counts: strips.counts)
        let ifd = try t.writeIFD(entries)
        try t.finish(firstIFD: ifd)
    }

    // MARK: DNG

    static func writeDNG(_ image: RGBImage, mosaic: Bool, context: ExportContext, to url: URL) throws {
        let W = image.width, H = image.height
        let samples = mosaic ? 1 : 3
        let big = TIFFWriter.needsBigTIFF(pixelBytes: W * H * samples * 2)
        let t = try TIFFWriter(url: url, bigTIFF: big)
        let info = context.referenceInfo

        // main image: camera RGB (not white balanced), 16-bit, white = sensor clip
        let strips = try t.writeStrips(height: H, bytesPerRow: W * samples * 2) { rows in
            var buf = [UInt16](repeating: 0, count: rows.count * W * samples)
            image.data.withUnsafeBufferPointer { src in
                let s = src.baseAddress!
                buf.withUnsafeMutableBufferPointer { b in
                    let o = b.baseAddress!
                    Parallel.bands(rows.count, minBand: 4) { band in
                        for r in band {
                            let y = rows.lowerBound + r
                            let row = s + y * W * 3
                            let dst = o + r * W * samples
                            if mosaic {
                                for x in 0..<W {
                                    // RGGB at the image origin
                                    let c = (y & 1) == 0 ? ((x & 1) == 0 ? 0 : 1) : ((x & 1) == 0 ? 1 : 2)
                                    dst[x] = UInt16(max(0, min(65535, (row[x * 3 + c] * 65535).rounded())))
                                }
                            } else {
                                for i in 0..<(W * 3) { dst[i] = UInt16(max(0, min(65535, (row[i] * 65535).rounded()))) }
                            }
                        }
                    }
                }
            }
            return buf.withUnsafeBytes { Data($0) }
        }
        var raw: [TIFFWriter.Entry] = [
            .long(254, [0]),
            .long(256, [UInt32(W)]), .long(257, [UInt32(H)]),
            .short(258, [UInt16](repeating: 16, count: samples)),
            .short(259, [1]),
            .short(262, [mosaic ? 32803 : 34892]),
            .short(277, [UInt16(samples)]),
            .short(284, [1]),
            .long(50714, [UInt32](repeating: 0, count: samples)),
            .long(50717, [UInt32](repeating: 65535, count: samples)),
            .long(50719, [0, 0]),
            .long(50720, [UInt32(W), UInt32(H)]),
            .rational(50780, [1]),
        ]
        if mosaic {
            raw += [.short(33421, [2, 2]), .bytes(33422, [0, 1, 1, 2]), .bytes(50710, [0, 1, 2]), .short(50711, [1])]
        }
        raw += t.stripEntries(rowsPerStrip: strips.rowsPerStrip, offsets: strips.offsets, counts: strips.counts)
        let rawIFD = try t.writeIFD(raw)

        // IFD0: a small rendered thumbnail plus everything that describes the camera
        let thumb = thumbnail(image, color: context.color, longSide: 256)
        let thumbOffset = try t.writeBlob(Data(thumb.pixels))
        let exif = try t.writeIFD(exifEntries(context))
        let cameraModel = info.camera.isEmpty ? [info.make, info.model].filter { !$0.isEmpty }.joined(separator: " ") : info.camera
        var ifd0: [TIFFWriter.Entry] = [
            .long(254, [1]),
            .long(256, [UInt32(thumb.width)]), .long(257, [UInt32(thumb.height)]),
            .short(258, [8, 8, 8]),
            .short(259, [1]),
            .short(262, [2]),
            .short(274, [UInt16(max(1, min(8, info.orientation)))]),
            .short(277, [3]),
            .long(278, [UInt32(thumb.height)]),
            .short(284, [1]),
            .ascii(305, context.software),
            .ascii(306, exifDate(context.created)),
            .data(700, Data(xmp(context).utf8), type: .byte),
            .bytes(50706, [1, 4, 0, 0]),
            .bytes(50707, [1, 1, 0, 0]),
            .ascii(50708, cameraModel.isEmpty ? "Lenticular" : cameraModel),
            .srational(50721, context.color.xyzToCamera.m),
            .rational(50728, context.color.asShotNeutral),
            .srational(50730, [0]),
            .rational(50731, [max(0.3, 1 / Double(max(1, context.mergedFrames)).squareRoot())]),
            .rational(50732, [1]),
            .rational(50734, [1]),
            .short(50778, [21]),
            .bytes(50781, rawDataUniqueID(context)),
        ]
        if !info.make.isEmpty { ifd0.append(.ascii(271, info.make)) }
        if !info.model.isEmpty { ifd0.append(.ascii(272, info.model)) }
        if !context.sourceFiles.isEmpty { ifd0.append(.ascii(50827, info.fileName)) }
        ifd0 += big ? [.long8(273, [thumbOffset]), .long8(279, [UInt64(thumb.pixels.count)])]
                    : [.long(273, [UInt32(thumbOffset)]), .long(279, [UInt32(thumb.pixels.count)])]
        ifd0.append(big ? .long8(330, [rawIFD]) : .long(330, [UInt32(rawIFD)]))
        ifd0.append(big ? .long8(34665, [exif]) : .long(34665, [UInt32(exif)]))
        let first = try t.writeIFD(ifd0)
        try t.finish(firstIFD: first)
    }

    static func rawDataUniqueID(_ c: ExportContext) -> [UInt8] {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        func mix(_ s: String) { for b in s.utf8 { h = (h ^ UInt64(b)) &* 0x100_0000_01b3 } }
        for f in c.sourceFiles { mix(f) }
        mix(String(c.scale)); mix(String(c.created.timeIntervalSince1970))
        var g = h
        var out = [UInt8]()
        for _ in 0..<2 {
            for i in 0..<8 { out.append(UInt8((g >> (8 * UInt64(i))) & 0xff)) }
            g = g &* 0x9E37_79B9_7F4A_7C15 ^ 0x5851_F42D_4C95_7F2D
        }
        return out
    }

    // MARK: EXR

    static func writeEXR(_ image: RGBImage, space: ColorSpace, context: ExportContext, to url: URL) throws {
        let M = context.color.cameraToRGB(space)
        let wb = context.color.whiteBalance
        var attrs = ["owner": context.software, "comments": "Merged from \(context.mergedFrames) frames at \(context.scale)x"]
        if !context.referenceInfo.camera.isEmpty { attrs["capDate"] = context.referenceInfo.captureTime.map(exifDate) ?? "" }
        try EXRWriter.write(width: image.width, height: image.height, chromaticities: space.chromaticities, to: url,
                            attributes: attrs.filter { !$0.value.isEmpty }) { y in
            renderRow(image, y: y, matrix: M, wb: wb)
        }
    }

    // MARK: metadata

    static func exifDate(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return f.string(from: d)
    }

    static func exifEntries(_ c: ExportContext) -> [TIFFWriter.Entry] {
        let i = c.referenceInfo
        var e: [TIFFWriter.Entry] = [.bytes(36864, Array("0231".utf8), type: .undefined)]
        if let t = i.exposureTime { e.append(.rational(33434, [t])) }
        if let f = i.fNumber { e.append(.rational(33437, [f])) }
        if let iso = i.iso { e.append(.short(34855, [UInt16(max(1, min(65535, iso)))])) }
        if let d = i.captureTime { e.append(.ascii(36867, exifDate(d))); e.append(.ascii(36868, exifDate(d))) }
        if let fl = i.focalLength { e.append(.rational(37386, [fl])) }
        if !i.serial.isEmpty { e.append(.ascii(42033, i.serial)) }
        if !i.lens.isEmpty { e.append(.ascii(42036, i.lens)) }
        return e
    }

    /// XMP packet recording how the image was made.
    public static func xmp(_ c: ExportContext) -> String {
        func esc(_ s: String) -> String {
            s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
        }
        let iso = ISO8601DateFormatter()
        let sources = c.sourceFiles.map { "<rdf:li>\(esc($0))</rdf:li>" }.joined()
        var capture = ""
        if let d = c.referenceInfo.captureTime { capture = "\n   exif:DateTimeOriginal=\"\(iso.string(from: d))\"" }
        return """
        <?xpacket begin="\u{FEFF}" id="W5M0MpCehiHzreSzNTczkc9d"?>
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
         <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about=""
           xmlns:xmp="http://ns.adobe.com/xap/1.0/"
           xmlns:exif="http://ns.adobe.com/exif/1.0/"
           xmlns:lenticular="https://github.com/au12/lenticular/ns/1.0/"
           xmp:CreatorTool="\(esc(c.software))"
           xmp:CreateDate="\(iso.string(from: c.created))"\(capture)
           lenticular:MergedFrames="\(c.mergedFrames)"
           lenticular:Scale="\(c.scale)"
           lenticular:Quality="\(c.quality)"
           lenticular:Reference="\(esc(c.referenceInfo.fileName))">
           <lenticular:Sources><rdf:Bag>\(sources)</rdf:Bag></lenticular:Sources>
          </rdf:Description>
         </rdf:RDF>
        </x:xmpmeta>
        <?xpacket end="w"?>
        """
    }

    /// A small 8-bit rendering (box-downsampled, tone mapped) for DNG thumbnails and icons.
    public static func thumbnail(_ image: RGBImage, color: CameraColor, longSide: Int) -> (width: Int, height: Int, pixels: [UInt8]) {
        let f = max(1, Int(ceil(Double(max(image.width, image.height)) / Double(longSide))))
        let small = image.downsampled(by: f)
        return (small.width, small.height, ToneMap.render8(small, color: color))
    }
}
