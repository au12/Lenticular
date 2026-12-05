import Foundation

/// A JSON-friendly value for telemetry fields.
public enum TelemetryValue: Codable, Sendable, Equatable {
    case string(String), int(Int), double(Double), bool(Bool), array([TelemetryValue]), object([String: TelemetryValue]), null

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let i = try? c.decode(Int.self) { self = .int(i) }
        else if let d = try? c.decode(Double.self) { self = .double(d) }
        else if let s = try? c.decode(String.self) { self = .string(s) }
        else if let a = try? c.decode([TelemetryValue].self) { self = .array(a) }
        else { self = .object(try c.decode([String: TelemetryValue].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let s): try c.encode(s)
        case .int(let i): try c.encode(i)
        case .double(let d): try c.encode(d.isFinite ? d : 0)
        case .bool(let b): try c.encode(b)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        case .null: try c.encodeNil()
        }
    }
}

extension TelemetryValue: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByFloatLiteral, ExpressibleByBooleanLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
    public init(integerLiteral value: Int) { self = .int(value) }
    public init(floatLiteral value: Double) { self = .double(value) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
}

public enum LogLevel: String, Codable, Sendable, Comparable {
    case trace, debug, info, warning, error
    var rank: Int { ["trace": 0, "debug": 1, "info": 2, "warning": 3, "error": 4][rawValue]! }
    public static func < (a: LogLevel, b: LogLevel) -> Bool { a.rank < b.rank }
}

/// Where the engine reports what it does. Nothing is installed by default, so every hook is a
/// single nil check; the app installs LenticularDebug's recorder when debug mode is on.
public protocol DiagnosticsSink: AnyObject {
    func log(_ level: LogLevel, _ message: String, file: String, line: Int)
    func event(_ name: String, _ fields: [String: TelemetryValue])
    func measure(_ name: String, seconds: Double, fields: [String: TelemetryValue])
}

public enum Diagnostics {
    nonisolated(unsafe) public static var sink: DiagnosticsSink?
    /// Testing aid: receives intermediate maps (name, width, height, values) when set (the CLI's --dump).
    nonisolated(unsafe) public static var planeDump: ((String, Int, Int, [Float]) -> Void)?

    public static func dump(_ name: String, width: Int, height: Int, _ values: @autoclosure () -> [Float]) {
        planeDump?(name, width, height, values())
    }

    @inlinable public static var isOn: Bool { sink != nil }

    public static func log(_ level: LogLevel, _ message: @autoclosure () -> String, file: String = #fileID, line: Int = #line) {
        sink?.log(level, message(), file: file, line: line)
    }

    public static func event(_ name: String, _ fields: @autoclosure () -> [String: TelemetryValue] = [:]) {
        guard let s = sink else { return }
        s.event(name, fields())
    }

    /// Times `body` and reports it under `name`.
    @discardableResult
    public static func time<T>(_ name: String, _ fields: [String: TelemetryValue] = [:], _ body: () throws -> T) rethrows -> T {
        guard let s = sink else { return try body() }
        let t0 = DispatchTime.now().uptimeNanoseconds
        let r = try body()
        s.measure(name, seconds: Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e9, fields: fields)
        return r
    }
}
