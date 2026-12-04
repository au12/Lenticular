import XCTest
@testable import LenticularCore

/// Just enough TIFF reading to check what the writers produce.
struct MiniTIFF {
    let data: Data
    let big: Bool
    init(_ d: Data) { data = d; big = d[2] == 43 }
    func u16(_ o: Int) -> Int { Int(data[o]) | Int(data[o + 1]) << 8 }
    func u32(_ o: Int) -> Int { u16(o) | u16(o + 2) << 16 }
    func u64(_ o: Int) -> Int { u32(o) | u32(o + 4) << 32 }
    var firstIFD: Int { big ? u64(8) : u32(4) }
    /// tag -> (type, count, value-or-offset position)
    func entries(_ ifd: Int) -> [Int: (type: Int, count: Int, valuePos: Int)] {
        var out = [Int: (Int, Int, Int)]()
        let n = big ? u64(ifd) : u16(ifd)
        let start = ifd + (big ? 8 : 2), size = big ? 20 : 12
        for i in 0..<n {
            let e = start + i * size
            let tag = u16(e), type = u16(e + 2), count = big ? u64(e + 4) : u32(e + 4)
            let unit = [1: 1, 2: 1, 3: 2, 4: 4, 5: 8, 7: 1, 10: 8, 11: 4, 12: 8, 16: 8][type] ?? 1
            let inline = unit * count <= (big ? 8 : 4)
            let pos = e + (big ? 12 : 8)
            out[tag] = (type, count, inline ? pos : (big ? u64(pos) : u32(pos)))
        }
        return out
    }
    func value(_ e: (type: Int, count: Int, valuePos: Int), _ i: Int = 0) -> Int {
        switch e.type {
        case 3: return u16(e.valuePos + 2 * i)
        case 4: return u32(e.valuePos + 4 * i)
        case 16: return u64(e.valuePos + 8 * i)
        default: return Int(data[e.valuePos + i])
        }
    }
}

final class WriterTests: XCTestCase {
    var dir: URL!

    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("lenticular-tests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    func gradient(_ w: Int, _ h: Int) -> RGBImage {
        var img = RGBImage(width: w, height: h)
        for y in 0..<h { for x in 0..<w {
            let i = (y * w + x) * 3
            img.data[i] = Float(x) / Float(w); img.data[i + 1] = Float(y) / Float(h); img.data[i + 2] = 0.25
        } }
        return img
    }

    func context() -> ExportContext {
        var info = FrameInfo(id: "x", fileName: "IMG_0001.CR3")
        info.make = "Canon"; info.model = "Canon EOS R6"; info.camera = "Canon EOS R6"
        info.exposureTime = 1.0 / 200; info.fNumber = 8; info.iso = 100; info.focalLength = 50; info.orientation = 6
        info.captureTime = Date(timeIntervalSince1970: 1_700_000_000)
        return ExportContext(software: "Lenticular test", referenceInfo: info,
                             color: CameraColor(xyzToCamera: ColorSpace.sRGB.toXYZ.inverse!, whiteBalance: [2, 1, 1.5]),
                             sourceFiles: ["IMG_0001.CR3", "IMG_0002.CR3"], mergedFrames: 2, scale: 2, quality: 90)
    }

    func testTIFF16() throws {
        let url = dir.appendingPathComponent("a.tif")
        try Exporter.write(gradient(64, 40), format: .tiff16, context: context(), to: url)
        let t = MiniTIFF(try Data(contentsOf: url))
        XCTAssertEqual(t.data[0], 0x49)
        XCTAssertEqual(t.u16(2), 42)
        let e = t.entries(t.firstIFD)
        XCTAssertEqual(t.value(e[256]!), 64)
        XCTAssertEqual(t.value(e[257]!), 40)
        XCTAssertEqual(t.value(e[258]!), 16)
        XCTAssertEqual(t.value(e[277]!), 3)
        XCTAssertEqual(t.value(e[274]!), 6)
        XCTAssertNotNil(e[34675], "ICC profile")
        XCTAssertNotNil(e[34665], "EXIF IFD")
        XCTAssertNotNil(e[700], "XMP")
        // total strip bytes = pixels × 3 × 2
        let counts = e[279]!
        var total = 0
        for i in 0..<counts.count { total += t.value(counts, i) }
        XCTAssertEqual(total, 64 * 40 * 6)
        // the ICC profile parses as one
        let icc = e[34675]!
        XCTAssertEqual(String(data: t.data.subdata(in: (icc.valuePos + 36)..<(icc.valuePos + 40)), encoding: .ascii), "acsp")
    }

    func testTIFF32Float() throws {
        let url = dir.appendingPathComponent("b.tif")
        try Exporter.write(gradient(32, 20), format: .tiff32, context: context(), to: url)
        let t = MiniTIFF(try Data(contentsOf: url))
        let e = t.entries(t.firstIFD)
        XCTAssertEqual(t.value(e[258]!), 32)
        XCTAssertEqual(t.value(e[339]!), 3)
    }

    func testLinearDNG() throws {
        let url = dir.appendingPathComponent("c.dng")
        try Exporter.write(gradient(80, 60), format: .dng, context: context(), to: url)
        let t = MiniTIFF(try Data(contentsOf: url))
        let ifd0 = t.entries(t.firstIFD)
        XCTAssertNotNil(ifd0[50706], "DNGVersion")
        XCTAssertNotNil(ifd0[50721], "ColorMatrix1")
        XCTAssertNotNil(ifd0[50728], "AsShotNeutral")
        XCTAssertEqual(t.value(ifd0[254]!), 1, "IFD0 is the thumbnail")
        let sub = t.value(ifd0[330]!)
        let raw = t.entries(sub)
        XCTAssertEqual(t.value(raw[262]!), 34892, "LinearRaw")
        XCTAssertEqual(t.value(raw[256]!), 80)
        XCTAssertEqual(t.value(raw[50717]!), 65535)
    }

    func testMosaicDNG() throws {
        let url = dir.appendingPathComponent("d.dng")
        try Exporter.write(gradient(40, 30), format: .dngMosaic, context: context(), to: url)
        let t = MiniTIFF(try Data(contentsOf: url))
        let raw = t.entries(t.value(t.entries(t.firstIFD)[330]!))
        XCTAssertEqual(t.value(raw[262]!), 32803, "CFA")
        XCTAssertEqual(t.value(raw[277]!), 1)
        XCTAssertNotNil(raw[33422], "CFAPattern")
    }

    func testEXR() throws {
        let url = dir.appendingPathComponent("e.exr")
        try Exporter.write(gradient(30, 20), format: .exr, context: context(), to: url)
        let d = try Data(contentsOf: url)
        XCTAssertEqual(d.prefix(4), Data([0x76, 0x2f, 0x31, 0x01]))
        // header + offsets + 20 blocks of (8 + 30 × 3 × 2) bytes
        XCTAssertGreaterThan(d.count, 20 * (8 + 180))
    }

    func testFileNames() {
        XCTAssertEqual(Exporter.fileName(base: "IMG_1", scale: 2, format: .dng), "IMG_1-lenticular-2x.dng")
        XCTAssertEqual(Exporter.fileName(base: "IMG_1", scale: 1.5, format: .tiff32), "IMG_1-lenticular-1.5x-float.tif")
    }
}
