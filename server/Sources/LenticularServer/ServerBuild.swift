import Foundation

/// Version of this build (the Docker image sets LENTICULAR_VERSION from the release it was built for).
enum ServerBuild {
    static let fallbackVersion = "1.3.0"
    static let version: String = {
        let v = ProcessInfo.processInfo.environment["LENTICULAR_VERSION"] ?? ""
        return v.isEmpty ? fallbackVersion : v
    }()
    static let commit: String = ProcessInfo.processInfo.environment["LENTICULAR_COMMIT"] ?? "local"
}
