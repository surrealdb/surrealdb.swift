import Foundation

/// Escaping helpers for building SurrealQL text.
///
/// The SDK sends values as bound variables wherever it can, so these are only
/// needed for the parts of a statement that can't be bound: table and field
/// names. They're public for callers writing their own SurrealQL.
public enum SurrealQL {
    /// Escapes an identifier (a table or field name) with backticks, so it can
    /// never be read as a keyword, a value, or the end of the identifier.
    ///
    /// Always escapes: names like `value`, `none`, `true` or `select` parse as
    /// something else when left bare.
    public static func escapeIdent(_ name: String) -> String {
        "`" + escapeContents(name, delimiter: "`") + "`"
    }

    /// Escapes a dotted field path one segment at a time, so `address.city`
    /// becomes `` `address`.`city` ``. Array parts after a name (`[0]`,
    /// `[*]`, `[$]`) are kept as syntax: `results[0].score` becomes
    /// `` `results`[0].`score` ``. Anything else is part of the name.
    public static func escapeFieldPath(_ path: String) -> String {
        path.split(separator: ".", omittingEmptySubsequences: false)
            .map { escapePathSegment(String($0)) }
            .joined(separator: ".")
    }

    private static func escapePathSegment(_ segment: String) -> String {
        var name = Substring(segment)
        var parts: [Substring] = []
        // Peel `[n]`, `[*]` and `[$]` off the end.
        while name.hasSuffix("]"), let open = name.lastIndex(of: "[") {
            let inner = name[name.index(after: open)..<name.index(before: name.endIndex)]
            guard inner == "*" || inner == "$" || (!inner.isEmpty && inner.allSatisfy { $0.isASCII && $0.isNumber }) else {
                break
            }
            parts.insert(name[open...], at: 0)
            name = name[..<open]
        }
        guard !name.isEmpty else { return escapeIdent(segment) }
        return escapeIdent(String(name)) + parts.joined()
    }

    /// Quotes a string as a double-quoted SurrealQL string literal.
    public static func quote(_ value: String) -> String {
        "\"" + escapeContents(value, delimiter: "\"") + "\""
    }

    /// Renders an identifier the way the server does: bare when it's a plain
    /// identifier, backtick-escaped otherwise. Used for display (e.g. record
    /// ids) where readability matters; generated statements use
    /// ``escapeIdent(_:)``.
    static func displayIdent(_ name: String) -> String {
        isPlainIdent(name) && !reservedWords.contains(name.lowercased()) && name != "NaN" && name != "Infinity"
            ? name
            : escapeIdent(name)
    }

    /// Words the server reads as keywords where it expects an identifier
    /// (`surrealdb/core/src/syn/lexer/keywords.rs`). `NaN` and `Infinity`,
    /// in that case, read as numbers.
    private static let reservedWords: Set<String> = [
        "alter", "begin", "break", "cancel", "commit", "continue", "create", "define", "delete",
        "for", "if", "info", "insert", "kill", "live", "option", "rebuild", "return", "relate",
        "remove", "select", "let", "show", "sleep", "throw", "update", "upsert", "use", "diff",
        "rand", "none", "null", "after", "before", "value", "by", "all", "true", "false", "where",
        "table", "tb", "sequence", "function", "explain",
    ]

    /// `[A-Za-z_][A-Za-z0-9_]*`.
    static func isPlainIdent(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first else { return false }
        guard first == "_" || isASCIILetter(first) else { return false }
        return name.unicodeScalars.allSatisfy { $0 == "_" || isASCIILetter($0) || isASCIIDigit($0) }
    }

    private static func escapeContents(_ value: String, delimiter: Character) -> String {
        var out = ""
        out.reserveCapacity(value.count)
        for character in value {
            if character == "\\" || character == delimiter {
                out.append("\\")
            }
            out.append(character)
        }
        return out
    }

