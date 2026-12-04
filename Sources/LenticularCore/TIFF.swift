import Foundation

/// A streaming little-endian TIFF / BigTIFF writer (also the container for DNG). Pixel data goes
/// straight to disk strip by strip, so a 400-megapixel float image never has to exist twice in memory.
public final class TIFFWriter {
    public enum FieldType: UInt16 {
        case byte = 1, ascii = 2, short = 3, long = 4, rational = 5, undefined = 7, srational = 10, float = 11, double = 12, long8 = 16
        var size: Int {
            switch self {
            case .byte, .ascii, .undefined: return 1
            case .short: return 2
            case .long, .float: return 4
            case .rational, .srational, .double, .long8: return 8
            }
        }
    }

    public struct Entry {
        public var tag: UInt16
        public var type: FieldType
        public var count: Int
        public var payload: Data

        public static func short(_ tag: UInt16, _ v: [UInt16]) -> Entry {
            var d = Data(capacity: v.count * 2)
            for x in v { d.appendLE(x) }
            return Entry(tag: tag, type: .short, count: v.count, payload: d)
        }
        public static func long(_ tag: UInt16, _ v: [UInt32]) -> Entry {
            var d = Data(capacity: v.count * 4)
            for x in v { d.appendLE(x) }
            return Entry(tag: tag, type: .long, count: v.count, payload: d)
        }
        public static func long8(_ tag: UInt16, _ v: [UInt64]) -> Entry {
            var d = Data(capacity: v.count * 8)
            for x in v { d.appendLE(x) }
            return Entry(tag: tag, type: .long8, count: v.count, payload: d)
        }
        public static func rational(_ tag: UInt16, _ v: [Double]) -> Entry {
            var d = Data(capacity: v.count * 8)
            for x in v {
                let (n, den) = TIFFWriter.unsignedRational(x)
                d.appendLE(n); d.appendLE(den)
            }
            return Entry(tag: tag, type: .rational, count: v.count, payload: d)
        }
        public static func srational(_ tag: UInt16, _ v: [Double]) -> Entry {
            var d = Data(capacity: v.count * 8)
            for x in v {
                let den: Int32 = 1_000_000
                let n = Int32(max(-2_000_000_000, min(2_000_000_000, (x * Double(den)).rounded())))
                d.appendLE(UInt32(bitPattern: n)); d.appendLE(UInt32(bitPattern: den))
            }
            return Entry(tag: tag, type: .srational, count: v.count, payload: d)
        }
        public static func ascii(_ tag: UInt16, _ s: String) -> Entry {
            var d = Data(s.utf8.map { $0 < 128 ? $0 : UInt8(ascii: "?") })
            d.append(0)
            return Entry(tag: tag, type: .ascii, count: d.count, payload: d)
        }
        public static func bytes(_ tag: UInt16, _ b: [UInt8], type: FieldType = .byte) -> Entry {
            Entry(tag: tag, type: type, count: b.count, payload: Data(b))
        }
        public static func data(_ tag: UInt16, _ d: Data, type: FieldType = .undefined) -> Entry {
            Entry(tag: tag, type: type, count: d.count, payload: d)
        }
        public static func double(_ tag: UInt16, _ v: [Double]) -> Entry {
            var d = Data(capacity: v.count * 8)
            for x in v { d.appendLE(x.bitPattern) }
            return Entry(tag: tag, type: .double, count: v.count, payload: d)
        }
    }

    static func unsignedRational(_ x: Double) -> (UInt32, UInt32) {
        guard x.isFinite, x > 0 else { return (0, 1) }
        if x >= 1 {
            let den: UInt32 = x < 4000 ? 10000 : 1
            return (UInt32(min(Double(UInt32.max), (x * Double(den)).rounded())), den)
        }
        // small values (exposure times): 1/n when close
        let inv = 1 / x
        if abs(inv - inv.rounded()) < 1e-3 * inv { return (1, UInt32(inv.rounded())) }
        return (UInt32((x * 1_000_000).rounded()), 1_000_000)
    }

    public let bigTIFF: Bool
    let handle: FileHandle
    let url: URL
    private(set) var position: UInt64 = 0
    private var buffer = Data()

