import Foundation
import XCTest

@testable import VeriCarry

final class CloudAPIRuntimeTests: XCTestCase {
    /// A cloud route id is the vendor's model name (owner 2026-12-02 removed the `cloud:` prefix).
    /// Local ids avoid collision by shape: always HF `org/name`, always with a `/`.
    func testCloudRouteRegistryPublishesAndRemovesBareModelName() throws {
        let profile = CloudAPIProfile(
            name: "OpenAI-compatible",
            baseURL: "https://api.example.com/v1",
            model: "reasoning-model")
        let provider = try CloudAPIGenerationProvider(profile: profile, apiKey: "test-key")
        let routes = CloudAPIRouteRegistry()

        XCTAssertTrue(routes.modelEntries.isEmpty)
        XCTAssertFalse(routes.contains(modelID: "reasoning-model"))

        routes.install(provider)
        XCTAssertEqual(routes.modelIDs, ["reasoning-model"])
        XCTAssertEqual(routes.defaultModelID, "reasoning-model")
        XCTAssertTrue(routes.contains(modelID: "reasoning-model"))
        let entry = try XCTUnwrap(routes.modelEntries.first)
        XCTAssertEqual(entry["id"] as? String, "reasoning-model")
        let vericarry = try XCTUnwrap(entry["vericarry"] as? [String: Any])
        XCTAssertEqual(vericarry["runtime"] as? String, "cloud_api")
        XCTAssertEqual(vericarry["kv_representation"] as? String, "unsupported")
        XCTAssertEqual(vericarry["local_kv_continuation"] as? Bool, false)

        routes.install(nil)
        XCTAssertTrue(routes.modelEntries.isEmpty)
        XCTAssertFalse(routes.contains(modelID: "reasoning-model"))
    }

    func testCloudCancellationDoesNotFallThroughForLocalRequestIDs() throws {
        let profile = CloudAPIProfile(
            name: "OpenAI-compatible",
            baseURL: "https://api.example.com/v1",
            model: "reasoning-model")
        let provider = try CloudAPIGenerationProvider(profile: profile, apiKey: "test-key")
        let routes = CloudAPIRouteRegistry()
        routes.install(provider)

        XCTAssertFalse(routes.cancel(requestId: "local-runtime-request"))
        XCTAssertEqual(routes.activeRequestCount, 0)
        XCTAssertEqual(provider.activeRequestCount, 0)
    }

    func testProfileAppendsChatCompletionsToConfiguredPrefix() throws {
        let profile = CloudAPIProfile(
            name: "OpenAI-compatible",
            baseURL: "https://api.example.com/provider/v1/",
            model: "reasoning-model")

        XCTAssertEqual(
            try profile.chatCompletionsURL().absoluteString,
            "https://api.example.com/provider/v1/chat/completions")
        XCTAssertNoThrow(try profile.validate())
    }

    func testProfileRejectsInsecureRemoteHTTPButAllowsLoopbackDevelopmentEndpoint() throws {
        let remote = CloudAPIProfile(
            baseURL: "http://api.example.com/v1",
            model: "test-model")
        XCTAssertThrowsError(try remote.chatCompletionsURL()) { error in
            XCTAssertEqual(error as? CloudAPIProfileError, .insecureBaseURL)
        }

        let local = CloudAPIProfile(
            baseURL: "http://127.0.0.1:8080/v1",
            model: "test-model")
        XCTAssertEqual(
            try local.chatCompletionsURL().absoluteString,
            "http://127.0.0.1:8080/v1/chat/completions")
    }

    /// Same model id may be declared on two wires at once: the route table is
    /// keyed by (wire, name), so neither declaration displaces the other.
    func testSameModelIDCoexistsOnTwoWires() throws {
        let responses = CloudAPIProfile(
            name: "responses", baseURL: "https://api.example.com/v1",
            model: "deepseek-v4.1-flash-1214", wire: .responses)
        let anthropic = CloudAPIProfile(
            name: "anthropic", baseURL: "https://api.example.com/apps/anthropic",
            model: "deepseek-v4.1-flash-1214", wire: .anthropic)

        let routes = CloudAPIRouteRegistry()
        routes.credentialReader = { _ in "test-key" }
        routes.install([
            try CloudAPIGenerationProvider(profile: responses, apiKey: "k"),
            try CloudAPIGenerationProvider(profile: anthropic, apiKey: "k"),
        ])

        XCTAssertEqual(routes.modelIDs, ["deepseek-v4.1-flash-1214"])
        XCTAssertEqual(routes.modelEntries.count, 2)
        XCTAssertEqual(routes.wires(forModelID: "deepseek-v4.1-flash-1214"),
                       [.responses, .anthropic])
        XCTAssertEqual(
            routes.passthroughRoute(
                modelID: "deepseek-v4.1-flash-1214", wire: .anthropic)?.profile.wire,
            .anthropic)
        XCTAssertEqual(
            routes.passthroughRoute(
                modelID: "deepseek-v4.1-flash-1214", wire: .responses)?.profile.wire,
            .responses)
        XCTAssertNil(routes.passthroughRoute(
            modelID: "deepseek-v4.1-flash-1214", wire: .chat))
    }

    /// An alias is the client-facing route id; the upstream body keeps the
    /// declared model (`provider_model`, `profile.model`).
    func testAliasRouteKeepsUpstreamModel() throws {
        let anthropic = CloudAPIProfile(
            name: "anthropic", baseURL: "https://api.example.com/apps/anthropic",
            model: "deepseek-v4.1-flash-1214", alias: "claude-sonnet-5",
            wire: .anthropic)
        let provider = try CloudAPIGenerationProvider(
            profile: anthropic, apiKey: "k",
            model: "deepseek-v4.1-flash-1214", routeID: "claude-sonnet-5")
        XCTAssertEqual(provider.routeModelID, "claude-sonnet-5")
        XCTAssertEqual(provider.providerModelID, "deepseek-v4.1-flash-1214")
        XCTAssertEqual(provider.profile.model, "deepseek-v4.1-flash-1214",
                       "the body sent upstream reads profile.model")

        let routes = CloudAPIRouteRegistry()
        routes.install([provider])
        XCTAssertEqual(routes.modelIDs, ["claude-sonnet-5"])
        let entry = try XCTUnwrap(routes.modelEntries.first)
        XCTAssertEqual(entry["id"] as? String, "claude-sonnet-5")
        XCTAssertEqual(entry["provider_model"] as? String, "deepseek-v4.1-flash-1214")
        let vericarry = try XCTUnwrap(entry["vericarry"] as? [String: Any])
        XCTAssertEqual(vericarry["wire"] as? String, "anthropic")
    }
}
