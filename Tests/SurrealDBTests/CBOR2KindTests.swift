import Foundation
import PotentCBOR
import SurrealConformance
import Testing
@testable import SurrealDB

/// SurrealDB 4.0's date, time, timestamp, interval, bigdecimal and regex:
/// their cbor.2 tags, what plain cbor and JSON carry in their place, and
/// their text. The bytes are surrealdb-protocol's.
@Suite struct CBOR2KindTests {
    private static let tagged: [(SurrealValue, String)] = [
        (.date(daysSinceEpoch: 19_782), "d864194d46"),
        (.date(daysSinceEpoch: -1), "d86420"),
        (.time(nanoseconds: 45_296_789_000_000), "d8bd1b000029327b048f40"),
        (.timestamp(seconds: -1, nanoseconds: 500_000_000), "d8be82201a1dcd6500"),
        (.interval(months: 14, days: 3, microseconds: 14_706_500_000), "d8bf830e031b000000036c9361a0"),
        (.interval(months: 0, days: 0, microseconds: -1_500_000), "d8bf8300003a0016e35f"),
        (.bigDecimal("79228162514264337593543950336.50"), "d8c0782037393232383136323531343236343333373539333534333935303333362e3530"),
        (.regex("a.*"), "d8c163612e2a"),
    ]

    private func encoded(_ value: SurrealValue, _ dialect: CBORDialect) throws -> Data {
        try CBORSurrealCodec.checkEncodable(value)
        return try CBORSerialization.data(from: CBORSurrealCodec.toCBOR(value, dialect: dialect))
    }

    @Test func cbor2CarriesEachKindInItsOwnTag() throws {
        for (value, hex) in Self.tagged {
            let bytes = try TypedJSON.bytes(fromHex: hex)
            #expect(try CBORSurrealCodec.decodeValue(bytes, dialect: .cbor2) == value)
            #expect(try encoded(value, .cbor2) == bytes, "\(value)")
        }
    }

