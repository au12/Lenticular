import Foundation
#if canImport(Compression)
import Compression
#endif

/// A small zip writer (deflate where the Compression framework exists, stored elsewhere).
struct ZipWriter {
    private var data = Data()
    private var central = Data()
    private var count = 0

    mutating func add(name: String, contents: Data, date: Date = Date()) {
        let crc = CRC32.checksum(contents)
        var method: UInt16 = 0
        var payload = contents
        if let d = ZipWriter.deflate(contents), d.count < contents.count {
            method = 8
            payload = d
        }
        let (dosTime, dosDate) = ZipWriter.dos(date)
        let nameData = Data(name.utf8)
        let offset = UInt32(data.count)
        var h = Data()
        h.appendLE32(0x0403_4b50); h.appendLE16(20); h.appendLE16(0x0800); h.appendLE16(method)
        h.appendLE16(dosTime); h.appendLE16(dosDate); h.appendLE32(crc)
        h.appendLE32(UInt32(payload.count)); h.appendLE32(UInt32(contents.count))
        h.appendLE16(UInt16(nameData.count)); h.appendLE16(0)
        data.append(h); data.append(nameData); data.append(payload)
        var c = Data()
        c.appendLE32(0x0201_4b50); c.appendLE16(0x0314); c.appendLE16(20); c.appendLE16(0x0800); c.appendLE16(method)
        c.appendLE16(dosTime); c.appendLE16(dosDate); c.appendLE32(crc)
        c.appendLE32(UInt32(payload.count)); c.appendLE32(UInt32(contents.count))
        c.appendLE16(UInt16(nameData.count)); c.appendLE16(0); c.appendLE16(0); c.appendLE16(0); c.appendLE16(0)
        c.appendLE32(0o100644 << 16); c.appendLE32(offset)
        central.append(c); central.append(nameData)
        count += 1
    }

    func finish() -> Data {
        var out = data
        let cdOffset = UInt32(out.count)
        out.append(central)
        var e = Data()
        e.appendLE32(0x0605_4b50); e.appendLE16(0); e.appendLE16(0)
        e.appendLE16(UInt16(count)); e.appendLE16(UInt16(count))
        e.appendLE32(UInt32(central.count)); e.appendLE32(cdOffset); e.appendLE16(0)
        out.append(e)
        return out
    }

    static func dos(_ d: Date) -> (UInt16, UInt16) {
        let c = Calendar(identifier: .gregorian).dateComponents(in: .current, from: d)
        let hour: Int = c.hour ?? 0, minute: Int = c.minute ?? 0, second: Int = c.second ?? 0
        let year: Int = max(0, (c.year ?? 1980) - 1980), month: Int = c.month ?? 1, day: Int = c.day ?? 1
        let time: Int = (hour << 11) | (minute << 5) | (second / 2)
        let date: Int = (year << 9) | (month << 5) | day
        return (UInt16(truncatingIfNeeded: time), UInt16(truncatingIfNeeded: date))
    }

    static func deflate(_ input: Data) -> Data? {
        #if canImport(Compression)
        guard !input.isEmpty else { return nil }
        let capacity = input.count + input.count / 10 + 1024
        var out = Data(count: capacity)
        let n = out.withUnsafeMutableBytes { dst in
            input.withUnsafeBytes { src in
                compression_encode_buffer(dst.bindMemory(to: UInt8.self).baseAddress!, capacity,
                                          src.bindMemory(to: UInt8.self).baseAddress!, input.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard n > 0 else { return nil }
        out.count = n
        return out
        #else
        return nil
        #endif
    }
}

enum CRC32 {
    static let table: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }

    static func checksum(_ d: Data) -> UInt32 {
        var c: UInt32 = 0xFFFF_FFFF
        d.withUnsafeBytes { raw in
            for b in raw.bindMemory(to: UInt8.self) { c = table[Int((c ^ UInt32(b)) & 0xff)] ^ (c >> 8) }
        }
        return c ^ 0xFFFF_FFFF
    }
}

extension Data {
    mutating func appendLE16(_ v: UInt16) { var x = v.littleEndian; Swift.withUnsafeBytes(of: &x) { append(contentsOf: $0) } }
    mutating func appendLE32(_ v: UInt32) { var x = v.littleEndian; Swift.withUnsafeBytes(of: &x) { append(contentsOf: $0) } }
}
