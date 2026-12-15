import Foundation

/// Checks the CBOR decoder can't make on its own: PotentCBOR keeps the last
/// of two equal map keys, so duplicates are found by walking the raw bytes.
enum CBORStructure {
    /// Throws if any map in `data` repeats a text key. Other malformed input
    /// is left to the decoder.
    static func checkDuplicateKeys(_ data: Data) throws {
        var reader = Reader(data)
        try reader.item(depth: 0)
    }

    /// Every reply passes through here before it is decoded, so the walk
    /// copies no string and allocates nothing for a map.
    private struct Reader {
        /// The message, followed by the joined bytes of any text key that
        /// came in chunks, so that every key is a range of one buffer.
        var bytes: [UInt8]
        /// Where the message ends.
        let end: Int
        var offset = 0
        /// The text keys of the maps being read, innermost last.
        var keys: [Range<Int>] = []

        static let maxDepth = 512

        init(_ data: Data) {
            bytes = [UInt8](data)
            end = bytes.count
        }

        mutating func byte() throws -> UInt8 {
            guard offset < end else { throw malformed }
            defer { offset += 1 }
            return bytes[offset]
        }

        var malformed: SurrealError { SurrealError.invalidResponse("Malformed CBOR.") }

        /// The argument of an initial byte, or `nil` for an indefinite length.
        mutating func argument(_ info: UInt8) throws -> UInt64? {
            switch info {
            case 0..<24:
                return UInt64(info)
            case 24, 25, 26, 27:
                var value: UInt64 = 0
                for _ in 0..<(1 << (info - 24)) {
                    value = value << 8 | UInt64(try byte())
                }
                return value
            case 31:
                return nil
            default:
                throw malformed
            }
        }

        mutating func take(_ count: UInt64) throws -> Range<Int> {
            guard count <= UInt64(end - offset) else { throw malformed }
            defer { offset += Int(count) }
            return offset..<offset + Int(count)
        }

        mutating func atBreak() -> Bool {
            guard offset < end, bytes[offset] == 0xFF else { return false }
            offset += 1
            return true
        }

        /// Skips one item. A text string in key position joins `keys`.
        mutating func item(depth: Int, isKey: Bool = false) throws {
            guard depth < Self.maxDepth else { throw SurrealError.invalidResponse("CBOR nested too deeply.") }
            let initial = try byte()
            let major = initial >> 5
            let length = try argument(initial & 0x1F)
            switch major {
            case 2, 3:
                let isKey = isKey && major == 3
                if let length {
                    let content = try take(length)
                    if isKey { keys.append(content) }
                } else {
                    let joined = bytes.count
                    while !atBreak() {
                        // Each chunk is a definite string of the same major type.
                        let chunk = try byte()
                        guard chunk >> 5 == major, let size = try argument(chunk & 0x1F) else { throw malformed }
                        let content = try take(size)
                        if isKey {
                            for index in content { bytes.append(bytes[index]) }
                        }
                    }
                    if isKey { keys.append(joined..<bytes.count) }
                }
            case 4:
                if let length {
                    for _ in 0..<length { try item(depth: depth + 1) }
                } else {
                    while !atBreak() { try item(depth: depth + 1) }
                }
            case 5:
                let first = keys.count
                if let length {
                    for _ in 0..<length { try pair(depth: depth) }
                } else {
                    while !atBreak() { try pair(depth: depth) }
                }
                try checkDistinct(from: first)
                keys.removeSubrange(first...)
            case 6:
                guard length != nil else { throw malformed }
                try item(depth: depth + 1)
            default:
                // Integers, simple values and floats: their bytes were read
                // with the argument. A bare break is malformed.
                guard length != nil else { throw malformed }
            }
        }

        private mutating func pair(depth: Int) throws {
            try item(depth: depth + 1, isKey: true)
            try item(depth: depth + 1)
        }

        /// Throws if two of the keys from `first` on are the same text.
        /// Sorted, equal keys are neighbours, which for the handful of keys
        /// a map has costs less than hashing them, and for a huge map no
        /// more than n log n.
        private mutating func checkDistinct(from first: Int) throws {
            guard keys.count - first > 1 else { return }
            let bytes = bytes
            func precedes(_ a: Range<Int>, _ b: Range<Int>) -> Bool {
                if a.count != b.count { return a.count < b.count }
                for index in 0..<a.count where bytes[a.lowerBound + index] != bytes[b.lowerBound + index] {
                    return bytes[a.lowerBound + index] < bytes[b.lowerBound + index]
                }
                return false
            }
            keys[first...].sort(by: precedes)
            for index in (first + 1)..<keys.count where !precedes(keys[index - 1], keys[index]) {
                throw SurrealError.invalidResponse("CBOR map repeats the key \"\(String(decoding: bytes[keys[index]], as: UTF8.self))\".")
            }
        }
    }
}

enum DecimalText {
    /// The largest decimal mantissa, 2^96 - 1.
    private static let maxMantissa = "79228162514264337593543950335"

    /// Whether `text` (already `isDecimalText`) is a decimal the server can
    /// hold exactly: a mantissa of at most 96 bits and at most 28
    /// fractional digits.
    static func fits(_ text: String) -> Bool {
        var body = Substring(text)
        if body.hasPrefix("-") { body = body.dropFirst() }
        var exponent = 0
        if let e = body.firstIndex(where: { $0 == "e" || $0 == "E" }) {
            guard let value = Int(body[body.index(after: e)...]) else { return false }
            exponent = value
            body = body[..<e]
        }
        let parts = body.split(separator: ".", omittingEmptySubsequences: false)
        let fraction = parts.count > 1 ? parts[1] : ""
        var digits = String(parts[0] + fraction)
        var scale = fraction.count - exponent
        if scale < 0 {
            digits += String(repeating: "0", count: -scale)
            scale = 0
        }
        guard scale <= 28 else { return false }
        let mantissa = digits.drop { $0 == "0" }
        return mantissa.count < maxMantissa.count
            || (mantissa.count == maxMantissa.count && mantissa <= Substring(maxMantissa))
    }
}
