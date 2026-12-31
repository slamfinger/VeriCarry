import Foundation
import XCTest
@testable import VeriCarryTray

/// The settings windows' Collect button runs the host's own `--collect` command;
/// these pin the argument, the returned report and the failure message without
/// touching real exports.
final class CollectionBootstrapTests: XCTestCase {
    func testEmptyDirectoryIsRefusedBeforeLaunchingAnything() {
        XCTAssertThrowsError(try CollectionBootstrap.collect(
            directory: "  ",
            serverExecutable: URL(fileURLWithPath: "/nonexistent/vericarry-server"),
            environment: [:])
        ) { error in
            XCTAssertTrue(error.localizedDescription.contains("导出目录"),
                          error.localizedDescription)
        }
    }

    #if !os(Windows)
    func testCollectPassesTheDirectoryAndReturnsTheReport() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let server = try writeFakeServer(
            in: root,
            body: """
            test "$1" = "--collect" || exit 9
            test -d "$2" || exit 8
            echo "vericarry-server: 扫描 1 个文件，识别 1，轮次 1，入库 1（md-export:1）"
            """)

        let report = try CollectionBootstrap.collect(
            directory: root.path,
            serverExecutable: server,
            environment: ["PATH": "/usr/bin:/bin"])

        XCTAssertTrue(report.contains("md-export:1"), report)
    }

    func testCollectFailureCarriesTheHostsOutput() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let server = try writeFakeServer(
            in: root,
            body: """
            echo "vericarry-server: --collect needs an existing directory: /nope" >&2
            exit 1
            """)

        XCTAssertThrowsError(try CollectionBootstrap.collect(
            directory: root.path,
            serverExecutable: server,
            environment: ["PATH": "/usr/bin:/bin"])
        ) { error in
            let message = error.localizedDescription
            XCTAssertTrue(message.contains("1"), message)
            XCTAssertTrue(message.contains("existing directory"), message)
        }
    }
    #endif

    private func makeRoot() throws -> URL {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("collection-bootstrap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    #if !os(Windows)
    private func writeFakeServer(in root: URL, body: String) throws -> URL {
        let server = root.appendingPathComponent("vericarry-server")
        try ("#!/bin/sh\n" + body + "\n").write(to: server, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: server.path)
        return server
    }
    #endif
}
