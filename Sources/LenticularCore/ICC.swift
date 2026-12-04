import Foundation

/// Minimal ICC v2.1 matrix/TRC display profiles, so exported TIFFs carry their colour space
/// everywhere (no platform colour APIs needed).
public enum ICCProfile {
    public enum Curve: Sendable {
        case linear
        case gamma(Double)
        case sRGB
    }

    /// The usual transfer curve for each space: sRGB-style for sRGB/Display P3, 1.8 for ProPhoto
    /// (ROMM), sRGB-style for Rec.2020 (what editors expect in a still image).
    public static func standardCurve(_ space: ColorSpace) -> Curve {
        switch space {
        case .proPhoto: return .gamma(1.8)
        default: return .sRGB
        }
    }

    public static func name(_ space: ColorSpace, curve: Curve) -> String {
        let base: String
        switch space {
        case .sRGB: base = "sRGB"
        case .displayP3: base = "Display P3"
        case .proPhoto: base = "ProPhoto RGB"
        case .rec2020: base = "Rec. 2020"
        }
        if case .linear = curve { return base + " (linear)" }
        return base
    }

    public static func data(_ space: ColorSpace, curve: Curve) -> Data {
        // colourants adapted to D50 (Bradford), media white point as the space's own white
        var m = space.toXYZ
        if !space.isD50 { m = CameraColor.bradfordD65toD50 * space.toXYZ }
        let white: (Double, Double, Double) = space.isD50 ? (0.96422, 1.0, 0.82521) : (0.95047, 1.0, 1.08883)
        let desc = "Lenticular " + name(space, curve: curve)

        var tags: [(String, Data)] = []
        tags.append(("desc", textDescription(desc)))
        tags.append(("cprt", text("No copyright, use freely")))
        tags.append(("wtpt", xyz(white.0, white.1, white.2)))
        tags.append(("rXYZ", xyz(m.m[0], m.m[3], m.m[6])))
        tags.append(("gXYZ", xyz(m.m[1], m.m[4], m.m[7])))
        tags.append(("bXYZ", xyz(m.m[2], m.m[5], m.m[8])))
        let trc = curveData(curve)
        tags.append(("rTRC", trc)); tags.append(("gTRC", trc)); tags.append(("bTRC", trc))

        let headerSize = 128
        let tableSize = 4 + 12 * tags.count
        var offset = headerSize + tableSize
        var table = Data()
        table.appendBE(UInt32(tags.count))
        var body = Data()
        var sharedTRCOffset: Int? = nil
        for (sig, d) in tags {
            if sig.hasSuffix("TRC"), let shared = sharedTRCOffset {
                table.append(Data(sig.utf8)); table.appendBE(UInt32(shared)); table.appendBE(UInt32(d.count))
                continue
            }
            table.append(Data(sig.utf8)); table.appendBE(UInt32(offset)); table.appendBE(UInt32(d.count))
            if sig.hasSuffix("TRC") { sharedTRCOffset = offset }
            var padded = d
            while padded.count % 4 != 0 { padded.append(0) }
            body.append(padded)
            offset += padded.count
        }
        let total = headerSize + tableSize + body.count
        var h = Data()
        h.appendBE(UInt32(total))
        h.append(Data("lent".utf8))                 // preferred CMM
        h.appendBE(UInt32(0x0210_0000))             // version 2.1
        h.append(Data("mntr".utf8))
        h.append(Data("RGB ".utf8))
        h.append(Data("XYZ ".utf8))
        h.append(contentsOf: [UInt8](repeating: 0, count: 12))   // date (zero = unspecified)
        h.append(Data("acsp".utf8))
        h.append(Data("APPL".utf8))
        h.appendBE(UInt32(0))                        // flags
        h.appendBE(UInt32(0)); h.appendBE(UInt32(0)) // manufacturer, model
        h.append(contentsOf: [UInt8](repeating: 0, count: 8))    // attributes
        h.appendBE(UInt32(0))                        // perceptual
        h.append(s15(0.9642)); h.append(s15(1.0)); h.append(s15(0.8249))
        h.append(Data("lent".utf8))                  // creator
        h.append(contentsOf: [UInt8](repeating: 0, count: 16))   // profile ID
        h.append(contentsOf: [UInt8](repeating: 0, count: 28))   // reserved
        precondition(h.count == 128)
        return h + table + body
    }

    static func s15(_ v: Double) -> Data {
        var d = Data()
        d.appendBE(UInt32(bitPattern: Int32((v * 65536).rounded())))
        return d
    }

    static func xyz(_ x: Double, _ y: Double, _ z: Double) -> Data {
        var d = Data("XYZ ".utf8)
        d.appendBE(UInt32(0))
        d.append(s15(x)); d.append(s15(y)); d.append(s15(z))
        return d
    }

    static func text(_ s: String) -> Data {
        var d = Data("text".utf8)
        d.appendBE(UInt32(0))
        d.append(Data(s.utf8)); d.append(0)
        return d
    }

    static func textDescription(_ s: String) -> Data {
        var d = Data("desc".utf8)
        d.appendBE(UInt32(0))
        let ascii = Data(s.utf8) + Data([0])
        d.appendBE(UInt32(ascii.count))
        d.append(ascii)
        d.appendBE(UInt32(0)); d.appendBE(UInt32(0))     // unicode language + count
        d.appendBE(UInt16(0)); d.append(0)               // scriptcode code + count
        d.append(contentsOf: [UInt8](repeating: 0, count: 67))
        return d
    }

    static func curveData(_ c: Curve) -> Data {
        var d = Data("curv".utf8)
        d.appendBE(UInt32(0))
        switch c {
        case .linear:
            d.appendBE(UInt32(0))
        case .gamma(let g):
            d.appendBE(UInt32(1))
            d.appendBE(UInt16((g * 256).rounded()))
        case .sRGB:
            let n = 1024
            d.appendBE(UInt32(n))
            for i in 0..<n {
                let x = Double(i) / Double(n - 1)
                let y = x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
                d.appendBE(UInt16((y * 65535).rounded()))
            }
        }
        return d
    }

    /// Encodes a linear value with `curve` (the inverse of the profile's TRC).
    @inlinable public static func encode(_ x: Float, _ curve: Curve) -> Float {
        let v = max(0, x)
        switch curve {
        case .linear: return v
        case .gamma(let g):
            return pow(v, Float(1 / g))      // a pure power law, exactly what the profile's curve says
        case .sRGB:
            return v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1 / 2.4) - 0.055
        }
    }
}

extension Data {
    @inlinable mutating func appendBE<T: FixedWidthInteger>(_ v: T) {
        var x = v.bigEndian
        Swift.withUnsafeBytes(of: &x) { append(contentsOf: $0) }
    }
}
