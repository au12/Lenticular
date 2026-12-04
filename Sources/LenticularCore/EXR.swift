import Foundation

/// OpenEXR scanline writer: half-float RGB, uncompressed (every reader opens it; ZIP would save
/// about a third on disk but costs a lot of time at these sizes).
public enum EXRWriter {
    public static func write(width: Int, height: Int, chromaticities: [Double], to url: URL,
                             attributes: [String: String] = [:], row: @escaping (Int) -> [Float]) throws {
        var header = Data()
        header.appendLE(UInt32(20000630))            // magic
        header.appendLE(UInt32(2))                   // version 2, scanline, short names
        func attribute(_ name: String, _ type: String, _ value: Data) {
            header.append(Data(name.utf8)); header.append(0)
            header.append(Data(type.utf8)); header.append(0)
            header.appendLE(UInt32(value.count))
            header.append(value)
        }
        // channels, alphabetical: B, G, R (pixel type 1 = HALF)
        var ch = Data()
        for name in ["B", "G", "R"] {
            ch.append(Data(name.utf8)); ch.append(0)
            ch.appendLE(Int32(1))                    // HALF
            ch.append(contentsOf: [0, 0, 0, 0])      // pLinear + reserved
            ch.appendLE(Int32(1)); ch.appendLE(Int32(1))   // sampling
        }
        ch.append(0)
        attribute("channels", "chlist", ch)
        var chrom = Data()
        for c in chromaticities.prefix(8) { chrom.appendLE(Float(c).bitPattern) }
        attribute("chromaticities", "chromaticities", chrom)
        attribute("compression", "compression", Data([0]))
        var box = Data()
        box.appendLE(Int32(0)); box.appendLE(Int32(0)); box.appendLE(Int32(width - 1)); box.appendLE(Int32(height - 1))
        attribute("dataWindow", "box2i", box)
        attribute("displayWindow", "box2i", box)
        attribute("lineOrder", "lineOrder", Data([0]))
        var par = Data(); par.appendLE(Float(1).bitPattern)
        attribute("pixelAspectRatio", "float", par)
        var swc = Data(); swc.appendLE(Float(0).bitPattern); swc.appendLE(Float(0).bitPattern)
        attribute("screenWindowCenter", "v2f", swc)
        var sww = Data(); sww.appendLE(Float(1).bitPattern)
        attribute("screenWindowWidth", "float", sww)
        for (k, v) in attributes.sorted(by: { $0.key < $1.key }) {
            var s = Data(); s.append(Data(v.utf8))
            attribute(k, "string", s)
        }
        header.append(0)                             // end of header

        FileManager.default.createFile(atPath: url.path, contents: nil)
        guard let h = FileHandle(forWritingAtPath: url.path) else {
            throw CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: url.path])
        }
        defer { try? h.close() }
        try h.write(contentsOf: header)
        let lineBytes = width * 3 * 2
        let blockSize = 8 + lineBytes
        var table = Data(capacity: height * 8)
        let start = UInt64(header.count + height * 8)
        for y in 0..<height { table.appendLE(start + UInt64(y * blockSize)) }
        try h.write(contentsOf: table)
        // blocks of rows rendered in parallel, written in order
        let rowsPerBatch = max(1, (8 << 20) / blockSize)
        var y0 = 0
        while y0 < height {
            let n = min(rowsPerBatch, height - y0)
            var batch = [UInt8](repeating: 0, count: n * blockSize)
            batch.withUnsafeMutableBytes { raw in
                let base = raw.baseAddress!
                Parallel.bands(n, minBand: 2) { band in
                    for r in band {
                        let y = y0 + r
                        let px = row(y)
                        let blk = base + r * blockSize
                        blk.storeBytes(of: Int32(y).littleEndian, toByteOffset: 0, as: Int32.self)
                        blk.storeBytes(of: Int32(lineBytes).littleEndian, toByteOffset: 4, as: Int32.self)
                        let halves = (blk + 8).bindMemory(to: UInt16.self, capacity: width * 3)
                        var k = 0
                        for c in [2, 1, 0] {
                            for x in 0..<width {
                                let v = px[x * 3 + c]
                                halves[k] = Float16(v.isFinite ? max(-65504, min(65504, v)) : 0).bitPattern.littleEndian
                                k += 1
                            }
                        }
                    }
                }
            }
            try h.write(contentsOf: Data(batch))
            y0 += n
        }
    }
}