    public init(url: URL, bigTIFF: Bool) throws {
        self.url = url
        self.bigTIFF = bigTIFF
        FileManager.default.createFile(atPath: url.path, contents: nil)
        guard let h = FileHandle(forWritingAtPath: url.path) else {
            throw CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: url.path])
        }
        handle = h
        var header = Data()
        header.append(contentsOf: [0x49, 0x49])            // "II"
        if bigTIFF {
            header.appendLE(UInt16(43)); header.appendLE(UInt16(8)); header.appendLE(UInt16(0))
            header.appendLE(UInt64(0))                     // first IFD, patched in finish()
        } else {
            header.appendLE(UInt16(42))
            header.appendLE(UInt32(0))
        }
        try write(header)
    }

    func write(_ d: Data) throws {
        buffer.append(d)
        position += UInt64(d.count)
        if buffer.count > 8 << 20 { try flush() }
    }

    func flush() throws {
        guard !buffer.isEmpty else { return }
        try handle.write(contentsOf: buffer)
        buffer.removeAll(keepingCapacity: true)
    }

    func align() throws {
        let a: UInt64 = bigTIFF ? 8 : 2
        let pad = (a - position % a) % a
        if pad > 0 { try write(Data(count: Int(pad))) }
    }

    /// Writes raw bytes (e.g. a preview) and returns their offset.
    @discardableResult
    public func writeBlob(_ d: Data) throws -> UInt64 {
        try align()
        let off = position
        try write(d)
        return off
    }

    /// Streams an image as strips: `produce(rows)` returns the bytes of those rows.
    public func writeStrips(height: Int, bytesPerRow: Int, produce: (Range<Int>) -> Data) throws -> (rowsPerStrip: Int, offsets: [UInt64], counts: [UInt64]) {
        let rowsPerStrip = max(1, min(height, (1 << 20) / max(1, bytesPerRow)))
        var offsets = [UInt64](), counts = [UInt64]()
        var y = 0
        try align()
        while y < height {
            let rows = y..<min(height, y + rowsPerStrip)
            let d = produce(rows)
            offsets.append(position)
            counts.append(UInt64(d.count))
            try write(d)
            y = rows.upperBound
        }
        return (rowsPerStrip, offsets, counts)
    }

    /// Strip offset / byte count entries in the right integer width for this file.
    public func stripEntries(rowsPerStrip: Int, offsets: [UInt64], counts: [UInt64]) -> [Entry] {
        if bigTIFF {
            return [.long8(273, offsets), .long(278, [UInt32(rowsPerStrip)]), .long8(279, counts)]
        }
        return [.long(273, offsets.map { UInt32($0) }), .long(278, [UInt32(rowsPerStrip)]), .long(279, counts.map { UInt32($0) })]
    }

    /// Writes an IFD (entries sorted by tag; out-of-line values first) and returns its offset.
    public func writeIFD(_ entries: [Entry], next: UInt64 = 0) throws -> UInt64 {
        let sorted = entries.sorted { $0.tag < $1.tag }
        let inlineLimit = bigTIFF ? 8 : 4
        var valueOffsets = [Int: UInt64]()
        for (i, e) in sorted.enumerated() where e.payload.count > inlineLimit {
            try align()
            valueOffsets[i] = position
            try write(e.payload)
        }
        try align()
        let ifdOffset = position
        var d = Data()
        if bigTIFF { d.appendLE(UInt64(sorted.count)) } else { d.appendLE(UInt16(sorted.count)) }
        for (i, e) in sorted.enumerated() {
            d.appendLE(e.tag)
            d.appendLE(e.type.rawValue)
            if bigTIFF { d.appendLE(UInt64(e.count)) } else { d.appendLE(UInt32(e.count)) }
            if let off = valueOffsets[i] {
                if bigTIFF { d.appendLE(off) } else { d.appendLE(UInt32(off)) }
            } else {
                var v = e.payload
                v.append(Data(count: inlineLimit - v.count))
                d.append(v)
            }
        }
        if bigTIFF { d.appendLE(next) } else { d.appendLE(UInt32(next)) }
        try write(d)
        return ifdOffset
    }

    public func finish(firstIFD: UInt64) throws {
        try flush()
        try handle.seek(toOffset: bigTIFF ? 8 : 4)
        var d = Data()
        if bigTIFF { d.appendLE(firstIFD) } else { d.appendLE(UInt32(firstIFD)) }
        try handle.write(contentsOf: d)
        try handle.close()
    }

    /// Whether `bytes` of pixel data (plus slack) need BigTIFF.
    public static func needsBigTIFF(pixelBytes: Int) -> Bool { pixelBytes > 3_900_000_000 }
}

extension Data {
    @inlinable mutating func appendLE<T: FixedWidthInteger>(_ v: T) {
        var x = v.littleEndian
        Swift.withUnsafeBytes(of: &x) { append(contentsOf: $0) }
    }
}
