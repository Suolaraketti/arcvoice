import Foundation

// Tolerant reading and writing for the ARC tracker's file.
//
// The tracker is her own record and cannot be rebuilt from anything else, so
// a field this build does not know (written by a newer build) is kept and
// written back unchanged, a missing field gets its default, and a field that
// cannot be read is kept aside under "unreadable_<name>" instead of being
// dropped on the next save.

struct AnyKey: CodingKey, Hashable {
    let stringValue: String
    var intValue: Int? { nil }
    init(_ string: String) { stringValue = string }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

/// Any JSON value, so fields this build does not know survive a save.
enum JSONValue: Codable, Hashable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Double.self) { self = .number(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode([JSONValue].self) { self = .array(value) }
        else { self = .object(try container.decode([String: JSONValue].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }
}

/// Reads fields one at a time, each with a fallback, and remembers what it
/// could not use.
final class FieldReader {
    private let container: KeyedDecodingContainer<AnyKey>
    private var known: Set<String> = []
    private var unreadable: Set<String> = []

    init(_ decoder: Decoder) throws {
        container = try decoder.container(keyedBy: AnyKey.self)
    }

    func callAsFunction<T: Decodable>(_ key: String, _ fallback: T) -> T {
        known.insert(key)
        let anyKey = AnyKey(key)
        guard container.contains(anyKey) else { return fallback }
        if (try? container.decodeNil(forKey: anyKey)) == true { return fallback }
        if let value = try? container.decode(T.self, forKey: anyKey) { return value }
        unreadable.insert(key)
        return fallback
    }

    /// Optional fields: missing and null both read as nil.
    func optional<T: Decodable>(_ key: String) -> T? {
        known.insert(key)
        let anyKey = AnyKey(key)
        guard container.contains(anyKey) else { return nil }
        if (try? container.decodeNil(forKey: anyKey)) == true { return nil }
        if let value = try? container.decode(T.self, forKey: anyKey) { return value }
        unreadable.insert(key)
        return nil
    }

    /// A list read item by item, so one item that cannot be read does not
    /// take the rest with it. Items that cannot be read are kept aside.
    func list<T: Decodable>(_ key: String) -> [T] {
        known.insert(key)
        let anyKey = AnyKey(key)
        guard container.contains(anyKey),
              let items = try? container.decode([Tolerant<T>].self, forKey: anyKey)
        else { return self(key, [T]()) }
        let failed = items.compactMap(\.raw)
        if !failed.isEmpty { partial[key] = failed }
        return items.compactMap(\.value)
    }

    private var partial: [String: [JSONValue]] = [:]

    /// Everything not read into a field: unknown keys as they were, and
    /// known keys that could not be read, renamed so they are not overwritten.
    func leftovers() -> [String: JSONValue] {
        var extras: [String: JSONValue] = [:]
        for key in container.allKeys {
            let name = key.stringValue
            guard !known.contains(name) || unreadable.contains(name) else { continue }
            guard let value = try? container.decode(JSONValue.self, forKey: key) else { continue }
            extras[unreadable.contains(name) ? "unreadable_" + name : name] = value
        }
        for (key, items) in partial {
            let name = "unreadable_" + key
            if case .array(let earlier) = extras[name] {
                extras[name] = .array(earlier + items)
            } else {
                extras[name] = .array(items)
            }
        }
        return extras
    }
}

/// One list item: read if it can be, otherwise kept as it was.
private struct Tolerant<T: Decodable>: Decodable {
    let value: T?
    let raw: JSONValue?

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(T.self) {
            self.value = value
            raw = nil
        } else {
            value = nil
            raw = try container.decode(JSONValue.self)
        }
    }
}

/// Writes the kept-aside fields first, so the fields this build owns win.
struct FieldWriter {
    private var container: KeyedEncodingContainer<AnyKey>

    init(_ encoder: Encoder, extras: [String: JSONValue]) throws {
        container = encoder.container(keyedBy: AnyKey.self)
        for (key, value) in extras {
            try container.encode(value, forKey: AnyKey(key))
        }
    }

    mutating func callAsFunction<T: Encodable>(_ key: String, _ value: T) throws {
        try container.encode(value, forKey: AnyKey(key))
    }

    mutating func optional<T: Encodable>(_ key: String, _ value: T?) throws {
        try container.encodeIfPresent(value, forKey: AnyKey(key))
    }
}
