import Foundation
import XCTest
@testable import VeriCarryHTTPServer

/// Round-15 boundary: a non-empty but malformed `POST /v1/vericarry/is/reconcile`
/// body used to fall through to the defaults and run a full work-root reconcile
/// with a 200, while the caller believed its parameters applied. An absent body
/// still means the defaults; a present body must be a well-typed JSON object.
final class VericarryReconcileArgumentsTests: XCTestCase {

    func testAbsentBodyMeansDefaults() throws {
        let args = try HTTPServer.reconcileArguments(Data())
        XCTAssertEqual(args.category, "work")
        XCTAssertEqual(args.maxAgeSeconds, 0)
    }

    func testValidObjectIsHonoured() throws {
        let body = Data(#"{"category":"reference","max_age_seconds":120}"#.utf8)
        let args = try HTTPServer.reconcileArguments(body)
        XCTAssertEqual(args.category, "reference")
        XCTAssertEqual(args.maxAgeSeconds, 120)
    }

    func testEmptyObjectMeansDefaults() throws {
        let args = try HTTPServer.reconcileArguments(Data("{}".utf8))
        XCTAssertEqual(args.category, "work")
        XCTAssertEqual(args.maxAgeSeconds, 0)
    }

    func testMalformedJSONIsRefused() {
        XCTAssertThrowsError(try HTTPServer.reconcileArguments(Data("{not json".utf8)))
    }

    func testNonObjectJSONIsRefused() {
        XCTAssertThrowsError(try HTTPServer.reconcileArguments(Data("[1,2]".utf8)))
        XCTAssertThrowsError(try HTTPServer.reconcileArguments(Data("\"work\"".utf8)))
        XCTAssertThrowsError(try HTTPServer.reconcileArguments(Data("42".utf8)))
    }

    func testWrongTypedFieldsAreRefused() {
        XCTAssertThrowsError(
            try HTTPServer.reconcileArguments(Data(#"{"category":42}"#.utf8)))
        XCTAssertThrowsError(
            try HTTPServer.reconcileArguments(Data(#"{"category":""}"#.utf8)))
        XCTAssertThrowsError(
            try HTTPServer.reconcileArguments(Data(#"{"max_age_seconds":"soon"}"#.utf8)))
        XCTAssertThrowsError(
            try HTTPServer.reconcileArguments(Data(#"{"max_age_seconds":-5}"#.utf8)))
    }

    func testZeroMaxAgeIsExplicitlyLegal() throws {
        let args = try HTTPServer.reconcileArguments(Data(#"{"max_age_seconds":0}"#.utf8))
        XCTAssertEqual(args.maxAgeSeconds, 0)
    }
}
