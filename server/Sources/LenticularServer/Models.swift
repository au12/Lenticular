import Foundation
import LenticularCore

// Shared between the server and its worker processes (job files and the worker's stdout protocol).

/// How a burst is merged: the same choices as the Mac app.
struct MergeOptions: Codable, Equatable, Sendable {
    static let scales = ["auto", "1", "1.5", "2"]
    static let sharpenings = ["off", "natural", "crisp"]
    static let crops = ["original", "free", "3:2", "4:3", "16:9", "5:4", "1:1"]

    var scale = "auto"
    var sharpen = "natural"
    var crop = "original"
    var removeMoving = false
    var smoothMotion = false
    var dropBlurry = true
    var verify = true

    init() {}

    // Lenient: missing keys keep their defaults, so old files and partial requests decode.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        scale = try c.decodeIfPresent(String.self, forKey: .scale) ?? scale
        sharpen = try c.decodeIfPresent(String.self, forKey: .sharpen) ?? sharpen
        crop = try c.decodeIfPresent(String.self, forKey: .crop) ?? crop
        removeMoving = try c.decodeIfPresent(Bool.self, forKey: .removeMoving) ?? removeMoving
        smoothMotion = try c.decodeIfPresent(Bool.self, forKey: .smoothMotion) ?? smoothMotion
        dropBlurry = try c.decodeIfPresent(Bool.self, forKey: .dropBlurry) ?? dropBlurry
        verify = try c.decodeIfPresent(Bool.self, forKey: .verify) ?? verify
    }

    /// Why these options can't be used, if they can't.
    var problem: String? {
        if !Self.scales.contains(scale) { return "Unknown resolution “\(scale)”." }
        if !Self.sharpenings.contains(sharpen) { return "Unknown sharpening “\(sharpen)”." }
        if !Self.crops.contains(crop) { return "Unknown crop “\(crop)”." }
        return nil
    }

    var scaleValue: Double? { scale == "auto" ? nil : Double(scale) }

    var sharpenStrength: Float {
        switch sharpen {
        case "off": return 0
        case "crisp": return 1.35
        default: return 1
        }
    }

    /// Width / height in sensor orientation for the crop choice (nil: the largest area).
    func aspect(frameAspect: Double) -> Double? {
        let landscape = frameAspect >= 1
        func r(_ a: Double) -> Double { landscape ? a : 1 / a }
        switch crop {
        case "free": return nil
        case "3:2": return r(3.0 / 2)
        case "4:3": return r(4.0 / 3)
        case "16:9": return r(16.0 / 9)
        case "5:4": return r(5.0 / 4)
        case "1:1": return 1
        default: return frameAspect
        }
    }

    func stackSettings(first: FrameInfo?) -> StackSettings {
        var s = StackSettings()
        s.scale = scaleValue
        if let f = first, f.width > 0, f.height > 0 {
            s.aspectLock = aspect(frameAspect: Double(f.width) / Double(f.height))
        }
        s.dropBlurryFrames = dropBlurry
        s.removeMovingObjects = removeMoving
        s.smoothMotion = smoothMotion
        s.verify = verify
        s.sharpen = sharpenStrength
        return s
    }
}

/// Export formats this build can write (HEIF needs Apple's encoder).
enum Formats {
    static let available: [ExportFormat] = [.dng, .tiff16, .tiff16P3, .tiff32, .exr, .jpeg, .dngMosaic]
    static func parse(_ names: [String]) -> [ExportFormat]? {
        var out = [ExportFormat]()
        for n in names {
            guard let f = ExportFormat(rawValue: n), available.contains(f) else { return nil }
            if !out.contains(f) { out.append(f) }
        }
        return available.filter { out.contains($0) }
    }
}

/// Everything a worker needs to run one job (written by the server as job.json).
struct JobSpec: Codable, Sendable {
    var id: String
    /// "merge", or "export" for writing more formats of an earlier merge.
    var kind: String
    /// The merge an export belongs to.
    var parent: String?
    var title: String
    /// The library burst it came from ("folder/first frame"), for linking results to bursts.
    var burst: String?
    /// Library thumbnail of the first frame (lists show it until the merge has its own).
    var cover: String?
    /// Library-relative folder of the burst ("" = the library root).
    var folder: String
    /// Library-relative paths of the frames, in capture order.
    var files: [String]
    /// Absolute paths of the same files (resolved and checked by the server).
    var sources: [String]
    /// Library-relative path of the chosen reference (nil: Lenticular picks).
    var reference: String?
    var options: MergeOptions
    var formats: [String]
    /// Absolute folder the exports go to.
    var outputDir: String
    var useGPU: Bool
    /// Viewer tiles and the before/after (not needed for an export).
    var previews: Bool
}

