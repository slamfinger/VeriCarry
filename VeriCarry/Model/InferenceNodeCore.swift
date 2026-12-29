import Foundation
#if os(Windows)
import WinSDK
#elseif canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The node constants and pure host-name rules every host needs, on every
/// platform.
///
/// The rest of `InferenceNodeDefaults` (the Bonjour LocalHostName read from the
/// dynamic store, LAN detection) is macOS shell code and stays in
/// `InferenceNodeCfg.swift`; these values are what a Windows/Linux host reads
/// before it has a shell at all.
public enum InferenceNodeDefaults {
    nonisolated public static let apiPort: Int = 8000
    nonisolated public static let defaultBindHost: String = "127.0.0.1"
    nonisolated public static let lanBindHost: String = "0.0.0.0"

    nonisolated public static func advertisedMDNSHost(
        systemLocalHostName: String?,
        fallbackHostName: String
    ) -> String {
        let systemName = systemLocalHostName?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return mdnsHost(
            from: (systemName?.isEmpty == false ? systemName : nil)
                ?? fallbackHostName
        )
    }

    nonisolated public static func mdnsHost(from hostName: String) -> String {
        let value = hostName.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !value.isEmpty else { return "localhost" }
        return value.contains(".") ? value : "\(value).local"
    }

    /// Classify literal loopback endpoints once for configuration and transport policy.
    /// Unknown and non-loopback values take the secure LAN path.
    nonisolated public static func isLoopbackBindHost(_ host: String) -> Bool {
        let normalized = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hostname = normalized.hasSuffix(".") ? String(normalized.dropLast()) : normalized
        if hostname == "localhost" || hostname.hasSuffix(".localhost") {
            return true
        }
        let unbracketed = normalized.hasPrefix("[") && normalized.hasSuffix("]")
            ? String(normalized.dropFirst().dropLast()) : normalized
        let addressOnly = unbracketed
            .split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false)
            .first.map(String.init) ?? unbracketed
        var ipv4 = in_addr()
        if addressOnly.withCString({ inet_pton(AF_INET, $0, &ipv4) }) == 1 {
            // `inet_pton` writes network order, so the first byte is the first
            // octet. Winsock's `in_addr` hides the address inside a union, so
            // the bytes are read rather than a named field.
            return withUnsafeBytes(of: ipv4) { $0.first == 127 }
        }
        var ipv6 = in6_addr()
        guard addressOnly.withCString({ inet_pton(AF_INET6, $0, &ipv6) }) == 1 else {
            return false
        }
        let bytes = withUnsafeBytes(of: ipv6) { Array($0) }
        guard bytes.count == 16 else { return false }
        let nativeLoopback = bytes.dropLast().allSatisfy { $0 == 0 } && bytes[15] == 1
        let mappedIPv4Loopback =
            bytes[0..<10].allSatisfy { $0 == 0 }
            && bytes[10] == 0xff && bytes[11] == 0xff && bytes[12] == 127
        return nativeLoopback || mappedIPv4Loopback
    }

    /// LAN mode keeps the loopback plaintext API on the configured port (the
    /// address local clients already use) and serves LAN TLS on the adjacent
    /// port, so both surfaces exist at once. Localhost mode has one listener.
    /// The guard stays fail-closed for out-of-range values instead of clamping;
    /// 65535 has no adjacent port, so it also fails closed (0) rather than
    /// wrapping to 65534 (which would collide with a real port).
    nonisolated public static func lanListenerPort(forConfiguredPort port: Int) -> Int {
        guard (1...65535).contains(port), port < 65535 else { return 0 }
        return port + 1
    }

    /// Why a port cannot carry a LAN node, or nil when it can. LAN TLS listens
    /// on `lanListenerPort`, so 65535 has no adjacent port; localhost-only mode
    /// still accepts 65535 because its listener uses the configured port itself.
    /// The configuration boundary refuses with this reason instead of letting a
    /// `:0` LAN address be published.
    nonisolated public static func lanPortRejection(forConfiguredPort port: Int) -> String? {
        guard (1...65535).contains(port) else {
            return "apiPort \(port) 不在 1...65535 内"
        }
        guard port < 65535 else {
            return "局域网模式要求 apiPort ≤ 65534（TLS 用 apiPort+1），当前 apiPort=\(port)"
        }
        return nil
    }

    /// Localhost mode's listener port stays identical to the configured port;
    /// a LAN node's TLS listener is `lanListenerPort(forConfiguredPort:)`.
    nonisolated public static func listenerPort(forConfiguredPort port: Int) -> Int {
        guard (1...65535).contains(port) else { return 0 }
        return port
    }
}

#if VERICARRY_CORE_PACKAGE
public extension InferenceNodeDefaults {
    /// ponytail: the portable target has no SystemConfiguration, so there is no
    /// Bonjour LocalHostName to read; the same naming rule is applied to the
    /// process host name, which is what the macOS side does when the dynamic
    /// store returns nothing. Off Apple this name only builds a LAN URL string —
    /// the portable server binds plaintext loopback and never advertises.
    nonisolated static var localAdvertisedHost: String {
        advertisedMDNSHost(
            systemLocalHostName: nil,
            fallbackHostName: ProcessInfo.processInfo.hostName
        )
    }
}
#endif
