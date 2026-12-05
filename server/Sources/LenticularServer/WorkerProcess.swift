import Foundation

/// A worker process seen from the server: its stdout messages, in order, then how it ended.
enum WorkerEvent: Sendable {
    case message(WorkerMessage)
    case exit(WorkerExit)
}

struct WorkerExit: Sendable {
    var status: Int32
    var signalled: Bool
    var stderr: String

    /// A sentence for a worker that died rather than reporting an error.
    var crashDescription: String {
        if signalled {
            switch status {
            case 9: return "The merge was stopped by the system, most likely because it ran out of memory. Try fewer frames or a lower resolution, or give the container more memory."
            case 15: return "The merge was stopped."
            default: return "The merge process crashed (signal \(status))."
            }
        }
        let tail = stderr.split(separator: "\n").suffix(3).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        return tail.isEmpty ? "The merge process quit unexpectedly (exit \(status))." : "The merge process quit: \(tail)"
    }
}

final class WorkerProcess: @unchecked Sendable {
    private let process = Process()
    private let lock = NSLock()
    private var killTimer: DispatchWorkItem?

    /// `arguments` follow `lenticular-server worker`. Workers run at low priority so the web UI stays quick.
    init(executable: String, arguments: [String]) {
        let nice = "/usr/bin/nice"
        if FileManager.default.isExecutableFile(atPath: nice) {
            process.executableURL = URL(fileURLWithPath: nice)
            process.arguments = ["-n", "10", executable, "worker"] + arguments
        } else {
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = ["worker"] + arguments
        }
    }

    /// Starts the worker; the stream ends after the `.exit` event.
    func run(stdin input: Data? = nil) -> AsyncStream<WorkerEvent> {
        AsyncStream { continuation in
            let out = Pipe(), err = Pipe(), inp = Pipe()
            process.standardOutput = out
            process.standardError = err
            process.standardInput = inp
            do {
                try process.run()
            } catch {
                continuation.yield(.exit(WorkerExit(status: -1, signalled: false, stderr: "could not start the worker: \(error)")))
                continuation.finish()
                return
            }
            let group = DispatchGroup()
            let stderrBox = StderrTail()
            group.enter()
            Thread.detachNewThread {
                defer { group.leave() }
                var buffer = Data()
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                let handle = out.fileHandleForReading
                while true {
                    let chunk = handle.availableData
                    if chunk.isEmpty { break }
                    buffer.append(chunk)
                    while let nl = buffer.firstIndex(of: 0x0A) {
                        let line = buffer[buffer.startIndex..<nl]
                        buffer.removeSubrange(buffer.startIndex...nl)
                        if line.isEmpty { continue }
                        if let m = try? decoder.decode(WorkerMessage.self, from: Data(line)) {
                            continuation.yield(.message(m))
                        }
                    }
                    if buffer.count > 64 * 1_048_576 { buffer.removeAll() }   // a runaway line: drop it
                }
            }
            group.enter()
            Thread.detachNewThread {
                defer { group.leave() }
                let handle = err.fileHandleForReading
                while true {
                    let chunk = handle.availableData
                    if chunk.isEmpty { break }
                    stderrBox.append(chunk)
                }
            }
            DispatchQueue.global().async {
                if let input { inp.fileHandleForWriting.write(input) }
                try? inp.fileHandleForWriting.close()
            }
            group.notify(queue: .global()) { [self] in
                process.waitUntilExit()
                lock.lock(); killTimer?.cancel(); lock.unlock()
                continuation.yield(.exit(WorkerExit(status: process.terminationStatus,
                                                    signalled: process.terminationReason == .uncaughtSignal,
                                                    stderr: stderrBox.text)))
                continuation.finish()
            }
        }
    }

    /// Asks the worker to stop (it cancels cleanly), and kills it if it hasn't after a while.
    func terminate(grace: TimeInterval = 15) {
        guard process.isRunning else { return }
        process.terminate()
        let pid = process.processIdentifier
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.process.isRunning, self.process.processIdentifier == pid else { return }
            kill(pid, SIGKILL)
        }
        lock.lock(); killTimer = item; lock.unlock()
        DispatchQueue.global().asyncAfter(deadline: .now() + grace, execute: item)
    }

    var isRunning: Bool { process.isRunning }
}

/// The last few KB of a worker's stderr.
private final class StderrTail: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func append(_ d: Data) {
        lock.lock()
        data.append(d)
        if data.count > 16384 { data = data.suffix(8192) }
        lock.unlock()
    }
    var text: String {
        lock.lock(); defer { lock.unlock() }
        return String(decoding: data, as: UTF8.self)
    }
}
