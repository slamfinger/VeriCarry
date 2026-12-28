import Foundation
import XCTest

@testable import VeriCarry

/// The wire is a declared table entry, not a probe result: one profile says which
/// protocol its upstream speaks, and VeriCarry only appends that protocol's path.
final class CloudAPIWireTests: XCTestCase {
    private let bailian = "https://token-plan.cn-beijing.maas.aliyuncs.com"

    func testLegacyProfileWithoutWireStillDecodes() throws {
        let legacy = Data("""
            {"id":"p1","name":"old","baseURL":"https://api.example.com/v1","model":"m"}
            """.utf8)
        let profile = try JSONDecoder().decode(CloudAPIProfile.self, from: legacy)
        XCTAssertEqual(profile.wire, .chat)
        XCTAssertEqual(profile.model, "m")
    }

    func testWireSurvivesRoundTrip() throws {
        var profile = CloudAPIProfile(
            name: "bailian", baseURL: "\(bailian)/compatible-mode/v1", model: "qwen3.8-max")
        profile.wire = .responses
        let decoded = try JSONDecoder().decode(
            CloudAPIProfile.self, from: JSONEncoder().encode(profile))
        XCTAssertEqual(decoded.wire, .responses)
    }

    func testUnknownWireFallsBackToChat() throws {
        let payload = Data("""
            {"id":"p2","name":"x","baseURL":"https://api.example.com/v1",
             "model":"m","wire":"grpc"}
            """.utf8)
        let profile = try JSONDecoder().decode(CloudAPIProfile.self, from: payload)
        XCTAssertEqual(profile.wire, .chat)
    }

    func testEachWireAppendsItsOwnPath() throws {
        func url(_ wire: CloudAPIProfile.Wire, _ base: String) throws -> String {
            var profile = CloudAPIProfile(baseURL: base)
            profile.wire = wire
            return try profile.wireURL().absoluteString
        }

        XCTAssertEqual(
            try url(.chat, "\(bailian)/compatible-mode/v1"),
            "\(bailian)/compatible-mode/v1/chat/completions")
        XCTAssertEqual(
            try url(.responses, "\(bailian)/compatible-mode/v1"),
            "\(bailian)/compatible-mode/v1/responses")
        XCTAssertEqual(
            try url(.anthropic, "\(bailian)/apps/anthropic"),
            "\(bailian)/apps/anthropic/v1/messages")
    }

    func testAnthropicProfileValidatesWithItsOwnEndpoint() throws {
        var profile = CloudAPIProfile(
            name: "bailian-anthropic", baseURL: "\(bailian)/apps/anthropic")
        profile.wire = .anthropic
        XCTAssertNoThrow(try profile.validate())
    }

    /// Alias is optional: absent or blank decodes to nil, a real one survives a
    /// round trip, and the endpoint path table stays the one source of paths.
    func testAliasIsOptionalAndSurvivesRoundTrip() throws {
        let profile = CloudAPIProfile(
            name: "bailian-anthropic",
            baseURL: "\(bailian)/apps/anthropic",
            model: "deepseek-v4.1-flash-1214",
            alias: "  claude-sonnet-5  ",
            wire: .anthropic)
        XCTAssertEqual(profile.alias, "claude-sonnet-5")
        let decoded = try JSONDecoder().decode(
            CloudAPIProfile.self, from: JSONEncoder().encode(profile))
        XCTAssertEqual(decoded.alias, "claude-sonnet-5")

        let withoutAlias = Data("""
            {"id":"p3","name":"x","baseURL":"https://api.example.com/v1",
             "model":"m","wire":"responses"}
            """.utf8)
        XCTAssertNil(try JSONDecoder().decode(
            CloudAPIProfile.self, from: withoutAlias).alias)
        let blankAlias = Data("""
            {"id":"p4","name":"x","baseURL":"https://api.example.com/v1",
             "model":"m","alias":"   "}
            """.utf8)
        XCTAssertNil(try JSONDecoder().decode(
            CloudAPIProfile.self, from: blankAlias).alias)

        XCTAssertEqual(CloudAPIProfile.Wire.chat.endpointPath, "/v1/chat/completions")
        XCTAssertEqual(CloudAPIProfile.Wire.responses.endpointPath, "/v1/responses")
        XCTAssertEqual(CloudAPIProfile.Wire.anthropic.endpointPath, "/v1/messages")
    }
}
