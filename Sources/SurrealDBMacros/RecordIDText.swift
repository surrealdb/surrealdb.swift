import Foundation

/// Parses a record id in the SurrealQL text the server writes it in
/// (`person:alice`, ``person:`a\nb` ``, `⟨user profile⟩:1`, `person:-5`,
/// `person:[1, 'x']`): over JSON, and in tag 8 as text. Escapes are
/// SurrealQL's, in identifiers as in strings.
struct RecordIDText {
    private let scalars: [Unicode.Scalar]
    private var offset = 0

    /// `nil` unless `text` is one record id.
    static func parse(_ text: String) -> SurrealRecordID? {
        var parser = RecordIDText(scalars: Array(text.unicodeScalars))
        return try? parser.recordID()
    }

    private mutating func recordID() throws -> SurrealRecordID {
        let table = try identifier()
        try expect(":")
        let key = try key()
        guard offset == scalars.count else { throw failure }
        return SurrealRecordID(table: table, id: key)
    }

    private init(scalars: [Unicode.Scalar]) {
        self.scalars = scalars
    }

    private struct NotARecordID: Error {}

    private var failure: NotARecordID { NotARecordID() }

    private var current: Unicode.Scalar? {
        offset < scalars.count ? scalars[offset] : nil
    }

    private mutating func expect(_ scalar: Unicode.Scalar) throws {
        guard current == scalar else { throw failure }
        offset += 1
    }

    private mutating func skipWhitespace() {
        while let scalar = current, scalar.properties.isWhitespace { offset += 1 }
    }

    private static func isIdentifier(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "_" || (scalar.isASCII && CharacterSet.alphanumerics.contains(scalar))
    }

    /// A bare identifier, or one escaped in `⟨…⟩` or backticks.
    private mutating func identifier() throws -> String {
        switch current {
        case "⟨":
            return try delimited(close: "⟩")
        case "`":
            return try delimited(close: "`")
        default:
            let start = offset
            while let scalar = current, Self.isIdentifier(scalar) { offset += 1 }
            guard offset > start else { throw failure }
            return String(String.UnicodeScalarView(scalars[start..<offset]))
        }
    }

    private mutating func delimited(close: Unicode.Scalar) throws -> String {
        offset += 1
        var text = String.UnicodeScalarView()
        while let scalar = current {
            offset += 1
            if scalar == close { return String(text) }
            try text.append(scalar == "\\" ? escape() : scalar)
        }
        throw failure
    }

    private mutating func key() throws -> SurrealValue {
        switch current {
        case "[", "{":
            return try value()
        case "u" where offset + 1 < scalars.count && (scalars[offset + 1] == "'" || scalars[offset + 1] == "\""):
            return try value()
        case "⟨", "`":
            return .string(try identifier())
        case "-":
            offset += 1
            let digits = try identifier()
            guard digits.allSatisfy(\.isASCIIDigit), let int = Int64("-" + digits) else { throw failure }
            return .int(int)
        default:
            let text = try identifier()
            // Digits that fit i64 are a number; past that they're a name.
            if text.allSatisfy(\.isASCIIDigit), let int = Int64(text) {
                return .int(int)
            }
            return .string(text)
        }
    }

    private mutating func negativeOrNumber() throws -> SurrealValue {
        let start = offset
        if current == "-" { offset += 1 }
        var isFloat = false
        while let scalar = current, scalar.isASCII, CharacterSet.decimalDigits.contains(scalar) || scalar == "." || scalar == "e" || scalar == "E" {
            if scalar == "." || scalar == "e" || scalar == "E" { isFloat = true }
            offset += 1
        }
        let text = String(String.UnicodeScalarView(scalars[start..<offset]))
        if current == "f" {
            offset += 1
            isFloat = true
        }
        if isFloat, let double = Double(text) { return .double(double) }
        if let int = Int64(text) { return .int(int) }
        throw failure
    }

    /// A value inside an array or object key.
    private mutating func value() throws -> SurrealValue {
        skipWhitespace()
        guard let scalar = current else { throw failure }
        switch scalar {
        case "[":
            offset += 1
            var values: [SurrealValue] = []
            skipWhitespace()
            if current == "]" {
                offset += 1
                return .array(values)
            }
            while true {
                values.append(try value())
                skipWhitespace()
                if current == "," {
                    offset += 1
                    skipWhitespace()
                    if current == "]" { offset += 1; return .array(values) }
                    continue
                }
                try expect("]")
                return .array(values)
            }
        case "{":
            offset += 1
            var fields: [String: SurrealValue] = [:]
            skipWhitespace()
            if current == "}" {
                offset += 1
                return .object(fields)
            }
            while true {
                skipWhitespace()
                let name: String
                if current == "'" || current == "\"" {
                    name = try quoted()
                } else {
                    name = try identifier()
                }
                skipWhitespace()
                try expect(":")
                fields[name] = try value()
                skipWhitespace()
                if current == "," {
                    offset += 1
                    skipWhitespace()
                    if current == "}" { offset += 1; return .object(fields) }
                    continue
                }
                try expect("}")
                return .object(fields)
            }
        case "'", "\"":
            return .string(try quoted())
        case "u" where offset + 1 < scalars.count && (scalars[offset + 1] == "'" || scalars[offset + 1] == "\""):
            offset += 1
            guard let uuid = UUID(uuidString: try quoted()) else { throw failure }
            return .uuid(uuid)
        case "d" where offset + 1 < scalars.count && (scalars[offset + 1] == "'" || scalars[offset + 1] == "\""):
            offset += 1
            guard let date = SurrealValue.parseISO8601(try quoted()) else { throw failure }
            return .datetime(date)
        case "-", "0"..."9":
            return try negativeOrNumber()
        default:
            let word = try identifier()
            switch word.lowercased() {
            case "true": return .bool(true)
            case "false": return .bool(false)
            case "null": return .null
            case "none": return .none
            default: throw failure
            }
        }
    }

    /// A quoted string.
    private mutating func quoted() throws -> String {
        guard let quote = current else { throw failure }
        return try delimited(close: quote)
    }

    /// The scalar an escape stands for, read after its backslash.
    private mutating func escape() throws -> Unicode.Scalar {
        guard let escape = current else { throw failure }
        offset += 1
        switch escape {
        case "\\", "'", "\"", "/", "`", "⟩": return escape
        case "b": return "\u{08}"
        case "f": return "\u{0C}"
        case "n": return "\n"
        case "r": return "\r"
        case "t": return "\t"
        case "0": return "\0"
        case "u": return try unicodeEscape()
        default: throw failure
        }
    }

    /// `\uXXXX` or `\u{X…}`, after the `u`. A lone surrogate isn't a
    /// character, so it fails.
    private mutating func unicodeEscape() throws -> Unicode.Scalar {
        var hex = ""
        if current == "{" {
            offset += 1
            while let scalar = current, scalar != "}" {
                hex.unicodeScalars.append(scalar)
                offset += 1
            }
            try expect("}")
            guard (1...6).contains(hex.count) else { throw failure }
        } else {
            for _ in 0..<4 {
                guard let scalar = current else { throw failure }
                hex.unicodeScalars.append(scalar)
                offset += 1
            }
        }
        guard let code = UInt32(hex, radix: 16), let scalar = Unicode.Scalar(code) else { throw failure }
        return scalar
    }
}

private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}
