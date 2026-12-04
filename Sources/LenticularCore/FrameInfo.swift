import Foundation

/// What we know about one RAW file.
public struct FrameInfo: Codable, Sendable, Identifiable, Hashable {
    public var id: String                  // file path (or a synthetic name)
    public var fileName: String
    public var format: String = ""
    public var make: String = ""
    public var model: String = ""
    public var camera: String = ""
    public var serial: String = ""
    public var lens: String = ""
    public var captureTime: Date?
    public var iso: Double?
    public var exposureTime: Double?
    public var fNumber: Double?
    public var focalLength: Double?
    public var width: Int = 0              // mosaic (active crop) size
    public var height: Int = 0
    public var orientation: Int = 1
    public var cfa: [UInt8] = [0, 1, 1, 2]
    public var whiteBalance: [Float] = [1, 1, 1]
    /// XYZ (D65) -> camera. Defaults to a neutral "camera" whose RGB is linear sRGB (synthetic data, unknown cameras).
    public var xyzToCamera: [Double] = ColorSpace.sRGB.toXYZ.inverse!.m
    public var whiteLevel: Int = 0
    public var blackLevel: Double = 0
    public var isFullRaw: Bool = true      // false for sRAW / mRAW and other non-mosaic files

    public init(id: String, fileName: String) {
        self.id = id
        self.fileName = fileName
    }

    public var color: CameraColor {
        CameraColor(xyzToCamera: Matrix3(xyzToCamera.count == 9 ? xyzToCamera : Matrix3.identity.m), whiteBalance: whiteBalance)
    }

    public var exposureLabel: String {
        var parts = [String]()
        if let t = exposureTime {
            parts.append(t >= 0.5 ? String(format: "%.1fs", t) : "1/\(Int((1 / t).rounded()))")
        }
        if let f = fNumber { parts.append(String(format: "f/%.1f", f)) }
        if let i = iso { parts.append("ISO \(Int(i))") }
        if let fl = focalLength { parts.append("\(Int(fl.rounded()))mm") }
        return parts.joined(separator: " · ")
    }
}
