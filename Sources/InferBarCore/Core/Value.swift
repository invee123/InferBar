import Foundation

/// JSON-friendly metric value. Kept flat on purpose so the CLI can emit
/// stable JSON without third-party dependencies (plan §5).
public enum Value: Equatable {
    case num(Double)
    case str(String)
    case bool(Bool)
    case arr([Value])
    case obj([String: Value])

    public var double: Double? { if case .num(let d) = self { return d }; return nil }
    public var int: Int? { guard let d = double else { return nil }; return Int(d.rounded()) }
    public var string: String? { if case .str(let s) = self { return s }; return nil }
    public var bool: Bool? { if case .bool(let b) = self { return b }; return nil }
    public var array: [Value]? { if case .arr(let a) = self { return a }; return nil }
}

/// Safely extract a Metrics dictionary from a Value (must be `.obj`).
public func metrics(_ v: Value?) -> [String: Value]? {
    guard case .obj(let m)? = v else { return nil }
    return m
}

/// Safely extract an array of Values from a Value (must be `.arr`).
public func valueArr(_ v: Value?) -> [Value]? {
    guard case .arr(let a)? = v else { return nil }
    return a
}

// Custom Codable on purpose: the synthesized conformance for enums with
// associated values emits {"num":{"_0":1}} — we want plain JSON scalars.
extension Value: Codable {
    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let d = try? c.decode(Double.self) { self = .num(d) }
        else if let s = try? c.decode(String.self) { self = .str(s) }
        else if let a = try? c.decode([Value].self) { self = .arr(a) }
        else { self = .obj(try c.decode([String: Value].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .num(let d): try c.encode(d)
        case .str(let s): try c.encode(s)
        case .bool(let b): try c.encode(b)
        case .arr(let a): try c.encode(a)
        case .obj(let o): try c.encode(o)
        }
    }
}

/// A collector's output: metric name -> value.
public typealias Metrics = [String: Value]
