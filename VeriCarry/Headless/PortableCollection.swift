import Foundation
import VeriCarryRuntimeContract

/// The export-import entry for hosts with no AppKit folder picker: the
/// `vericarry-server --collect <dir>` command and the settings windows' Collect button
/// both call this. The format detection, dedupe and write rules stay in
/// `MultiFormatCollection`; this only exposes its one-shot result outside the
/// module.
public enum PortableCollection {
    public struct Result: Sendable {
        public let summary: String
        public let failures: [String]
        public let written: Int
    }

    public static func importDirectory(
        _ root: URL,
        databaseURL: URL = ManagedPaths.databaseURL
    ) throws -> Result {
        let report = try MultiFormatCollection(databaseURL: databaseURL)
            .importDirectory(root)
        return Result(
            summary: report.summary, failures: report.failures, written: report.written)
    }
}