/// One line of a worker's stdout.
struct WorkerMessage: Codable, Sendable {
    /// progress, frame, log, warning, engine, file, done, error, selftest
    var t: String
    var stage: String? = nil
    var f: Double? = nil
    var d: String? = nil
    var i: Int? = nil
    var state: String? = nil
    var msg: String? = nil
    var file: ScannedFile? = nil
    var gpu: GPUReport? = nil
}

/// What a scan learned about one RAW file.
struct ScannedFile: Codable, Sendable {
    var name: String
    var size: Int64
    var mtime: Double
    var info: FrameInfo?
    /// Scene fingerprint (48×32, 16-bit, base64) for grouping.
    var sig: String?
    /// Thumbnail file name in the thumbnail cache.
    var thumb: String?
    var error: String?
}

/// The GPU check: whether there is an NVIDIA GPU, and whether its merge matches the CPU's.
struct GPUReport: Codable, Sendable {
    var available = false
    var passed = false
    var device: String? = nil
    var memoryMB: Int? = nil
    var computeCapability: String? = nil
    var driver: String? = nil
    var nvrtc: String? = nil
    var detail = ""
    var gpuMilliseconds: Double? = nil
    var cpuMilliseconds: Double? = nil
    var checked = Date()
}

/// A file a merge wrote.
struct OutputFile: Codable, Sendable {
    var name: String
    var path: String
    var format: String
    var bytes: Int64
}

/// Viewer tile pyramid of a result.
struct TileInfo: Codable, Sendable {
    var size: Int
    var levels: Int
    var width: Int
    var height: Int
    var kinds: [String]
}

/// What a finished merge reports (report.json in the job folder).
struct MergeReport: Codable, Sendable {
    var width: Int
    var height: Int
    var sourceWidth: Int
    var sourceHeight: Int
    var scale: Double
    var advisorScale: Double
    var frames: [FrameReport]
    var inputs: [String]
    var mergedFrameCount: Int
    var referenceIndex: Int
    var referenceName: String
    var quality: QualityReport
    var warnings: [String]
    var notes: [String]
    var engine: String
    var timings: [String: Double]
    var handShake: String
    var elapsed: Double
    var outputs: [OutputFile]
    var tiles: TileInfo?
    var trust: Bool
    /// The most detailed spot, normalised upright display coordinates.
    var best: [Double]
    var camera: String
    var lens: String
    var captureTime: Date?
    var sharpening: String
    var crop: String
}

/// Shared JSON coding: ISO dates on the wire.
enum JSON {
    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys]
        return e
    }()
    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()
    static func encode<T: Encodable>(_ v: T) throws -> Data { try encoder.encode(v) }
    static func decode<T: Decodable>(_ t: T.Type, _ data: Data) throws -> T { try decoder.decode(t, from: data) }

    /// Writes atomically (a crash mid-write never leaves half a file).
    static func write<T: Encodable>(_ v: T, to url: URL) throws {
        let data = try encode(v)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }
    static func read<T: Decodable>(_ t: T.Type, from url: URL) throws -> T {
        try decode(t, try Data(contentsOf: url))
    }
}

/// The scene fingerprint, stored compactly.
enum SignatureCoding {
    static func encode(_ s: SceneSignature) -> String {
        var bytes = [UInt8]()
        bytes.reserveCapacity(s.pixels.count * 2)
        for v in s.pixels {
            let q = UInt16(max(0, min(65535, (v * 65535).rounded())))
            bytes.append(UInt8(q & 0xff)); bytes.append(UInt8(q >> 8))
        }
        return Data(bytes).base64EncodedString()
    }
    static func decode(_ s: String) -> SceneSignature? {
        guard let d = Data(base64Encoded: s), d.count == SceneSignature.width * SceneSignature.height * 2 else { return nil }
        var px = [Float](repeating: 0, count: d.count / 2)
        d.withUnsafeBytes { raw in
            let b = raw.bindMemory(to: UInt8.self)
            for i in 0..<px.count { px[i] = Float(UInt16(b[2 * i]) | UInt16(b[2 * i + 1]) << 8) / 65535 }
        }
        return SceneSignature(pixels: px)
    }
}
