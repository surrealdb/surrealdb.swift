import Foundation

/// Builds a single client-side transaction by accumulating statements that
/// are flushed atomically through a single `query` RPC wrapped in
/// `BEGIN; ... COMMIT;`. If any statement fails, SurrealDB cancels the
/// transaction server-side.
///
/// The statements can't hold a `BEGIN`, `COMMIT` or `CANCEL` of their own,
/// nor a `RETURN` with another statement after it: inside a transaction a
/// `RETURN` ends it and still commits, skipping the statements after it.
/// The client refuses those before sending anything. A `RETURN` nested in
/// a block ends the transaction too, but can't be found without parsing.
///
/// Construct a transaction via the client's `transaction { tx in ... }`
/// closure rather than instantiating this type directly.
public final class SurrealTransaction: @unchecked Sendable {
    private var statements: [String] = []
    private var bindings: [String: SurrealValue] = [:]
    private var bindingCounter = 0

    public init() {}

    /// Appends a raw SurrealQL statement with optional bindings. Bindings
    /// whose names collide with previously appended ones are automatically
    /// renamed; the SQL is rewritten to match.
    @discardableResult
    public func append(_ sql: String, bindings: [String: SurrealValue] = [:]) -> SurrealTransaction {
        var rewritten = sql
        var mapping: [String: String] = [:]

        for (key, value) in bindings {
            let finalKey: String
            if let existing = self.bindings[key], existing != value {
                finalKey = nextUniqueKey(preferred: key, besides: bindings, in: sql)
                mapping[key] = finalKey
            } else {
                finalKey = key
            }
            self.bindings[finalKey] = value
        }

        for (oldKey, newKey) in mapping {
            rewritten = renameBinding(in: rewritten, from: oldKey, to: newKey)
        }

        statements.append(rewritten)
        return self
    }

    /// Appends a typed `SurrealQuery`. The query's bindings are merged into
    /// the transaction with automatic renaming on conflict.
    @discardableResult
    public func append<T>(_ query: SurrealQuery<T>) -> SurrealTransaction {
        append(query.sql, bindings: query.bindings)
    }

    func build() -> (sql: String, bindings: [String: SurrealValue]) {
        // Each `;` on a line of its own, so that a statement ending in a line
        // comment can't swallow it. An empty statement adds no result.
        let body = statements.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return ("BEGIN;\n" + body.joined(separator: "\n;\n") + "\n;\nCOMMIT;", bindings)
    }

    /// Throws `SurrealError.invalidQuery` for statements that would break
    /// the transaction: see the type's documentation.
    func checkStatements() throws {
        var returned: Int?
        for (index, statement) in statements.enumerated() {
            for keyword in Self.statementKeywords(statement) {
                if keyword == "BEGIN" || keyword == "COMMIT" || keyword == "CANCEL" {
                    throw SurrealError.invalidQuery(
                        "statement \(index) holds a \(keyword); transaction { } wraps the statements in BEGIN and COMMIT itself."
                    )
                }
                if let returned {
                    throw SurrealError.invalidQuery(
                        "statement \(returned) holds a RETURN with more statements after it, which would end the transaction early and commit it without them. Use SELECT or a bare expression, or move the RETURN to the end."
                    )
                }
                if keyword == "RETURN" {
                    returned = index
                }
            }
        }
    }

    /// The first keyword of each top-level statement in `sql`, upper-cased,
    /// or "" for a statement that doesn't start with a word. Strings, quoted
    /// identifiers, comments and anything inside brackets are skipped. Not a
    /// parser: only enough to tell which statements `sql` holds.
    static func statementKeywords(_ sql: String) -> [String] {
        let chars = Array(sql)
        var keywords: [String] = []
        var current: String?
        var depth = 0
        var i = 0
        func isWordStart(_ c: Character) -> Bool { c == "_" || (c.isASCII && c.isLetter) }
        func isWordPart(_ c: Character) -> Bool { isWordStart(c) || (c.isASCII && c.isNumber) }
        func skipQuoted(_ close: Character) {
            i += 1
            while i < chars.count {
                if chars[i] == "\\" {
                    i += 2
                } else {
                    i += 1
                    if chars[i - 1] == close { return }
                }
            }
        }
        while i < chars.count {
            let c = chars[i]
            let next: Character? = i + 1 < chars.count ? chars[i + 1] : nil
            if c.isWhitespace {
                i += 1
            } else if c == "#" || (c == "-" && next == "-") || (c == "/" && next == "/") {
                while i < chars.count, !chars[i].isNewline { i += 1 }
            } else if c == "/" && next == "*" {
                i += 2
                while i < chars.count, !(chars[i] == "*" && i + 1 < chars.count && chars[i + 1] == "/") { i += 1 }
                i = min(i + 2, chars.count)
            } else if c == "'" || c == "\"" || c == "`" || c == "⟨" {
                current = current ?? ""
                skipQuoted(c == "⟨" ? "⟩" : c)
            } else if c == ";" && depth == 0 {
                if let current { keywords.append(current) }
                current = nil
                i += 1
            } else if c == "{" || c == "(" || c == "[" {
                current = current ?? ""
                depth += 1
                i += 1
            } else if c == "}" || c == ")" || c == "]" {
                depth = max(0, depth - 1)
                i += 1
            } else if current == nil && isWordStart(c) {
                let start = i
                while i < chars.count, isWordPart(chars[i]) { i += 1 }
                current = String(chars[start..<i]).uppercased()
            } else {
                current = current ?? ""
                i += 1
            }
        }
        if let current { keywords.append(current) }
        return keywords
    }

    /// `preferred_txN`, bound by no statement so far and neither bound nor
    /// mentioned by the one being appended, so no rename can land on a name
    /// another rename changes, or on a variable the statement sets itself.
    private func nextUniqueKey(preferred: String, besides statement: [String: SurrealValue], in sql: String) -> String {
        repeat {
            bindingCounter += 1
            let candidate = "\(preferred)_tx\(bindingCounter)"
            if bindings[candidate] == nil, statement[candidate] == nil, !sql.contains("$" + candidate) {
                return candidate
            }
        } while true
    }

    private func renameBinding(in sql: String, from oldKey: String, to newKey: String) -> String {
        // Leaves `$oldKey` inside strings, quoted identifiers and comments
        // alone, which a plain text replace would rewrite.
        SurrealQL.renameParameter(oldKey, to: newKey, in: sql)
    }
}
