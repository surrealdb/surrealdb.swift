import Foundation

public struct SurrealRecordID: Sendable, Hashable, Codable {
    public let table: String
    public let id: SurrealValue

    public init(table: String, id: SurrealValue) {
        self.table = table
        self.id = id
    }

    /// The record id as SurrealQL text, escaped the way the server renders
    /// it (`person:alice`, ``person:`123` ``, `person:u'…'`). For display;
    /// the SDK itself sends record ids as bound values.
    public var rawValue: String {
        "\(SurrealQL.displayIdent(table)):\(idText)"
    }

    /// Parses a record id in the SurrealQL text the server sends it in over
    /// JSON (`person:alice`, ``person:`a b` ``, `person:-5`, `person:u'…'`,
    /// `person:[1, 'x']`), decoding SurrealQL's escapes. `nil` for text that
    /// isn't one record id, and for a key holding a value other than a
    /// string, number, boolean, NONE, NULL, uuid, datetime, array or object.
    public init?(parsing text: String) {
        guard let id = RecordIDText.parse(text) else { return nil }
        self = id
    }

    /// A range key as SurrealQL writes it after `table:`, such as `1..=4`
    /// or `` `a`>.. ``. String bounds are identifiers here, not strings.
    static func rangeKeyText(_ range: SurrealRange) -> String {
        rangeText(range) { value in
            if case .string(let text) = value { return SurrealQL.escapeIdent(text) }
            return value.sqlLiteral
        }
    }

    /// `begin..end`, with each bound written by `key`.
    static func rangeText(_ range: SurrealRange, _ key: (SurrealValue) -> String) -> String {
        var text = ""
        switch range.begin {
        case .included(let value): text += key(value)
        case .excluded(let value): text += key(value) + ">"
        case .unbounded: break
        }
        text += ".."
        switch range.end {
        case .included(let value): text += "=" + key(value)
        case .excluded(let value): text += key(value)
        case .unbounded: break
        }
        return text
    }

    private var idText: String {
        switch id {
        case .string(let value):
            return SurrealQL.displayIdent(value)
        case .range(let range):
            return Self.rangeKeyText(range)
        default:
            return id.sqlLiteral
        }
    }
}

public enum SurrealRangeBound: Sendable, Hashable, Codable {
    case included(SurrealValue)
    case excluded(SurrealValue)
    case unbounded
}

public struct SurrealRange: Sendable, Hashable, Codable {
    public let begin: SurrealRangeBound
    public let end: SurrealRangeBound

    public init(begin: SurrealRangeBound, end: SurrealRangeBound) {
        self.begin = begin
        self.end = end
    }
}

/// A reference to a file in a bucket (`f"bucket:/key"`). The bucket is
/// defined with `DEFINE BUCKET`; files are an experimental server feature.
public struct SurrealFileRef: Sendable, Hashable, Codable {
    public let bucket: String
    public let key: String

    /// `key` is the file's path in the bucket. It always starts with `/`,
    /// which is added when missing, as the server does.
    public init(bucket: String, key: String) {
        self.bucket = bucket
        self.key = key.hasPrefix("/") ? key : "/" + key
    }

    private enum CodingKeys: String, CodingKey {
        case bucket, key
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            bucket: try container.decode(String.self, forKey: .bucket),
            key: try container.decode(String.self, forKey: .key)
        )
    }

    /// `bucket:/key`, as inside the `f"..."` literal.
    public var rawValue: String {
        "\(bucket):\(key)"
    }
}

public enum SurrealGeometry: Sendable, Hashable, Codable {
    case point([Double])
    case line([[Double]])
    case polygon([[[Double]]])
    case multiPoint([[Double]])
    case multiLine([[[Double]]])
    case multiPolygon([[[[Double]]]])
    case collection([SurrealGeometry])

    /// The geometry as a GeoJSON object, the form JSON carries it in.
    var geoJSON: SurrealValue {
        func positions(_ value: [[Double]]) -> SurrealValue { .array(value.map { .array($0.map(SurrealValue.double)) }) }
        let type: String
        let coordinates: SurrealValue
        switch self {
        case .point(let value): (type, coordinates) = ("Point", .array(value.map(SurrealValue.double)))
        case .line(let value): (type, coordinates) = ("LineString", positions(value))
        case .polygon(let value): (type, coordinates) = ("Polygon", .array(value.map(positions)))
        case .multiPoint(let value): (type, coordinates) = ("MultiPoint", positions(value))
        case .multiLine(let value): (type, coordinates) = ("MultiLineString", .array(value.map(positions)))
        case .multiPolygon(let value): (type, coordinates) = ("MultiPolygon", .array(value.map { .array($0.map(positions)) }))
        case .collection(let value):
            return .object(["type": .string("GeometryCollection"), "geometries": .array(value.map(\.geoJSON))])
        }
        return .object(["type": .string(type), "coordinates": coordinates])
    }

