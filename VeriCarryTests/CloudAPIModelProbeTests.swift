import Foundation
import XCTest

@testable import VeriCarry

/// The key stays inside VeriCarry; VeriCarry asks the vendor which models exist. This file covers "how to
/// read it" and "when one declaration yields several models, does the routing table gain rows".
final class CloudAPIModelProbeTests: XCTestCase {
    func testParsesOpenAICompatibleModelList() {
        let data = Data("""
            {"object":"list","data":[
              {"id":"deepseek-chat","object":"model"},
              {"id":"deepseek-reasoner","object":"model"}
            ]}
            """.utf8)

        XCTAssertEqual(
            OpenAICompatibleClient.parseModelIDs(data),
            ["deepseek-chat", "deepseek-reasoner"])
    }

    func testParsesTolerantShapesAndKeepsFirstOccurrenceOrder() {
        let modelsKey = Data("""
            {"models":["a",{"name":"b"},"a","  c  "]} 
            """.utf8)
        XCTAssertEqual(
            OpenAICompatibleClient.parseModelIDs(modelsKey), ["a", "b", "c"])

        let bareArray = Data(#"[{"id":"only"}]"#.utf8)
        XCTAssertEqual(OpenAICompatibleClient.parseModelIDs(bareArray), ["only"])
    }

    func testUnreadableListIsEmptyNotFabricated() {
        XCTAssertEqual(OpenAICompatibleClient.parseModelIDs(Data("not json".utf8)), [])
        XCTAssertEqual(OpenAICompatibleClient.parseModelIDs(Data("{}".utf8)), [])
        XCTAssertEqual(OpenAICompatibleClient.parseModelIDs(Data(#"{"data":[]}"#.utf8)), [])
        XCTAssertEqual(OpenAICompatibleClient.parseModelIDs(Data("null".utf8)), [])
    }

    /// Context length only repeats the vendor's value; unreported means nil, not a 128k fallback.
    func testParsesReportedModelFactsAndLeavesMissingOnesEmpty() {
        let data = Data("""
            {"data":[
              {"id":"a","display_name":"Model A","context_length":1000000},
              {"id":"b","max_model_len":32768},
              {"id":"c"}
            ]}
            """.utf8)

        XCTAssertEqual(OpenAICompatibleClient.parseModels(data), [
            ProbedCloudModel(id: "a", contextWindow: 1_000_000),
            ProbedCloudModel(id: "b", contextWindow: 32_768),
            ProbedCloudModel(id: "c", contextWindow: nil),
        ])
    }

    /// A reported window must win over the 200K declaration, otherwise
    /// occupancy is scored against the wrong number. Unreported cloud models
    /// keep the declaration; local models get nothing we did not observe.
    func testReportedWindowOverridesDeclaredValue() {
        let data = Data(#"{"data":[{"id":"window-probe-model","context_window":1048576}]}"#.utf8)
        _ = OpenAICompatibleClient.parseModels(data)

        XCTAssertEqual(ModelContextWindow.tokens(for: "window-probe-model"), 1_048_576)
        XCTAssertEqual(
            ModelContextWindow.tokens(for: "window-probe-unreported"),
            ModelContextWindow.cloudDeclared)
        XCTAssertNil(ModelContextWindow.tokens(for: "mlx-community/window-probe-local"))
    }

    /// Same id, different reports: the lookup cannot tell which profile spoke,
    /// so the smaller window wins and the reading can only overstate occupancy.
    func testSmallestReportedWindowWinsForTheSameID() {
        _ = OpenAICompatibleClient.parseModels(
            Data(#"{"data":[{"id":"window-probe-collide","context_window":500000}]}"#.utf8))
        XCTAssertEqual(ModelContextWindow.tokens(for: "window-probe-collide"), 500_000)

        _ = OpenAICompatibleClient.parseModels(
            Data(#"{"data":[{"id":"window-probe-collide","context_window":1000000}]}"#.utf8))
        XCTAssertEqual(ModelContextWindow.tokens(for: "window-probe-collide"), 500_000)
    }

    func testModelEntryCarriesContextWindowOnlyWhenTheProviderReportedIt() throws {
        let profile = CloudAPIProfile(
            name: "Provider A",
            baseURL: "https://api.example.com/v1",
            model: "")
        let known = try CloudAPIGenerationProvider(
            profile: profile, apiKey: "test-key",
            model: "model-a", contextWindow: 1_000_000)
        let unknown = try CloudAPIGenerationProvider(
            profile: profile, apiKey: "test-key", model: "model-b")

        let knownVericarry = try XCTUnwrap(known.modelEntry["vericarry"] as? [String: Any])
        XCTAssertEqual(knownVericarry["context_window"] as? Int, 1_000_000)
        let unknownVericarry = try XCTUnwrap(unknown.modelEntry["vericarry"] as? [String: Any])
        XCTAssertNil(unknownVericarry["context_window"])

        // One name per row. A second, human-facing name is what an Agent client
        // imports instead of the model: the row said "Cloud API · <profile>"
        // while the route upstream is `model-a`.
        XCTAssertEqual(known.modelEntry["id"] as? String, "model-a")
        XCTAssertNil(known.modelEntry["display_name"])
    }

    func testProfileModelListURLSitsNextToChatCompletions() throws {
        let profile = CloudAPIProfile(
            name: "OpenAI-compatible",
            baseURL: "https://api.example.com/provider/v1/",
            model: "")
        XCTAssertEqual(
            try profile.modelsURL().absoluteString,
            "https://api.example.com/provider/v1/models")
        XCTAssertNoThrow(try profile.validate())
    }

    /// One declaration probing two models adds two `/v1/models` rows, displacing nothing else.
    func testOneDeclarationWithSeveralProbedModelsPublishesEachAsItsOwnRoute() throws {
        let profile = CloudAPIProfile(
            name: "Provider A",
            baseURL: "https://api.example.com/v1",
            model: "")
        let other = CloudAPIProfile(
            name: "Provider B",
            baseURL: "https://api.other.example.com/v1",
            model: "fallback-model")
        let routes = CloudAPIRouteRegistry()

        routes.install([
            try CloudAPIGenerationProvider(
                profile: profile, apiKey: "test-key", model: "model-b"),
            try CloudAPIGenerationProvider(
                profile: profile, apiKey: "test-key", model: "model-a"),
            try CloudAPIGenerationProvider(profile: other, apiKey: "test-key"),
        ])

        XCTAssertEqual(routes.modelIDs, [
            "fallback-model", "model-a", "model-b",
        ])
        XCTAssertEqual(routes.modelEntries.count, 3)
        XCTAssertEqual(routes.defaultModelID, "fallback-model")
        XCTAssertTrue(routes.contains(modelID: "model-a"))
        XCTAssertTrue(routes.contains(modelID: "model-b"))
    }

    /// A successful probe must not fail just because the profile has no model; `model` is fallback.
    func testProbedModelBuildsProviderEvenWithEmptyProfileModel() throws {
        let profile = CloudAPIProfile(
            name: "Provider A",
            baseURL: "https://api.example.com/v1",
            model: "")
        let provider = try CloudAPIGenerationProvider(
            profile: profile, apiKey: "test-key", model: "probed-model")
        XCTAssertEqual(provider.routeModelID, "probed-model")
        XCTAssertEqual(provider.providerModelID, "probed-model")

        XCTAssertThrowsError(
            try CloudAPIGenerationProvider(profile: profile, apiKey: "test-key"))
    }

    /// A name one vendor lists on two wires (its responses and anthropic
    /// endpoints): the probe installs every profile that lists it, not only
    /// the first one the loop meets.
    func testProbeInstallsEveryWireThatListsTheName() async throws {
        let responses = CloudAPIProfile(
            name: "responses", baseURL: "https://api.example.com/v1",
            model: "later-model", wire: .responses)
        let anthropic = CloudAPIProfile(
            name: "anthropic", baseURL: "https://api.example.com/apps/anthropic",
            model: "later-model", wire: .anthropic)
        let routes = CloudAPIRouteRegistry()
        routes.configuredProfiles = { [responses, anthropic] }
        routes.credentialReader = { _ in "test-key" }
        routes.profileModelLoader = { _, _ in
            [ProbedCloudModel(id: "later-model", contextWindow: nil)]
        }

        let outcome = await routes.probe(modelID: "later-model")

        XCTAssertEqual(outcome, .listed)
        XCTAssertEqual(
            routes.wires(forModelID: "later-model"), [.responses, .anthropic])
        XCTAssertNotNil(
            routes.passthroughRoute(modelID: "later-model", wire: .responses))
        XCTAssertNotNil(
            routes.passthroughRoute(modelID: "later-model", wire: .anthropic))
    }
}
