import Foundation
import AppKit
import SwiftUI
import Combine
import Synchronization
import SystemConfiguration

/// macOS half of the node defaults: the Bonjour LocalHostName read from the
/// dynamic store and the LAN predicate. The constants, the naming rule and the
/// loopback classification live in the portable `InferenceNodeCore.swift`.
public extension InferenceNodeDefaults {
    /// Bonjour SRV points to macOS LocalHostName, not the service label or
    /// the potentially DNS-overridden gethostname value.
    nonisolated static var localAdvertisedHost: String {
        let store = SCDynamicStoreCreate(
            nil,
            "com.slamfinger.VeriCarry" as CFString,
            nil,
            nil
        )
        let systemName = store.flatMap {
            SCDynamicStoreCopyLocalHostName($0) as String?
        }
        return advertisedMDNSHost(
            systemLocalHostName: systemName,
            fallbackHostName: ProcessInfo.processInfo.hostName
        )
    }

    nonisolated static func isLANBindHost(_ host: String) -> Bool {
        let normalized = host.trimmingCharacters(in: .whitespacesAndNewlines)
        return !normalized.isEmpty && !isLoopbackBindHost(normalized)
    }
}

public struct InferenceNodeConfiguration: Sendable, Equatable {
    public struct Snapshot: Sendable, Equatable {
        public let bindHost: String
        public let advertisedHost: String
        public let port: Int
        public let bonjourEnabled: Bool

        public var isLANEnabled: Bool {
            InferenceNodeDefaults.isLANBindHost(bindHost)
        }

        /// LAN mode serves TLS on the adjacent port; the configured port stays
        /// the loopback plaintext owner surface. Localhost mode has one port.
        public var listenerPort: Int {
            isLANEnabled
                ? InferenceNodeDefaults.lanListenerPort(forConfiguredPort: port)
                : port
        }

        /// LAN mode keeps a loopback-only plaintext listener on the configured
        /// port so the local clients (Claude Code, the desktop app) keep the
        /// same `http://127.0.0.1:<port>` address they use in localhost mode.
        /// Localhost mode's primary listener is already loopback plaintext.
        public var localCompatibilityPort: Int? { isLANEnabled ? port : nil }

        public var scheme: String { isLANEnabled ? "https" : "http" }

        public var baseURLString: String {
            "\(scheme)://\(advertisedHost):\(listenerPort)"
        }

        public var apiBaseURLString: String {
            "\(baseURLString)/v1"
        }

        public var internalHost: String {
            isLANEnabled ? InferenceNodeDefaults.defaultBindHost : bindHost
        }

        public var internalBaseURLString: String {
            // The in-process health probe reads the loopback endpoint in both
            // modes: in LAN mode that is the plaintext compatibility listener
            // on the configured port (a self-signed TLS probe would only add
            // trust setup, not information).
            "http://\(internalHost):\(port)"
        }

        public var healthURLString: String {
            "\(internalBaseURLString)/health"
        }

        public var slotsURLString: String {
            "\(internalBaseURLString)/slots"
        }

        public func url(path: String = "") -> URL? {
            URL(string: "\(baseURLString)\(path)")
        }

        public func internalURL(path: String = "") -> URL? {
            URL(string: "\(internalBaseURLString)\(path)")
        }
    }

    private static let sharedStore = Mutex(
        Snapshot(
            bindHost: InferenceNodeDefaults.defaultBindHost,
            advertisedHost: InferenceNodeDefaults.defaultBindHost,
            port: InferenceNodeDefaults.apiPort,
            bonjourEnabled: true
        )
    )

    private let snapshotValue: Snapshot

    public var bindHost: String { snapshotValue.bindHost }
    public var advertisedHost: String { snapshotValue.advertisedHost }
    /// The primary listener port (TLS when LAN is enabled).
    public var port: Int { snapshotValue.listenerPort }
    public var configuredPort: Int { snapshotValue.port }
    public var localCompatibilityPort: Int? { snapshotValue.localCompatibilityPort }
    public var bonjourEnabled: Bool { snapshotValue.bonjourEnabled }
    public var isLANEnabled: Bool { snapshotValue.isLANEnabled }
    public var baseURLString: String { snapshotValue.baseURLString }
    public var apiBaseURLString: String { snapshotValue.apiBaseURLString }
    public var internalBaseURLString: String { snapshotValue.internalBaseURLString }

