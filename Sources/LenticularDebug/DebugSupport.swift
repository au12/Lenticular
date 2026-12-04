import Foundation
import LenticularCore

/// The app's single entry point into debug mode.
public enum DebugSupport {
    static let key = "debugMode"

    /// Debug mode is on by default during the 1.0 testing period; Settings → Debug turns it off.
    public static var isEnabled: Bool {
        get {
            if let env = ProcessInfo.processInfo.environment["LENTICULAR_DEBUG"] { return ["1", "true", "yes", "on", "trace"].contains(env.lowercased()) }
            return UserDefaults.standard.object(forKey: key) as? Bool ?? true
        }
        set {
            UserDefaults.standard.set(newValue, forKey: key)
            if newValue { DebugRecorder.shared.start() } else { DebugRecorder.shared.stop() }
        }
    }

    /// Call once at launch.
    public static func installIfEnabled(environment: [String: TelemetryValue] = [:]) {
        DebugRecorder.shared.environment.merge(environment) { $1 }
        if ProcessInfo.processInfo.environment["LENTICULAR_DEBUG"]?.lowercased() == "trace" { DebugRecorder.shared.traceLevel = .trace }
        if isEnabled { DebugRecorder.shared.start() }
    }

    /// Call when the app quits normally (anything else counts as an unclean end next launch).
    public static func shutdown() {
        if DebugRecorder.shared.isRunning { DebugRecorder.shared.stop() }
    }

    public static func defaultReportName() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd-HHmmss"
        return "Lenticular-Diagnostics-\(f.string(from: Date())).zip"
    }
}