    /// The geometry as a GeoJSON object literal, which SurrealQL reads as a
    /// geometry.
    var geoJSONLiteral: String {
        func list<T>(_ items: [T], _ item: (T) -> String) -> String {
            "[" + items.map(item).joined(separator: ", ") + "]"
        }
        func position(_ coordinates: [Double]) -> String { list(coordinates) { "\($0)" } }
        let type: String
        let coordinates: String
        switch self {
        case .point(let value): (type, coordinates) = ("Point", position(value))
        case .line(let value): (type, coordinates) = ("LineString", list(value, position))
        case .polygon(let value): (type, coordinates) = ("Polygon", list(value) { list($0, position) })
        case .multiPoint(let value): (type, coordinates) = ("MultiPoint", list(value, position))
        case .multiLine(let value): (type, coordinates) = ("MultiLineString", list(value) { list($0, position) })
        case .multiPolygon(let value): (type, coordinates) = ("MultiPolygon", list(value) { list($0) { list($0, position) } })
        case .collection(let value):
            return "{ \"type\": \"GeometryCollection\", \"geometries\": \(list(value, \.geoJSONLiteral)) }"
        }
        return "{ \"type\": \"\(type)\", \"coordinates\": \(coordinates) }"
    }
}

public indirect enum SurrealValue: Sendable, Hashable, Codable {
    case none
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    /// A fixed-width number (`u8`, `f32`, ...) from SurrealDB 4.0. Only a
    /// `cbor.2` connection keeps the width; see ``SurrealSizedNumber``.
    case sized(SurrealSizedNumber)
    case string(String)
    case bytes(Data)

    case datetime(Date)
    case uuid(UUID)
    case decimal(String)
    case duration(String)

    // The next six kinds travel as themselves only over `cbor.2`. Plain
    // `cbor` and JSON carry each as another kind or as text; see
    // `SurrealValue+Temporal.swift`.

    /// SurrealDB 4.0's calendar date, as days since 1970-01-01. The first and
    /// the last day it holds, -262143-01-01 and +262142-12-31, stand for
    /// `-infinity` and `infinity`.
    case date(daysSinceEpoch: Int32)
    /// SurrealDB 4.0's time of day, as nanoseconds since midnight, up to and
    /// including 24:00:00.
    case time(nanoseconds: UInt64)
    /// SurrealDB 4.0's date and time of day with no time zone, as seconds
    /// and nanoseconds since 1970-01-01T00:00:00 on that same clock. The
    /// first and the last instant it holds stand for `-infinity` and
    /// `infinity`.
    case timestamp(seconds: Int64, nanoseconds: UInt32)
    /// SurrealDB 4.0's calendar interval. Each part has its own sign, and
    /// none carries into another: a month is not a number of days.
    case interval(months: Int32, days: Int32, microseconds: Int64)
    /// SurrealDB 4.0's decimal of any precision, as text (`"1.50"`, `"1e40"`).
    case bigDecimal(String)
    /// A regular expression: its pattern, in the syntax of Rust's `regex`.
    case regex(String)

    case table(String)
    case recordID(SurrealRecordID)
    case range(SurrealRange)
    case set([SurrealValue])
    case geometry(SurrealGeometry)
    case file(SurrealFileRef)

    case array([SurrealValue])
    case object([String: SurrealValue])

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()

        if container.decodeNil() {
            self = .null
            return
        }
        if let value = try? container.decode(Bool.self) {
            self = .bool(value)
            return
        }
        if let value = try? container.decode(Int64.self) {
            self = .int(value)
            return
        }
        if let value = try? container.decode(Double.self) {
            self = .double(value)
            return
        }
        if let value = try? container.decode(String.self) {
            self = .string(value)
            return
        }
        if let value = try? container.decode([SurrealValue].self) {
            self = .array(value)
            return
        }
        if let value = try? container.decode([String: SurrealValue].self) {
            self = .object(value)
            return
        }

        throw DecodingError.typeMismatch(
            SurrealValue.self,
            .init(codingPath: decoder.codingPath, debugDescription: "Unsupported SurrealValue payload.")
        )
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .none:
            try container.encodeNil()
        case .null:
            try container.encodeNil()
        case .bool(let value):
            try container.encode(value)
        case .int(let value):
            try container.encode(value)
        case .double(let value):
            try container.encode(value)
        case .sized(let value):
            try value.widened.encode(to: encoder)
        case .string(let value):
            try container.encode(value)
        case .bytes(let value):
            try container.encode(value.base64EncodedString())
        case .datetime(let value):
            try container.encode(SurrealValue.iso8601Fractional(value))
        case .uuid(let value):
            try container.encode(value.uuidString)
        case .decimal(let value):
            try container.encode(value)
        case .duration(let value):
            try container.encode(value)
        case .date, .time, .timestamp, .interval, .bigDecimal, .regex:
            try container.encode(textForm ?? "")
        case .table(let value):
            try container.encode(value)
        case .recordID(let value):
            try container.encode(value.rawValue)
        case .range(let value):
            try container.encode(SurrealRecordID.rangeText(value, \.sqlLiteral))
        case .set(let value):
            try container.encode(value)
        case .geometry(let value):
            try value.geoJSON.encode(to: encoder)
        case .file(let value):
            try container.encode(value.rawValue)
        case .array(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        }
    }

    public init(jsonObject: Any) throws {
        switch jsonObject {
        case is NSNull:
            self = .null
        case let number as NSNumber:
            // Numbers and Bools both arrive as NSNumber, which casts to Bool
            // whenever it's 0 or 1, so tell them apart by its type.
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                self = .bool(number.boolValue)
            } else {
                switch String(cString: number.objCType) {
                case "f", "d":
                    self = .double(number.doubleValue)
                case "Q" where number.uint64Value > UInt64(Int64.max):
                    self = .double(number.doubleValue)
                default:
                    self = .int(number.int64Value)
                }
            }
        case let value as String:
            self = .string(value)
        case let value as [Any]:
            self = .array(try value.map(SurrealValue.init(jsonObject:)))
        case let value as [String: Any]:
            self = .object(try value.mapValues(SurrealValue.init(jsonObject:)))
        default:
            throw SurrealValueError.unsupportedJSONType(String(describing: type(of: jsonObject)))
        }
    }

    public func jsonObject() throws -> Any {
        switch self {
        case .none:
            return NSNull()
        case .null:
            return NSNull()
        case .bool(let value):
            return value
        case .int(let value):
            return value
        case .double(let value):
            return value
        case .sized(let value):
            if case .u64(let unsigned) = value {
                return unsigned
            }
            return try value.widened.jsonObject()
        case .string(let value):
            return value
        case .bytes(let value):
            return value.base64EncodedString()
        case .datetime(let value):
            return SurrealValue.iso8601Fractional(value)
        case .uuid(let value):
            return value.uuidString
        case .decimal(let value):
            return value
        case .duration(let value):
            return value
        case .date, .time, .timestamp, .interval, .bigDecimal, .regex:
            return textForm ?? ""
        case .table(let value):
            return value
        case .recordID(let value):
            return value.rawValue
        case .range(let range):
            return [
                "begin": try range.begin.jsonObject(),
                "end": try range.end.jsonObject(),
            ]
        case .set(let value):
            return try value.map { try $0.jsonObject() }
        case .geometry(let value):
            return try value.geoJSON.jsonObject()
        case .file(let value):
            return value.rawValue
        case .array(let value):
            return try value.map { try $0.jsonObject() }
        case .object(let value):
            return try value.mapValues { try $0.jsonObject() }
        }
    }

    /// The value as a SurrealQL literal. Strings are quoted and escaped, and
    /// identifiers are backtick-escaped, so the result is always a single
    /// value. Prefer bound variables over splicing this into a query.
    public var sqlLiteral: String {
        switch self {
        case .none:
            return "NONE"
        case .null:
            return "NULL"
        case .bool(let value):
            return value ? "true" : "false"
        case .int(let value):
            return "\(value)"
        case .double(let value):
            if value.isNaN { return "NaN" }
            if value.isInfinite { return value > 0 ? "math::inf" : "math::neg_inf" }
            return "\(value)f"
        case .sized(let value):
            return value.sqlLiteral
        case .string(let value):
            return SurrealQL.quote(value)
        case .bytes(let value):
            return "encoding::base64::decode(\(SurrealQL.quote(value.base64EncodedString())))"
        case .datetime(let value):
            return "d\(SurrealQL.quote(SurrealValue.iso8601Fractional(value)))"
        case .uuid(let value):
            return "u\(SurrealQL.quote(value.uuidString.lowercased()))"
        case .decimal(let value):
            return SurrealValue.isDecimalText(value) ? "\(value)dec" : "<decimal>\(SurrealQL.quote(value))"
        case .duration(let value):
            return SurrealValue.isDurationText(value) ? value : "<duration>\(SurrealQL.quote(value))"
        case .date, .time, .timestamp, .interval, .bigDecimal, .regex:
            // A cast from the server's text. Apart from `<regex>`, these need
            // a 4.0 server to parse.
            return "<\(kindName)>\(SurrealQL.quote(textForm ?? ""))"
        case .table(let value):
            return "type::table(\(SurrealQL.quote(value)))"
        case .recordID(let value):
            return value.rawValue
        case .range(let range):
            // Parenthesised, so that an operator next to it can't take a bound.
            return "(" + SurrealRecordID.rangeText(range, \.sqlLiteral) + ")"
        case .set(let value):
            return "[" + value.map(\.sqlLiteral).joined(separator: ", ") + "]"
        case .geometry(let value):
            return value.geoJSONLiteral
        case .file(let value):
            // File literals take no escapes, so build it from strings.
            return "type::file(\(SurrealQL.quote(value.bucket)), \(SurrealQL.quote(value.key)))"
        case .array(let value):
            return "[" + value.map(\.sqlLiteral).joined(separator: ", ") + "]"
        case .object(let value):
            let entries = value.map { key, value in
                "\(SurrealQL.quote(key)): \(value.sqlLiteral)"
            }.sorted()
            return "{" + entries.joined(separator: ", ") + "}"
        }
    }

    /// `-?digits[.digits][e[+-]digits]`.
    package static func isDecimalText(_ text: String) -> Bool {
        text.range(of: #"^-?[0-9]+(\.[0-9]+)?([eE][+-]?[0-9]+)?$"#, options: .regularExpression) != nil
    }

    /// A bigdecimal in the positional text the server writes: no exponent,
    /// no leading zeros, the scale as written, and a minus sign only on a
    /// value other than zero. `nil` for text the server refuses: anything but
    /// an optional sign, digits with an optional point and an optional
    /// exponent, or a number past its limit of 147455 digits.
    package static func canonicalBigDecimal(_ text: String) -> String? {
        let maxDigits = 131_072 + 16_383
        let zero = UInt8(ascii: "0")
        var rest = ArraySlice(text.utf8)
        func digits() -> ArraySlice<UInt8> {
            let run = rest.prefix { (zero...UInt8(ascii: "9")).contains($0) }
            rest = rest.dropFirst(run.count)
            return run
        }
        let negative = rest.first == UInt8(ascii: "-")
        if negative || rest.first == UInt8(ascii: "+") { rest = rest.dropFirst() }
        let whole = digits()
        var fraction = ArraySlice<UInt8>()
        if rest.first == UInt8(ascii: ".") {
            rest = rest.dropFirst()
            fraction = digits()
        }
        guard !whole.isEmpty || !fraction.isEmpty else { return nil }
        var exponent = 0
        if rest.first == UInt8(ascii: "e") || rest.first == UInt8(ascii: "E") {
            // Int reads the sign, and refuses an exponent with no digits.
            guard let value = Int(String(decoding: rest.dropFirst(), as: UTF8.self)), (-maxDigits...maxDigits).contains(value) else {
                return nil
            }
            exponent = value
            rest = []
        }
        guard rest.isEmpty else { return nil }

        var coefficient = Array((whole + fraction).drop { $0 == zero })
        var scale = fraction.count - exponent
        guard coefficient.count <= maxDigits, scale <= 2 * maxDigits,
              coefficient.isEmpty || coefficient.count - min(scale, 0) <= maxDigits
        else { return nil }
        if coefficient.isEmpty {
            return scale <= 0 ? "0" : "0." + String(repeating: "0", count: scale)
        }
        if scale < 0 {
            coefficient += Array(repeating: zero, count: -scale)
            scale = 0
        }
        let point = coefficient.count - scale
        let sign = negative ? "-" : ""
        if scale == 0 {
            return sign + String(decoding: coefficient, as: UTF8.self)
        }
        if point > 0 {
            return sign + String(decoding: coefficient[..<point], as: UTF8.self) + "." + String(decoding: coefficient[point...], as: UTF8.self)
        }
        return sign + "0." + String(repeating: "0", count: -point) + String(decoding: coefficient, as: UTF8.self)
    }

    /// One or more `<digits><unit>` parts, e.g. `1h30m`.
    static func isDurationText(_ text: String) -> Bool {
        text.range(of: #"^([0-9]+(ns|us|µs|ms|s|m|h|d|w|y))+$"#, options: .regularExpression) != nil
    }
}

public enum SurrealValueError: Error, Sendable {
    case unsupportedJSONType(String)
}

public extension SurrealRangeBound {
    func jsonObject() throws -> Any {
        switch self {
        case .included(let value):
            return ["included": try value.jsonObject()]
        case .excluded(let value):
            return ["excluded": try value.jsonObject()]
        case .unbounded:
            return ["unbounded": true]
        }
    }
}

public extension JSONEncoder {
    static var surrealDefault: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return encoder
    }
}

public extension JSONDecoder {
    static var surrealDefault: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
