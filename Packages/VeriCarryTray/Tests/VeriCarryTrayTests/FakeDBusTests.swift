#if canImport(Glibc) || canImport(Darwin)
import Foundation
import XCTest
import VeriCarryTray
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// A real Unix-socket D-Bus conversation without a desktop: a fake bus
/// performs the EXTERNAL handshake, answers Hello/RequestName and the watcher
/// registration, then behaves like a StatusNotifier host (GetAll, GetLayout,
/// click). This is what makes the Linux adapter's socket layer testable on the
/// normal lanes instead of waiting for a desktop runner.
final class FakeDBusTests: XCTestCase {

    private final class Outcome {
        var error: Error?
    }

    private struct FakeBusError: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    func testTrayProtocolAgainstAFakeSessionBus() throws {
        let socketPath = "/tmp/vericarry-dbus-\(UUID().uuidString.prefix(8)).sock"
        _ = unlink(socketPath)
        let listener = try Self.makeListener(socketPath)
        defer {
            _ = close(listener)
            _ = unlink(socketPath)
        }

        let serviceName = StatusNotifier.serviceName(pid: getpid())
        let plan = TrayPlan(port: 8123)
        let done = DispatchSemaphore(value: 0)
        let outcome = Outcome()
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try Self.runFakeBus(
                    listener: listener, serviceName: serviceName)
            } catch {
                outcome.error = error
            }
            done.signal()
        }

        let connection = try DBusConnection(address: DBusAddress(path: socketPath))
        defer { connection.closeConnection() }
        try connection.authenticate()
        XCTAssertEqual(try connection.hello(), ":1.7")
        XCTAssertEqual(try connection.requestName(serviceName), 1)

        let register = try connection.call(
            destination: StatusNotifier.watcherName,
            path: StatusNotifier.watcherPath,
            interfaceName: StatusNotifier.watcherName,
            member: "RegisterStatusNotifierItem",
            signature: "s"
        ) { encoder in
            encoder.writeString(serviceName)
        } whileWaiting: { message in
            guard case .reply(let signature, let body) =
                TrayResponder.respond(to: message, plan: plan)
            else { return XCTFail("GetAll did not produce a reply") }
            try connection.sendReply(to: message, signature: signature, body: body)
        }
        XCTAssertEqual(register.type, .methodReturn)

        let getLayout = try connection.readMessage()
        XCTAssertEqual(getLayout.member, "GetLayout")
        guard case .reply(let layoutSignature, let layoutBody) =
            TrayResponder.respond(to: getLayout, plan: plan)
        else { return XCTFail("GetLayout did not produce a reply") }
        XCTAssertEqual(layoutSignature, "u(ia{sv}av)")
        try connection.sendReply(
            to: getLayout, signature: layoutSignature, body: layoutBody)

        let event = try connection.readMessage()
        XCTAssertEqual(event.member, "Event")
        XCTAssertEqual(TrayResponder.action(for: event), .copyAddress)
        guard case .reply(let eventSignature, let eventBody) =
            TrayResponder.respond(to: event, plan: plan)
        else { return XCTFail("Event did not produce a reply") }
        try connection.sendReply(
            to: event, signature: eventSignature, body: eventBody)

        done.wait()
        if let error = outcome.error {
            XCTFail("fake bus failed: \(error)")
        }
    }

    func testSessionAddressParsesUnixForms() {
        XCTAssertEqual(
            DBusConnection.sessionAddress(environment: [
                "DBUS_SESSION_BUS_ADDRESS": "unix:path=/run/user/1000/bus",
            ]),
            DBusAddress(path: "/run/user/1000/bus"))
        XCTAssertEqual(
            DBusConnection.sessionAddress(environment: [
                "DBUS_SESSION_BUS_ADDRESS":
                    "unix:abstract=/tmp/dbus-abc,guid=deadbeef",
            ]),
            DBusAddress(path: "/tmp/dbus-abc", isAbstract: true))
        XCTAssertEqual(
            DBusConnection.sessionAddress(environment: [
                "DBUS_SESSION_BUS_ADDRESS": "unix:runtime=yes",
                "XDG_RUNTIME_DIR": "/tmp/vericarry-runtime",
            ]),
            DBusAddress(path: "/tmp/vericarry-runtime/bus"))
        XCTAssertNil(
            DBusConnection.sessionAddress(environment: [
                "DBUS_SESSION_BUS_ADDRESS": "tcp:host=localhost,port=1234",
                "XDG_RUNTIME_DIR": "/tmp/vericarry-no-such-runtime",
            ]))
    }

    // MARK: - Fake bus

    private static func runFakeBus(
        listener: Int32, serviceName: String
    ) throws {
        let descriptor = accept(listener, nil, nil)
        guard descriptor >= 0 else { throw FakeBusError("accept failed") }
        defer { _ = close(descriptor) }
        var buffer: [UInt8] = []

        let authLine = try readLine(fd: descriptor, buffer: &buffer)
        guard authLine.contains("AUTH EXTERNAL") else {
            throw FakeBusError("unexpected auth line: \(authLine)")
        }
        try writeAll(
            fd: descriptor,
            Array("OK 0123456789abcdef0123456789abcdef\r\n".utf8))
        let begin = try readLine(fd: descriptor, buffer: &buffer)
        guard begin == "BEGIN" else {
            throw FakeBusError("expected BEGIN, got \(begin)")
        }

        let hello = try readMessage(fd: descriptor, buffer: &buffer)
        guard hello.member == "Hello",
              hello.destination == "org.freedesktop.DBus"
        else { throw FakeBusError("expected Hello") }
        var helloBody = DBusWire.Encoder()
        helloBody.writeString(":1.7")
        try writeAll(
            fd: descriptor,
            DBusMessageBuilder.methodReturn(
                serial: 100,
                replySerial: hello.serial,
                destination: hello.sender,
                signature: "s",
                body: helloBody.bytes))

        let requestName = try readMessage(fd: descriptor, buffer: &buffer)
        guard requestName.member == "RequestName" else {
            throw FakeBusError("expected RequestName")
        }
        var requestReader = DBusWire.Reader(
            bytes: requestName.body, endianness: requestName.endianness)
        guard try requestReader.readString() == serviceName,
              try requestReader.readUInt32() == 0
        else { throw FakeBusError("RequestName carried the wrong name or flags") }
        var resultBody = DBusWire.Encoder()
        resultBody.writeUInt32(1)
        try writeAll(
            fd: descriptor,
            DBusMessageBuilder.methodReturn(
                serial: 101,
                replySerial: requestName.serial,
                destination: requestName.sender,
                signature: "u",
                body: resultBody.bytes))

        let register = try readMessage(fd: descriptor, buffer: &buffer)
        guard register.destination == StatusNotifier.watcherName,
              register.member == "RegisterStatusNotifierItem"
        else { throw FakeBusError("expected RegisterStatusNotifierItem") }
        var registerReader = DBusWire.Reader(
            bytes: register.body, endianness: register.endianness)
        guard try registerReader.readString() == serviceName else {
            throw FakeBusError("watcher registration carried the wrong service")
        }

        // The host asks for the item's properties before replying to the
        // registration, the way GNOME's watcher starts its proxy inside the
        // call. Dropping this request stalls the tray until the 25 s timeout.
        try writeAll(
            fd: descriptor,
            DBusMessageBuilder.methodCall(
                serial: 200,
                destination: serviceName,
                path: StatusNotifier.itemPath,
                interfaceName: StatusNotifier.propertiesInterface,
                member: "GetAll",
                signature: "s"
            ) { encoder in
                encoder.writeString(StatusNotifier.itemInterface)
            })
        let getAllReply = try readMessage(fd: descriptor, buffer: &buffer)
        guard getAllReply.type == .methodReturn,
              getAllReply.replySerial == 200,
              getAllReply.signature == "a{sv}"
        else { throw FakeBusError("GetAll reply was malformed") }
        guard try propertyMapContains(getAllReply, key: "Id", value: "vericarry"),
              try propertyMapContains(getAllReply, key: "Menu", value: "/MenuBar")
        else { throw FakeBusError("GetAll reply did not contain the item properties") }

        try writeAll(
            fd: descriptor,
            DBusMessageBuilder.methodReturn(
                serial: 102,
                replySerial: register.serial,
                destination: register.sender))

        // Then the menu layout, the way a host builds the popup.
        try writeAll(
            fd: descriptor,
            DBusMessageBuilder.methodCall(
                serial: 201,
                destination: serviceName,
                path: StatusNotifier.menuPath,
                interfaceName: StatusNotifier.menuInterface,
                member: "GetLayout",
                signature: "iias"
            ) { encoder in
                encoder.writeInt32(0)
                encoder.writeInt32(-1)
                encoder.writeArray(elementAlignment: 4) { _ in }
            })
        let layoutReply = try readMessage(fd: descriptor, buffer: &buffer)
        guard layoutReply.type == .methodReturn,
              layoutReply.replySerial == 201,
              layoutReply.signature == "u(ia{sv}av)"
        else { throw FakeBusError("GetLayout reply was malformed") }

        // A click on copy-address.
        try writeAll(
            fd: descriptor,
            DBusMessageBuilder.methodCall(
                serial: 202,
                destination: serviceName,
                path: StatusNotifier.menuPath,
                interfaceName: StatusNotifier.menuInterface,
                member: "Event",
                signature: "isvu"
            ) { encoder in
                encoder.writeInt32(StatusNotifier.copyItemID)
                encoder.writeString("clicked")
                encoder.writeVariant(signature: "s") { variant in
                    variant.writeString("")
                }
                encoder.writeUInt32(0)
            })
        let eventReply = try readMessage(fd: descriptor, buffer: &buffer)
        guard eventReply.type == .methodReturn, eventReply.replySerial == 202 else {
            throw FakeBusError("Event reply was malformed")
        }
    }

    // MARK: - Socket helpers

    private static func makeListener(_ path: String) throws -> Int32 {
        #if canImport(Glibc)
        let descriptor = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        #endif
        guard descriptor >= 0 else { throw FakeBusError("socket failed") }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        #if canImport(Darwin)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        #endif
        let pathBytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard pathBytes.count + 1 <= capacity else {
            _ = close(descriptor)
            throw FakeBusError("socket path too long")
        }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            for (index, byte) in pathBytes.enumerated() { raw[index] = byte }
        }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                #if canImport(Glibc)
                Glibc.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                #else
                Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                #endif
            }
        }
        #if canImport(Glibc)
        let listening = Glibc.listen(descriptor, 4)
        #else
        let listening = Darwin.listen(descriptor, 4)
        #endif
        guard bound == 0, listening == 0 else {
            _ = close(descriptor)
            throw FakeBusError("bind/listen failed: \(String(cString: strerror(errno)))")
        }
        return descriptor
    }

    private static func writeAll(fd: Int32, _ bytes: [UInt8]) throws {
        var sent = 0
        while sent < bytes.count {
            let written: Int = bytes.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return 0 }
                #if canImport(Glibc)
                return send(
                    fd, base.advanced(by: sent), bytes.count - sent,
                    Int32(MSG_NOSIGNAL))
                #else
                return send(fd, base.advanced(by: sent), bytes.count - sent, 0)
                #endif
            }
            if written < 0 {
                if errno == EINTR { continue }
                throw FakeBusError("send failed")
            }
            sent += written
        }
    }

    private static func fill(fd: Int32, buffer: inout [UInt8]) throws {
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = chunk.withUnsafeMutableBytes { raw in
                recv(fd, raw.baseAddress, raw.count, 0)
            }
            if count > 0 {
                buffer.append(contentsOf: chunk[0..<count])
                return
            }
            if count < 0 && errno == EINTR { continue }
            throw FakeBusError("recv failed")
        }
    }

    private static func readLine(fd: Int32, buffer: inout [UInt8]) throws -> String {
        while true {
            if let index = buffer.firstIndex(of: 0x0A) {
                var line = Array(buffer[0..<index])
                buffer.removeFirst(index + 1)
                if line.last == 0x0D { line.removeLast() }
                return String(decoding: line, as: UTF8.self)
            }
            try fill(fd: fd, buffer: &buffer)
        }
    }

    private static func readMessage(
        fd: Int32, buffer: inout [UInt8]
    ) throws -> DBusWire.Message {
        while true {
            if buffer.count >= 16 {
                let bodyLength = Int(readUInt32(buffer, 4))
                let fieldsLength = Int(readUInt32(buffer, 12))
                let bodyStart = (16 + fieldsLength + 7) & ~7
                let total = bodyStart + bodyLength
                if buffer.count >= total {
                    let slice = Array(buffer[0..<total])
                    buffer.removeFirst(total)
                    return try DBusWire.parse(slice)
                }
            }
            try fill(fd: fd, buffer: &buffer)
        }
    }

    private static func readUInt32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }

    private static func propertyMapContains(
        _ message: DBusWire.Message, key: String, value: String
    ) throws -> Bool {
        var reader = DBusWire.Reader(
            bytes: message.body, endianness: message.endianness)
        let length = Int(try reader.readUInt32())
        reader.align(8)
        let end = reader.offset + length
        while reader.offset < end {
            reader.align(8)
            if reader.offset >= end { break }
            let entryKey = try reader.readString()
            let signature = try reader.readSignature()
            if entryKey == key, signature == "s" || signature == "o" {
                let entryValue = try reader.readString()
                if entryValue == value { return true }
            } else {
                try reader.skipValue(signature: signature)
            }
        }
        return false
    }
}
#endif