    @Test func plainCBORRefusesTheTags() throws {
        for (value, hex) in Self.tagged {
            #expect(throws: SurrealError.self, "\(value)") {
                try CBORSurrealCodec.decodeValue(TypedJSON.bytes(fromHex: hex), dialect: .cbor)
            }
        }
    }

    @Test func plainCBORSendsWhatAServerReadsBack() throws {
        // A date and a timestamp as the datetime the server widens them to.
        #expect(try encoded(.date(daysSinceEpoch: 19_782), .cbor) == TypedJSON.bytes(fromHex: "cc821a65dfc90000"))
        #expect(try encoded(.timestamp(seconds: 1_704_110_400, nanoseconds: 1), .cbor) == TypedJSON.bytes(fromHex: "cc821a6592a94001"))
        // A bigdecimal as a decimal when it fits one, else as text.
        #expect(try CBORSurrealCodec.decodeValue(encoded(.bigDecimal("1.50"), .cbor)) == .decimal("1.50"))
        #expect(try CBORSurrealCodec.decodeValue(encoded(.bigDecimal("79228162514264337593543950336"), .cbor)) == .string("79228162514264337593543950336"))
        // The rest as the text a cast reads.
        #expect(try CBORSurrealCodec.decodeValue(encoded(.time(nanoseconds: 45_296_789_000_000), .cbor)) == .string("12:34:56.789"))
        #expect(try CBORSurrealCodec.decodeValue(encoded(.interval(months: 14, days: 3, microseconds: 14_706_500_000), .cbor)) == .string("P1Y2M3DT4H5M6.5S"))
        #expect(try CBORSurrealCodec.decodeValue(encoded(.regex("a.*"), .cbor)) == .string("a.*"))
    }

    @Test(arguments: [
        "d8641a05a9fc3d",          // a date past infinity
        "d8641a80000000",          // a date past i32
        "d8bd1b00004e94914f0001",  // a time past 24:00:00
        "d8be82001a3b9aca00",      // a timestamp with a billion nanoseconds
        "d8be8100",                // a timestamp of one part
        "d8bf820000",              // an interval of two parts
        "d8c0634e614e",            // the bigdecimal NaN
        "d8c101",                  // a regex that is an integer
        "c8826174d86401",          // a date as a record id key
    ])
    func malformedValuesAreRefused(_ hex: String) throws {
        #expect(throws: SurrealError.self) {
            try CBORSurrealCodec.decodeValue(TypedJSON.bytes(fromHex: hex), dialect: .cbor2)
        }
    }

    @Test func valuesTheServerRefusesAreNotSent() {
        let refused: [SurrealValue] = [
            .date(daysSinceEpoch: .max),
            .time(nanoseconds: 86_400_000_000_001),
            .timestamp(seconds: 0, nanoseconds: 1_000_000_000),
            .timestamp(seconds: .min, nanoseconds: 0),
            .bigDecimal("1,5"),
            .array([.bigDecimal("NaN")]),
        ]
        for value in refused {
            #expect(throws: EncodingError.self, "\(value)") { try CBORSurrealCodec.checkEncodable(value) }
            // Its text is still safe to ask for.
            _ = value.sqlLiteral
        }
    }

    @Test func textIsTheServers() throws {
        let lastDayOfYearMinusOne = Int32(SurrealValue.daysFromCivil(year: -1, month: 12, day: 31))
        let texts: [(SurrealValue, String)] = [
            (.date(daysSinceEpoch: 19_782), "2024-02-29"),
            (.date(daysSinceEpoch: 2_932_897), "+10000-01-01"),
            (.date(daysSinceEpoch: lastDayOfYearMinusOne), "-0001-12-31"),
            (.date(daysSinceEpoch: 95_026_236), "infinity"),
            (.date(daysSinceEpoch: -96_465_292), "-infinity"),
            (.time(nanoseconds: 86_400_000_000_000), "24:00:00"),
            (.time(nanoseconds: 1), "00:00:00.000000001"),
            (.timestamp(seconds: -1, nanoseconds: 500_000_000), "1969-12-31T23:59:59.500"),
            (.timestamp(seconds: 1_704_110_400, nanoseconds: 1_000), "2024-01-01T12:00:00.000001"),
            (.timestamp(seconds: 8_210_266_876_799, nanoseconds: 999_999_999), "infinity"),
            (.timestamp(seconds: -8_334_601_228_800, nanoseconds: 0), "-infinity"),
            (.interval(months: 0, days: 0, microseconds: 0), "PT0S"),
            (.interval(months: -1, days: 0, microseconds: 0), "P-1M"),
            (.interval(months: 0, days: 7, microseconds: 0), "P7D"),
            (.interval(months: 10, days: 3, microseconds: -14_093_500_000), "P10M3DT-3H-54M-53.5S"),
            (.bigDecimal("1e40"), "1" + String(repeating: "0", count: 40)),
            (.bigDecimal("1.5E-30"), "0.0000000000000000000000000000015"),
            (.bigDecimal("+007.50"), "7.50"),
            (.bigDecimal("-0.00"), "0.00"),
            (.bigDecimal(".5"), "0.5"),
            (.regex(#"^\d+$"#), #"^\d+$"#),
        ]
        for (value, text) in texts {
            #expect(value.textForm == text)
            // JSON carries the text, and a cast in SurrealQL reads it.
            #expect(try JSONDecoder().decode(String.self, from: JSONEncoder().encode(value)) == text)
            #expect(value.sqlLiteral == "<\(value.kindName)>" + SurrealQL.quote(text))
        }
    }

    @Test func bigDecimalTextFollowsTheServersGrammarAndLimits() {
        for text in ["", ".", "1,5", " 1.5", "NaN", "Infinity", "1e", "1e1.5", "٣", "1e147456", "1e-294912"] {
            #expect(SurrealValue.canonicalBigDecimal(text) == nil, "\(text)")
        }
        #expect(SurrealValue.canonicalBigDecimal("1e147454")?.count == 147_455)
        #expect(SurrealValue.canonicalBigDecimal("5.") == "5")
    }

    @Test func decodesIntoSwiftTypesAsPlainCBORWould() throws {
        struct Row: Decodable {
            var born: Date
            var seen: Date
            var opens: String
            var every: String
        }
        let row = try SurrealValue.object([
            "born": .date(daysSinceEpoch: 19_782),
            "seen": .timestamp(seconds: 1_704_110_400, nanoseconds: 500_000_000),
            "opens": .time(nanoseconds: 45_296_789_000_000),
            "every": .interval(months: 1, days: 0, microseconds: 0),
        ]).decode(Row.self)
        #expect(row.born == Date(timeIntervalSince1970: 1_709_164_800))
        #expect(row.seen == Date(timeIntervalSince1970: 1_704_110_400.5))
        #expect(row.opens == "12:34:56.789")
        #expect(row.every == "P1M")
    }

    @Test func typedParametersCastToTheKind() {
        #expect(SurrealQL.typedParameter("d", for: .date(daysSinceEpoch: 0)) == "<date>$d")
        #expect(SurrealQL.typedParameter("b", for: .bigDecimal("1")) == "<bigdecimal>$b")
    }
}
