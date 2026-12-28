#if canImport(COpenSSL) || canImport(CSChannel)
import Foundation
import XCTest
#if canImport(COpenSSL)
import COpenSSL
#if canImport(Glibc)
import Glibc
#endif
#elseif canImport(CSChannel)
import CSChannel
import WinSDK
import LOCALBCore
#endif
import VeriCarryPlatformSockets

/// A minimal TLS HTTP/1.1 client for tests that need to talk to a listener the
/// way a LAN client would: a real handshake, a real record layer, and the SPKI
/// of the certificate the peer actually presented — which is what a pairing
/// credential's pin compares against.
enum TLSTestClient {
    struct Exchange {
        let response: String
        let body: String
        /// SPKI digest of the peer certificate, lowercased hex.
        let spkiSHA256Hex: String
    }

    enum ClientError: Error {
        case socket, connect, context, handshake(String), write
        case reserve
    }

    /// One HTTP/1.1 GET over a real TLS handshake. `headers` are full
    /// `Name: value` lines (one per entry), inserted after `Host`.
    static func httpGet(
        port: UInt16, path: String, headers: [String] = []
    ) throws -> Exchange {
        #if canImport(COpenSSL)
        return try openSSLHTTPGet(port: port, path: path, headers: headers)
        #else
        return try schannelHTTPGet(port: port, path: path, headers: headers)
        #endif
    }