    public init(
        bindHost: String = InferenceNodeDefaults.defaultBindHost,
        advertisedHost: String? = nil,
        port: Int = InferenceNodeDefaults.apiPort,
        bonjourEnabled: Bool = true
    ) {
        let normalizedBindHost = Self.normalizeHost(bindHost)
        let resolvedAdvertisedHost = Self.normalizeHost(
            advertisedHost ?? Self.defaultAdvertisedHost(for: normalizedBindHost))

        self.snapshotValue = Snapshot(
            bindHost: normalizedBindHost,
            advertisedHost: resolvedAdvertisedHost,
            port: port,
            bonjourEnabled: bonjourEnabled
        )
    }

    public func snapshot() -> Snapshot {
        snapshotValue
    }

    public static var shared: InferenceNodeConfiguration {
        sharedStore.withLock { value in
            InferenceNodeConfiguration(snapshot: value)
        }
    }

    /// Applies the node configuration. LAN mode serves TLS on the adjacent
    /// port, so a LAN configuration with no adjacent port (65535) is refused:
    /// the previous snapshot stays in place and the operator-facing reason is
    /// returned. Localhost-only mode still accepts 65535. Returns nil when
    /// applied.
    @discardableResult
    public static func configure(
        bindHost: String,
        advertisedHost: String? = nil,
        port: Int = InferenceNodeDefaults.apiPort,
        bonjourEnabled: Bool = true
    ) -> String? {
        let normalizedBindHost = normalizeHost(bindHost)
        if InferenceNodeDefaults.isLANBindHost(normalizedBindHost),
           let reason = InferenceNodeDefaults.lanPortRejection(forConfiguredPort: port) {
            return reason
        }
        let resolvedAdvertisedHost = normalizeHost(
            advertisedHost ?? defaultAdvertisedHost(for: normalizedBindHost))

        let snapshot = Snapshot(
            bindHost: normalizedBindHost,
            advertisedHost: resolvedAdvertisedHost,
            port: port,
            bonjourEnabled: bonjourEnabled
        )

        sharedStore.withLock { value in
            value = snapshot
        }
        return nil
    }

    public static func configureLocal(
        port: Int = InferenceNodeDefaults.apiPort,
        bonjourEnabled: Bool = true
    ) {
        configure(
            bindHost: InferenceNodeDefaults.defaultBindHost,
            advertisedHost: InferenceNodeDefaults.defaultBindHost,
            port: port,
            bonjourEnabled: bonjourEnabled
        )
    }

    public static func configureLAN(
        advertisedHost: String = InferenceNodeDefaults.localAdvertisedHost,
        port: Int = InferenceNodeDefaults.apiPort,
        bonjourEnabled: Bool = true
    ) {
        configure(
            bindHost: InferenceNodeDefaults.lanBindHost,
            advertisedHost: advertisedHost,
            port: port,
            bonjourEnabled: bonjourEnabled
        )
    }

    public static func fromEnvironment(
        defaultPort: Int = InferenceNodeDefaults.apiPort
    ) -> InferenceNodeConfiguration {
        let environment = ProcessInfo.processInfo.environment

        let bindHost = normalizeHost(
            environment["VERICARRY_HOST"] ?? InferenceNodeDefaults.defaultBindHost
        )

        let advertisedHost = environment["VERICARRY_ADVERTISED_HOST"].map(normalizeHost)

        let port = Int(environment["VERICARRY_PORT"] ?? "") ?? defaultPort

        let bonjourEnabled: Bool = {
            guard let raw = environment["VERICARRY_BONJOUR"]?.lowercased() else { return true }
            return raw != "0" && raw != "false" && raw != "off"
        }()

        return InferenceNodeConfiguration(
            bindHost: bindHost,
            advertisedHost: advertisedHost,
            port: port,
            bonjourEnabled: bonjourEnabled
        )
    }

    private init(snapshot: Snapshot) {
        self.snapshotValue = snapshot
    }

    private static func defaultAdvertisedHost(for bindHost: String) -> String {
        InferenceNodeDefaults.isLANBindHost(bindHost)
            ? InferenceNodeDefaults.localAdvertisedHost
            : bindHost
    }

    nonisolated private static func normalizeHost(_ host: String) -> String {
        let value = host.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? InferenceNodeDefaults.defaultBindHost : value
    }
}