    private static func isASCIILetter(_ scalar: Unicode.Scalar) -> Bool {
        ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar)
    }

    private static func isASCIIDigit(_ scalar: Unicode.Scalar) -> Bool {
        ("0"..."9").contains(scalar)
    }

    /// `$name`, cast to the value's SurrealDB type where the JSON wire
    /// format would send it as a plain string (datetimes, UUIDs, decimals,
    /// durations, record ids, and 4.0's dates, times, timestamps, intervals,
    /// bigdecimals and regexes). Over CBOR the value arrives with its type
    /// and the cast changes nothing, except over plain `cbor` for the 4.0
    /// kinds, which it carries as a datetime, a decimal or text. A value JSON
    /// can't carry at all, such as NONE or bytes, the client's JSON wire
    /// writes into the query as a literal.
    public static func typedParameter(_ name: String, for value: SurrealValue) -> String {
        let name = parameter(name)
        switch value {
        case .datetime: return "<datetime>\(name)"
        case .uuid: return "<uuid>\(name)"
        case .decimal: return "<decimal>\(name)"
        case .duration: return "<duration>\(name)"
        case .recordID: return "<record>\(name)"
        case .date, .time, .timestamp, .interval, .bigDecimal, .regex: return "<\(value.kindName)>\(name)"
        default: return name
        }
    }

    /// `$name`, with the name escaped unless it's a plain identifier, so
    /// that no name can end the parameter and go on as SurrealQL.
    static func parameter(_ name: String) -> String {
        "$" + (isPlainIdent(name) ? name : escapeIdent(name))
    }

    /// Replaces the parameter `$name` with `$newName` in SurrealQL text,
    /// leaving longer names that start with `name`, and anything inside
    /// strings, quoted identifiers and comments, alone.
    public static func renameParameter(_ name: String, to newName: String, in sql: String) -> String {
        replaceParameter(name, with: "$" + newName, in: sql)
    }

    /// Replaces the parameter `$name` with `replacement` in SurrealQL text,
    /// with the same care as ``renameParameter(_:to:in:)``.
    package static func replaceParameter(_ name: String, with replacement: String, in sql: String) -> String {
        let chars = Array(sql)
        let target = Array(name)
        // The spelling `parameter(_:)` writes for a name that isn't plain.
        let escaped = isPlainIdent(name) ? [] : Array(parameter(name))
        var out = ""
        var i = 0
        func isIdentChar(_ c: Character) -> Bool {
            c == "_" || (c.isASCII && (c.isLetter || c.isNumber))
        }
        /// Copies a quoted run that starts at `i` and ends at `close`,
        /// honouring backslash escapes.
        func copyQuoted(close: Character) {
            out.append(chars[i])
            i += 1
            while i < chars.count {
                let c = chars[i]
                out.append(c)
                i += 1
                if c == "\\", i < chars.count {
                    out.append(chars[i])
                    i += 1
                } else if c == close {
                    return
                }
            }
        }
        /// Copies from `i` up to and including `end`, or to the end.
        func copyThrough(_ end: [Character]) {
            while i < chars.count {
                if Array(chars[i..<min(i + end.count, chars.count)]) == end {
                    out.append(contentsOf: end)
                    i += end.count
                    return
                }
                out.append(chars[i])
                i += 1
            }
        }
        while i < chars.count {
            let c = chars[i]
            let next: Character? = i + 1 < chars.count ? chars[i + 1] : nil
            switch c {
            case "'", "\"", "`":
                copyQuoted(close: c)
            case "⟨":
                copyQuoted(close: "⟩")
            case "#":
                copyThrough(["\n"])
            case "-" where next == "-", "/" where next == "/":
                copyThrough(["\n"])
            case "/" where next == "*":
                copyThrough(["*", "/"])
            case "$" where !escaped.isEmpty && chars[i..<min(i + escaped.count, chars.count)].elementsEqual(escaped):
                out.append(replacement)
                i += escaped.count
            case "$":
                let start = i + 1
                let end = start + target.count
                if end <= chars.count, Array(chars[start..<end]) == target,
                   end == chars.count || !isIdentChar(chars[end]) {
                    out.append(replacement)
                    i = end
                } else {
                    out.append(c)
                    i += 1
                }
            default:
                out.append(c)
                i += 1
            }
        }
        return out
    }
}

/// Hands out binding names for predicate values. Names only need to be unique
/// within a statement, but predicates are built independently and combined
/// later, so a process-wide counter is the simplest way to never collide.
enum PredicateBindingNames {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var counter: UInt64 = 0

    static func next() -> String {
        lock.lock()
        defer { lock.unlock() }
        counter &+= 1
        return "_pv\(counter)"
    }

}