    #if canImport(COpenSSL)
    private static func openSSLHTTPGet(
        port: UInt16, path: String, headers: [String]
    ) throws -> Exchange {
        // glibc types the socket type as `__socket_type`, Darwin as an Int32.
        #if canImport(Glibc)
        let streamType = Int32(SOCK_STREAM.rawValue)
        #else
        let streamType = Int32(SOCK_STREAM)
        #endif
        let fd = socket(AF_INET, streamType, 0)
        guard fd >= 0 else { throw ClientError.socket }
        defer { close(fd) }
        // The socket listener keeps the connection for the next request, so the
        // read stops at the `Content-Length` body; this timeout is the backstop.
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        _ = setsockopt(
            fd, SOL_SOCKET, SO_RCVTIMEO, &timeout,
            socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = 0x0100_007f  // 127.0.0.1
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { throw ClientError.connect }

        guard let context = SSL_CTX_new(TLS_client_method()) else {
            throw ClientError.context
        }
        defer { SSL_CTX_free(context) }
        // The listener's identity is self-signed on purpose; the assertion that
        // matters is the SPKI comparison, not path validation.
        SSL_CTX_set_verify(context, SSL_VERIFY_NONE, nil)
        guard let session = SSL_new(context) else { throw ClientError.context }
        defer {
            _ = SSL_shutdown(session)
            SSL_free(session)
        }
        guard SSL_set_fd(session, fd) == 1 else { throw ClientError.context }
        let handshake = SSL_connect(session)
        guard handshake == 1 else {
            throw ClientError.handshake("SSL_connect \(SSL_get_error(session, handshake))")
        }
        let spki = try spkiSHA256Hex(of: session)

        var request = "GET \(path) HTTP/1.1\r\n"
            + "Host: 127.0.0.1:\(port)\r\n"
        for header in headers { request += header + "\r\n" }
        request += "Connection: close\r\n\r\n"
        let payload = Array(request.utf8)
        var sent = 0
        while sent < payload.count {
            let offset = sent
            let wrote = payload.withUnsafeBytes { raw -> Int32 in
                SSL_write(session, raw.baseAddress!.advanced(by: offset),
                          Int32(payload.count - offset))
            }
            guard wrote > 0 else { throw ClientError.write }
            sent += Int(wrote)
        }

        var received: [UInt8] = []
        let chunkSize = 16 * 1024
        var chunk = [UInt8](repeating: 0, count: chunkSize)
        while true {
            let read = chunk.withUnsafeMutableBytes { raw -> Int32 in
                SSL_read(session, raw.baseAddress, Int32(chunkSize))
            }
            if read <= 0 { break }
            received.append(contentsOf: chunk.prefix(Int(read)))
            if hasCompleteResponse(received) { break }
        }
        let text = String(decoding: received, as: UTF8.self)
        let body = text.components(separatedBy: "\r\n\r\n")
            .dropFirst()
            .joined(separator: "\r\n\r\n")
        return Exchange(response: text, body: body, spkiSHA256Hex: spki)
    }
    #elseif canImport(CSChannel)
    private static func schannelHTTPGet(
        port: UInt16, path: String, headers: [String]
    ) throws -> Exchange {
        let fd = WinSDK.socket(AF_INET, Int32(SOCK_STREAM), 0)
        guard fd != Socket.max else { throw ClientError.socket }
        defer { PlatformSockets.close(fd) }
        var timeout: DWORD = 5_000
        _ = withUnsafePointer(to: &timeout) { pointer in
            pointer.withMemoryRebound(to: CChar.self, capacity: MemoryLayout<DWORD>.size) { raw in
                setsockopt(
                    fd, SOL_SOCKET, SO_RCVTIMEO, raw,
                    Int32(MemoryLayout<DWORD>.size))
            }
        }
        var address = sockaddr_in()
        address.sin_family = u_short(AF_INET)
        address.sin_port = port.bigEndian
        // Network order: 127.0.0.1 is 0x7f000001 as a host-order value.
        address.sin_addr.S_un.S_addr = UInt32(0x7f00_0001).bigEndian
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                WinSDK.connect(fd, $0, Int32(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { throw ClientError.connect }

        var error = [CChar](repeating: 0, count: 256)
        guard let session = vericarry_schannel_connect(UInt(fd), &error, error.count) else {
            throw ClientError.handshake(String(cString: error))
        }
        defer { vericarry_schannel_session_close(session) }

        // The certificate on the wire, hashed the same way LOCALB hashes the
        // stored identity: SPKI SHA-256, lowercased hex.
        let needed = Int(
            vericarry_schannel_session_peer_certificate_der(session, nil, 0))
        guard needed > 0 else { throw ClientError.context }
        var certificateDER = [UInt8](repeating: 0, count: needed)
        let copied = Int(certificateDER.withUnsafeMutableBufferPointer { raw in
            vericarry_schannel_session_peer_certificate_der(
                session, raw.baseAddress, raw.count)
        })
        guard copied == needed else { throw ClientError.context }
        let spki = try LOCALBTransportIdentityStore.spkiSHA256Hex(
            ofCertificateDER: certificateDER)

        var request = "GET \(path) HTTP/1.1\r\n"
            + "Host: 127.0.0.1:\(port)\r\n"
        for header in headers { request += header + "\r\n" }
        request += "Connection: close\r\n\r\n"
        let payload = Array(request.utf8)
        let wrote = payload.withUnsafeBufferPointer { raw in
            vericarry_schannel_session_write(
                session, raw.baseAddress, raw.count, &error, error.count)
        }
        guard wrote == 0 else { throw ClientError.write }

        var received: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let read = Int(chunk.withUnsafeMutableBufferPointer { raw in
                vericarry_schannel_session_read(
                    session, raw.baseAddress, raw.count, &error, error.count)
            })
            if read <= 0 { break }
            received.append(contentsOf: chunk.prefix(read))
            if hasCompleteResponse(received) { break }
        }
        let text = String(decoding: received, as: UTF8.self)
        let body = text.components(separatedBy: "\r\n\r\n")
            .dropFirst()
            .joined(separator: "\r\n\r\n")
        return Exchange(response: text, body: body, spkiSHA256Hex: spki)
    }
    #endif

    /// Whether `received` already holds a whole `Content-Length` response.
    static func hasCompleteResponse(_ received: [UInt8]) -> Bool {
        let text = String(decoding: received, as: UTF8.self)
        guard let headerEnd = text.range(of: "\r\n\r\n") else { return false }
        let headers = text[text.startIndex..<headerEnd.lowerBound]
        for line in headers.components(separatedBy: "\r\n") {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2,
                  parts[0].lowercased() == "content-length",
                  let length = Int(parts[1].trimmingCharacters(in: .whitespaces))
            else { continue }
            let bodyStart = text.distance(from: text.startIndex, to: headerEnd.upperBound)
            return text.count >= bodyStart + length
        }
        return false
    }

    /// A port the kernel just handed out, released before the listener takes it.
    static func reservePort() throws -> Int {
        let reservation = try PlatformSockets.listen(port: 0)
        defer { PlatformSockets.close(reservation) }
        guard let port = PlatformSockets.port(of: reservation) else {
            throw ClientError.reserve
        }
        return Int(port)
    }

    #if canImport(COpenSSL)
    private static func spkiSHA256Hex(of session: OpaquePointer) throws -> String {
        guard let certificate = SSL_get1_peer_certificate(session) else {
            throw ClientError.context
        }
        defer { X509_free(certificate) }
        guard let publicKey = X509_get_pubkey(certificate) else {
            throw ClientError.context
        }
        defer { EVP_PKEY_free(publicKey) }
        var pointer: UnsafeMutablePointer<UInt8>?
        let length = i2d_PUBKEY(publicKey, &pointer)
        guard length > 0, let pointer else { throw ClientError.context }
        defer { CRYPTO_free(pointer, nil, 0) }
        var digest = [UInt8](repeating: 0, count: 32)
        _ = digest.withUnsafeMutableBytes { out in
            SHA256(pointer, Int(length), out.baseAddress)
        }
        return digest.map { String(format: "%02x", $0) }.joined()
    }
    #endif
}
#endif
