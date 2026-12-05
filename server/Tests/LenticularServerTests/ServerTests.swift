import Foundation
import LenticularCore
@testable import LenticularServer
import XCTest

final class ServerTests: XCTestCase {
    func testPathNormalisation() {
        XCTAssertEqual(LibraryPath.normalize(""), "")
        XCTAssertEqual(LibraryPath.normalize("/a//b/./c/"), "a/b/c")
        XCTAssertEqual(LibraryPath.normalize("2024/May trip/IMG 1.CR3"), "2024/May trip/IMG 1.CR3")
        XCTAssertNil(LibraryPath.normalize("../etc/passwd"))
        XCTAssertNil(LibraryPath.normalize("a/../../b"))
        XCTAssertNil(LibraryPath.normalize("a/\u{0}b"))
        XCTAssertNil(LibraryPath.normalize("a\nb"))
        XCTAssertNil(LibraryPath.normalize(String(repeating: "x", count: 5000)))
        XCTAssertEqual(LibraryPath.normalize("..."), "...")      // a legal (if odd) name
    }

    func testResolveStaysInsideTheLibrary() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("lib-\(UUID().uuidString)")
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("out-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("2024/05"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: outside) }
        try Data().write(to: root.appendingPathComponent("2024/05/a.cr3"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("escape"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("inside"), withDestinationURL: root.appendingPathComponent("2024"))
        XCTAssertNotNil(LibraryPath.resolve("2024/05/a.cr3", root: root))
        XCTAssertNil(LibraryPath.resolve("escape", root: root))
        XCTAssertNil(LibraryPath.resolve("escape/x", root: root))
        XCTAssertNotNil(LibraryPath.resolve("inside/05", root: root))
        XCTAssertNil(LibraryPath.resolve("../x", root: root))
        // paths from another container's point of view
        XCTAssertEqual(LibraryPath.fromExternal(root.path + "/2024/05/a.cr3", root: root), "2024/05/a.cr3")
        XCTAssertEqual(LibraryPath.fromExternal("/mnt/user/Photos/2024/05/a.cr3", root: root), "2024/05/a.cr3")
        XCTAssertEqual(LibraryPath.fromExternal("/data/2024/05/a.cr3", root: root), "2024/05/a.cr3")
        XCTAssertNil(LibraryPath.fromExternal("/data/2024/05/missing.cr3", root: root))
        XCTAssertNil(LibraryPath.fromExternal("/etc/passwd", root: root))
        XCTAssertEqual(LibraryPath.fromExternal("2024/05/a.cr3", root: root), "2024/05/a.cr3")
        XCTAssertEqual(LibraryPath.fromExternal("Raw/2024/05/a.cr3", root: root), "2024/05/a.cr3")     // the other app's root is a level up
        XCTAssertEqual(LibraryPath.fromExternal("05/a.cr3", root: root), "2024/05/a.cr3")              // … or a level down
        XCTAssertEqual(LibraryPath.fromExternal("nope/x.cr3", root: root), "nope/x.cr3")              // not found: as given (reported later)
        XCTAssertNil(LibraryPath.fromExternal("../x.cr3", root: root))
    }

    func testRanges() {
        XCTAssertEqual(API.parseRange("bytes=0-99", size: 1000), 0...99)
        XCTAssertEqual(API.parseRange("bytes=900-", size: 1000), 900...999)
        XCTAssertEqual(API.parseRange("bytes=-100", size: 1000), 900...999)
        XCTAssertEqual(API.parseRange("bytes=0-5000", size: 1000), 0...999)
        XCTAssertNil(API.parseRange("bytes=1000-", size: 1000))
        XCTAssertNil(API.parseRange("bytes=5-1", size: 1000))
        XCTAssertNil(API.parseRange("bytes=0-1,4-5", size: 1000))
        XCTAssertNil(API.parseRange("items=0-1", size: 1000))
        XCTAssertNil(API.parseRange("bytes=-0", size: 1000))
        XCTAssertNil(API.parseRange("bytes=abc-", size: 1000))
    }

    func testTileNames() {
        XCTAssertTrue(API.validTile("0_0.jpg"))
        XCTAssertTrue(API.validTile("12_3.jpg"))
        XCTAssertFalse(API.validTile("../0_0.jpg"))
        XCTAssertFalse(API.validTile("0_0.png"))
        XCTAssertFalse(API.validTile("0-0.jpg"))
        XCTAssertFalse(API.validTile("_0.jpg"))
        XCTAssertFalse(API.validTile("1_2_3.jpg"))
        XCTAssertTrue(API.validID("20261204-101010-ab12"))
        XCTAssertFalse(API.validID("../x"))
        XCTAssertFalse(API.validID(""))
    }

    func testOptionsDecodeLeniently() throws {
        let o = try JSONDecoder().decode(MergeOptions.self, from: Data(#"{"scale":"2"}"#.utf8))
        XCTAssertEqual(o.scale, "2")
        XCTAssertEqual(o.sharpen, "natural")
        XCTAssertNil(o.problem)
        let bad = try JSONDecoder().decode(MergeOptions.self, from: Data(#"{"scale":"9","crop":"7:3"}"#.utf8))
        XCTAssertNotNil(bad.problem)
        XCTAssertEqual(MergeOptions().aspect(frameAspect: 1.5), 1.5)
        var p = MergeOptions(); p.crop = "4:3"
        XCTAssertEqual(p.aspect(frameAspect: 2.0 / 3)!, 3.0 / 4, accuracy: 1e-9)       // portrait frame
        XCTAssertNil(Formats.parse(["heic"]))
        XCTAssertEqual(Formats.parse(["jpeg", "dng", "dng"]), [.dng, .jpeg])
        // the long-exposure option: off unless asked for, and carried into the engine's settings
        XCTAssertFalse(o.smoothMotion)
        XCTAssertFalse(o.stackSettings(first: nil).smoothMotion)
        let smooth = try JSONDecoder().decode(MergeOptions.self, from: Data(#"{"smoothMotion":true}"#.utf8))
        XCTAssertTrue(smooth.stackSettings(first: nil).smoothMotion)
    }

    func testJPEGRoundTripAndOrientation() throws {
        var p = Pixels(width: 40, height: 20, channels: 3)
        for y in 0..<20 { for x in 0..<40 { let i = (y * 40 + x) * 3; p.data[i] = UInt8(x * 6); p.data[i + 1] = UInt8(y * 12); p.data[i + 2] = 128 } }
        let data = try JPEG.encode(p, quality: 95, chroma444: true)
        let back = try JPEG.decode(data)
        XCTAssertEqual(back.width, 40); XCTAssertEqual(back.height, 20)
        XCTAssertLessThan(abs(Int(back.data[(10 * 40 + 30) * 3]) - 180), 8)
        // orientation 6 (rotate 90° clockwise): the top-left pixel ends up top-right
        let r = PixelOps.upright(p, orientation: 6)
        XCTAssertEqual(r.width, 20); XCTAssertEqual(r.height, 40)
        XCTAssertEqual(Array(r.data[(0 * 20 + 19) * 3..<(0 * 20 + 19) * 3 + 3]), Array(p.data[0..<3]))
        for o in 1...8 {
            let u = PixelOps.upright(p, orientation: o)
            XCTAssertEqual(u.data.count, p.data.count)
            XCTAssertEqual(Set(u.data).count > 1, true)
        }
        XCTAssertThrowsError(try JPEG.decode(Data([0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3])))
        XCTAssertThrowsError(try JPEG.decode(Data((0..<5000).map { UInt8($0 & 0xff) })))
        let small = PixelOps.fit(p, longSide: 10)
        XCTAssertEqual(small.width, 10); XCTAssertEqual(small.height, 5)
    }

    func testEXIFBlockIsReadableJPEG() throws {
        var info = FrameInfo(id: "x", fileName: "x.cr3")
        info.make = "Canon"; info.model = "EOS R"; info.lens = "EF16-35mm"; info.iso = 400; info.exposureTime = 1.0 / 250
        info.fNumber = 5.6; info.focalLength = 27; info.orientation = 6; info.captureTime = Date(timeIntervalSince1970: 1_700_000_000)
        let jpeg = try JPEG.encode(Pixels(width: 16, height: 16, channels: 3), quality: 90)
        let out = EXIF.insert(EXIF.make(info: info, software: "Lenticular test"), into: jpeg)
        XCTAssertGreaterThan(out.count, jpeg.count)
        XCTAssertNoThrow(try JPEG.decode(out))
        let bytes = [UInt8](out)
        XCTAssertNotNil(bytes.firstRange(of: Array("Exif".utf8)))
        XCTAssertNotNil(bytes.firstRange(of: Array("EOS R".utf8)))
        XCTAssertNotNil(bytes.firstRange(of: Array("EF16-35mm".utf8)))
    }

    func testSignatureCoding() {
        let px = (0..<(SceneSignature.width * SceneSignature.height)).map { Float($0 % 97) / 96 }
        let s = SceneSignature(pixels: px)
        let back = SignatureCoding.decode(SignatureCoding.encode(s))!
        for i in 0..<px.count { XCTAssertEqual(back.pixels[i], px[i], accuracy: 1e-4) }
        XCTAssertNil(SignatureCoding.decode("not base64!"))
        XCTAssertNil(SignatureCoding.decode(Data([1, 2, 3]).base64EncodedString()))
    }

    func testSettingsValidation() throws {
        var s = ServerSettings()
        XCTAssertNil(s.problem)
        s.output = "elsewhere"
        XCTAssertNotNil(s.problem)
        s = ServerSettings(); s.keepViewers = 0
        XCTAssertNotNil(s.problem)
        s = ServerSettings(); s.formats = ["dng", "gif"]
        XCTAssertNotNil(s.problem)
        let partial = try JSONDecoder().decode(ServerSettings.self, from: Data(#"{"useGPU":false}"#.utf8))
        XCTAssertFalse(partial.useGPU)
        XCTAssertEqual(partial.formats, ["dng", "jpeg"])
    }
}
