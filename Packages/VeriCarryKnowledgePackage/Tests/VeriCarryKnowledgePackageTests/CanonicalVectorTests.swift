import XCTest
@testable import VeriCarryKnowledgePackage

/// T24 (part): both implementations run the same RFC 8785 vector file.
/// The Swift canonicaliser has to reproduce every `canonical` string and its
/// sha256 from the raw `input` bytes, and has to reject every `invalid` input
/// with `KP-JSON-001` — floats, NaN/Infinity, duplicate keys, BOM, bad UTF-8.
final class CanonicalVectorTests: XCTestCase {

    func testRFC8785ValidVectors() throws {
        let doc = try TestSupport.loadJSON(Repo.vectorsURL)
        let valid = doc["valid"]!.arrayValue!
        XCTAssertGreaterThan(valid.count, 0, "vectors.json has no valid vectors")

        for testCase in valid {
            let name = testCase["name"]!.stringValue!
            let input = testCase["input"]!.stringValue!
            let canonical = testCase["canonical"]!.stringValue!
            let sha = testCase["sha256"]!.stringValue!

            let parsed = try StrictJSON.parse(Data(input.utf8))
            let encoded = CanonicalJSON.encode(parsed)
            XCTAssertEqual(encoded, canonical, "valid vector \(name): canonical text differs")
            XCTAssertEqual(KPDigest.sha256Hex(encoded), sha, "valid vector \(name): sha256 differs")
        }
    }

    func testRFC8785InvalidVectorsRejected() throws {
        let doc = try TestSupport.loadJSON(Repo.vectorsURL)
        let invalid = doc["invalid"]!.arrayValue!
        XCTAssertGreaterThan(invalid.count, 0, "vectors.json has no invalid vectors")

        for testCase in invalid {
            let name = testCase["name"]!.stringValue!
            let data: Data
            if let input = testCase["input"]?.stringValue {
                data = Data(input.utf8)
            } else if let hex = testCase["input_hex"]?.stringValue {
                data = Data(TestSupport.hexBytes(hex))
            } else {
                XCTFail("invalid vector \(name) has neither input nor input_hex")
                continue
            }
            XCTAssertThrowsError(try StrictJSON.parse(data), "invalid vector \(name) was accepted") { error in
                XCTAssertEqual((error as? KnowledgePackageError)?.code, KPCode.jsonMalformed,
                               "invalid vector \(name) rejected with the wrong code")
            }
        }
    }

    func testKeySortIsUTF16CodeUnitOrder() throws {
        // The vector that separates RFC 8785 ordering from Swift's String <.
        let input = "{\"\\u20ac\":\"Euro\",\"\\r\":\"CR\",\"1\":\"One\",\"\\ufb33\":\"Hebrew\",\"\\ud83d\\ude00\":\"Emoji\",\"\\u0080\":\"C1\",\"\\u00f6\":\"ouml\"}"
        let parsed = try StrictJSON.parse(Data(input.utf8))
        XCTAssertEqual(CanonicalJSON.encode(parsed),
                       "{\"\\r\":\"CR\",\"1\":\"One\",\"\u{0080}\":\"C1\",\"\u{00f6}\":\"ouml\",\"\u{20ac}\":\"Euro\",\"\u{1f600}\":\"Emoji\",\"\u{fb33}\":\"Hebrew\"}")
        XCTAssertTrue(CanonicalJSON.utf16Less("a", "b"))
        XCTAssertTrue(CanonicalJSON.utf16Less("😀", "דּ"), "astral before U+FB33 in UTF-16 order")
    }
}
