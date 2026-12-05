import Foundation

/// Where things live. The Docker image sets the LENTICULAR_* variables; the defaults suit a checkout.
struct Config: Sendable {
    var photos: URL
    var output: URL
    var config: URL
    var web: URL
    var host: String
    var port: Int
    /// This binary, for starting workers.
    var executable: String

    static func fromEnvironment() -> Config {
        let env = ProcessInfo.processInfo.environment
        func value(_ key: String) -> String? { env[key].flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 } }
        func dir(_ key: String, _ fallback: String) -> URL {
            URL(fileURLWithPath: value(key) ?? fallback, isDirectory: true).standardizedFileURL
        }
        let exe = URL(fileURLWithPath: "/proc/self/exe").resolvingSymlinksInPath().path
        let executable = FileManager.default.isExecutableFile(atPath: exe) ? exe : CommandLine.arguments[0]
        return Config(photos: dir("LENTICULAR_PHOTOS", "/photos"),
                      output: dir("LENTICULAR_OUTPUT", "/output"),
                      config: dir("LENTICULAR_CONFIG", "/config"),
                      web: value("LENTICULAR_WEB").map { URL(fileURLWithPath: $0, isDirectory: true) } ?? findWeb(executable: executable),
                      host: value("LENTICULAR_HOST") ?? "0.0.0.0",
                      port: value("LENTICULAR_PORT").flatMap(Int.init) ?? 8090,
                      executable: executable)
    }

    /// The UI files: next to the binary in the image, in the repository's web/ folder in a checkout.
    static func findWeb(executable: String) -> URL {
        let exeDir = URL(fileURLWithPath: executable).deletingLastPathComponent()
        let candidates = [
            exeDir.appendingPathComponent("web"),
            exeDir.appendingPathComponent("../share/lenticular/web"),
            exeDir.appendingPathComponent("../../../web"),          // server/.build/<config>/
            exeDir.appendingPathComponent("../../../../web"),       // server/.build/<triple>/<config>/
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("web"),
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("../web"),
        ]
        for c in candidates where FileManager.default.fileExists(atPath: c.appendingPathComponent("index.html").path) {
            return c.standardizedFileURL
        }
        return candidates[0]
    }

    var jobsDir: URL { config.appendingPathComponent("jobs", isDirectory: true) }
    var cacheDir: URL { config.appendingPathComponent("cache", isDirectory: true) }
    var thumbsDir: URL { cacheDir.appendingPathComponent("thumbs", isDirectory: true) }
    var libraryCacheDir: URL { cacheDir.appendingPathComponent("library", isDirectory: true) }
    var cudaCacheDir: URL { cacheDir.appendingPathComponent("cuda", isDirectory: true) }
    var settingsFile: URL { config.appendingPathComponent("settings.json") }
    var burstsFile: URL { config.appendingPathComponent("bursts.json") }
    var gpuFile: URL { cacheDir.appendingPathComponent("gpu.json") }
}

/// Client-supplied library paths: normalised, kept inside the library, symlinks included.
enum LibraryPath {
    /// "a/b/c" from anything a client may send ("/a//b/./c/"), or nil if it tries to leave the
    /// library or contains characters no file name has.
    static func normalize(_ raw: String) -> String? {
        guard raw.utf8.count <= 4096 else { return nil }
        if raw.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) { return nil }
        var parts = [Substring]()
        for p in raw.split(separator: "/", omittingEmptySubsequences: true) {
            if p == "." { continue }
            if p == ".." { return nil }
            parts.append(p)
        }
        return parts.joined(separator: "/")
    }

    /// The file or folder for a normalised relative path, if it really is inside `root`.
    static func resolve(_ rel: String, root: URL) -> URL? {
        guard let rel = normalize(rel) else { return nil }
        let url = rel.isEmpty ? root : root.appendingPathComponent(rel)
        // follow symlinks: the real place must still be inside the real library (the deepest part
        // that exists is resolved; what's below it doesn't exist, so it can't be a link)
        guard let realRoot = realPath(root.path) else { return nil }
        var existing = url.path
        var rest = [String]()
        var real = realPath(existing)
        while real == nil {
            let parent = (existing as NSString).deletingLastPathComponent
            guard parent != existing, !parent.isEmpty else { return nil }
            rest.insert((existing as NSString).lastPathComponent, at: 0)
            existing = parent
            real = realPath(existing)
        }
        let full = ([real!] + rest).joined(separator: "/")
        guard full == realRoot || full.hasPrefix(realRoot.hasSuffix("/") ? realRoot : realRoot + "/") else { return nil }
        return url
    }

    private static func realPath(_ p: String) -> String? {
        guard let r = realpath(p, nil) else { return nil }
        defer { free(r) }
        return String(cString: r)
    }

    /// A path another app sent (Hyperfocal sees the library at its own mount point): absolute paths
    /// under the library are made relative; other absolute paths are matched by their trailing
    /// components (/photos2/2024/05/x.cr3 → 2024/05/x.cr3 if that exists here).
    static func fromExternal(_ raw: String, root: URL) -> String? {
        let rootPath = root.standardizedFileURL.path
        if raw.hasPrefix("/") {
            if raw == rootPath { return "" }
            if raw.hasPrefix(rootPath + "/") { return normalize(String(raw.dropFirst(rootPath.count))) }
        }
        guard let n = normalize(raw) else { return nil }
        func exists(_ rel: String) -> Bool {
            guard let url = resolve(rel, root: root) else { return false }
            return FileManager.default.fileExists(atPath: url.path)
        }
        if !raw.hasPrefix("/"), exists(n) { return n }
        // the other app sees the share at another depth: drop leading folders…
        var parts = n.split(separator: "/").map(String.init)
        while !parts.isEmpty {
            let candidate = parts.joined(separator: "/")
            if exists(candidate) { return candidate }
            parts.removeFirst()
        }
        // …or its library is one folder down in ours
        if !raw.hasPrefix("/"), !n.isEmpty, let tops = try? FileManager.default.contentsOfDirectory(atPath: root.path) {
            for top in tops.sorted() where !top.hasPrefix(".") {
                let candidate = top + "/" + n
                if exists(candidate) { return candidate }
            }
        }
        return raw.hasPrefix("/") ? nil : n
    }

    static func parent(_ rel: String) -> String {
        guard let i = rel.lastIndex(of: "/") else { return "" }
        return String(rel[..<i])
    }

    static func name(_ rel: String) -> String {
        guard let i = rel.lastIndex(of: "/") else { return rel }
        return String(rel[rel.index(after: i)...])
    }

    static func join(_ a: String, _ b: String) -> String { a.isEmpty ? b : (b.isEmpty ? a : a + "/" + b) }
}

/// FNV-1a 64-bit as hex: stable cache keys.
func stableHash(_ s: String) -> String {
    var h: UInt64 = 0xcbf2_9ce4_8422_2325
    for b in s.utf8 { h = (h ^ UInt64(b)) &* 0x0000_0100_0000_01b3 }
    let hex = String(h, radix: 16)
    return String(repeating: "0", count: 16 - hex.count) + hex
}
