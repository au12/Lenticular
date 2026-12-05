import Foundation
import LenticularCore

public enum ScaleChoice: String, CaseIterable, Identifiable, Codable, Sendable {
    case auto, x1, x15, x2
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .auto: return "Auto"
        case .x1: return "1×"
        case .x15: return "1.5×"
        case .x2: return "2×"
        }
    }
    public var value: Double? {
        switch self {
        case .auto: return nil
        case .x1: return 1
        case .x15: return 1.5
        case .x2: return 2
        }
    }
}

public enum AspectChoice: String, CaseIterable, Identifiable, Codable, Sendable {
    case original, free, r3x2, r4x3, r16x9, r5x4, r1x1
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .original: return "Same as camera"
        case .free: return "Largest area"
        case .r3x2: return "3:2"
        case .r4x3: return "4:3"
        case .r16x9: return "16:9"
        case .r5x4: return "5:4"
        case .r1x1: return "1:1"
        }
    }
    /// Width / height in sensor orientation (`frameAspect` is the reference's own).
    public func ratio(frameAspect: Double) -> Double? {
        let landscape = frameAspect >= 1
        func r(_ a: Double) -> Double { landscape ? a : 1 / a }
        switch self {
        case .original: return frameAspect
        case .free: return nil
        case .r3x2: return r(3.0 / 2)
        case .r4x3: return r(4.0 / 3)
        case .r16x9: return r(16.0 / 9)
        case .r5x4: return r(5.0 / 4)
        case .r1x1: return 1
        }
    }
}

/// Capture sharpening after the merge.
public enum SharpenChoice: String, CaseIterable, Identifiable, Codable, Sendable {
    case off, natural, crisp
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .off: return "Off"
        case .natural: return "Natural"
        case .crisp: return "Crisp"
        }
    }
    public var strength: Float {
        switch self {
        case .off: return 0
        case .natural: return 1
        case .crisp: return 1.35
        }
    }
}

public enum OutputLocation: String, CaseIterable, Identifiable, Codable, Sendable {
    case nextToOriginals, folder
    public var id: String { rawValue }
}

/// The app's settings, kept in UserDefaults.
@MainActor
public final class Preferences: ObservableObject {
    public static let shared = Preferences()
    private let d = UserDefaults.standard

    @Published public var formats: Set<ExportFormat> { didSet { d.set(formats.map(\.rawValue), forKey: "formats") } }
    @Published public var scale: ScaleChoice { didSet { d.set(scale.rawValue, forKey: "scale") } }
    @Published public var aspect: AspectChoice { didSet { d.set(aspect.rawValue, forKey: "aspect") } }
    @Published public var outputLocation: OutputLocation { didSet { d.set(outputLocation.rawValue, forKey: "outputLocation") } }
    @Published public var outputFolder: String { didSet { d.set(outputFolder, forKey: "outputFolder") } }
    @Published public var useGPU: Bool { didSet { d.set(useGPU, forKey: "useGPU") } }
    @Published public var dropBlurry: Bool { didSet { d.set(dropBlurry, forKey: "dropBlurry") } }
    @Published public var removeMoving: Bool { didSet { d.set(removeMoving, forKey: "removeMoving") } }
    @Published public var smoothMotion: Bool { didSet { d.set(smoothMotion, forKey: "smoothMotion") } }
    @Published public var verify: Bool { didSet { d.set(verify, forKey: "verify") } }
    @Published public var sharpen: SharpenChoice { didSet { d.set(sharpen.rawValue, forKey: "sharpen") } }
    @Published public var openAfter: Bool { didSet { d.set(openAfter, forKey: "openAfter") } }
    @Published public var openWithApp: String { didSet { d.set(openWithApp, forKey: "openWithApp") } }
    @Published public var playSound: Bool { didSet { d.set(playSound, forKey: "playSound") } }
    @Published public var showTrust: Bool { didSet { d.set(showTrust, forKey: "showTrust") } }

    private init() {
        let saved = (d.stringArray(forKey: "formats") ?? []).compactMap(ExportFormat.init(rawValue:))
        formats = saved.isEmpty ? [.dng, .tiff16] : Set(saved)
        scale = ScaleChoice(rawValue: d.string(forKey: "scale") ?? "") ?? .auto
        aspect = AspectChoice(rawValue: d.string(forKey: "aspect") ?? "") ?? .original
        outputLocation = OutputLocation(rawValue: d.string(forKey: "outputLocation") ?? "") ?? .nextToOriginals
        outputFolder = d.string(forKey: "outputFolder") ?? ""
        useGPU = d.object(forKey: "useGPU") as? Bool ?? true
        dropBlurry = d.object(forKey: "dropBlurry") as? Bool ?? true
        removeMoving = d.object(forKey: "removeMoving") as? Bool ?? false
        smoothMotion = d.object(forKey: "smoothMotion") as? Bool ?? false
        verify = d.object(forKey: "verify") as? Bool ?? true
        sharpen = SharpenChoice(rawValue: d.string(forKey: "sharpen") ?? "") ?? .natural
        openAfter = d.object(forKey: "openAfter") as? Bool ?? false
        openWithApp = d.string(forKey: "openWithApp") ?? ""
        playSound = d.object(forKey: "playSound") as? Bool ?? true
        showTrust = d.object(forKey: "showTrust") as? Bool ?? false
    }

    /// Formats in a stable order (lossless first).
    public var orderedFormats: [ExportFormat] { ExportFormat.allCases.filter { formats.contains($0) } }

    public func folder(for source: URL) -> URL {
        if outputLocation == .folder, !outputFolder.isEmpty {
            return URL(fileURLWithPath: (outputFolder as NSString).expandingTildeInPath, isDirectory: true)
        }
        return source.deletingLastPathComponent()
    }
}
