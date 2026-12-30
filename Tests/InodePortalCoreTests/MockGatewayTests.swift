import XCTest
import Darwin
@testable import InodePortalCore

private final class Flag {
    private let lock = NSLock()
    private var storage = false
    func set(_ value: Bool) { lock.lock(); storage = value; lock.unlock() }
    var value: Bool { lock.lock(); defer { lock.unlock() }; return storage }
}

private final class ResultBox {
    private let lock = NSLock()
    private var storage: [String] = []
    func append(_ value: String) { lock.lock(); storage.append(value); lock.unlock() }
    var values: [String] { lock.lock(); defer { lock.unlock() }; return storage }
}

private func u32Data(_ value: UInt32) -> Data {
    Data([UInt8(truncatingIfNeeded: value >> 24), UInt8(truncatingIfNeeded: value >> 16),
          UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)])
}

private func u64Data(_ value: UInt64) -> Data {
    var bytes = [UInt8]()
    for shift in stride(from: 56, through: 0, by: -8) {
        bytes.append(UInt8(truncatingIfNeeded: value >> UInt64(shift)))
    }
    return Data(bytes)
}

private func parseIPv4(_ string: String) -> [UInt8] {
    let parts = string.split(separator: ".").compactMap { UInt8($0) }
    precondition(parts.count == 4)
    return parts
}

private func sockaddr(ip: [UInt8], port: UInt16) -> sockaddr_in {
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    withUnsafeMutableBytes(of: &addr.sin_addr) { $0.copyBytes(from: ip) }
    return addr
}

private func sendPacket(_ fd: Int32, _ data: Data, to addr: sockaddr_in) {
    var mutable = addr
    _ = data.withUnsafeBytes { buffer in
        withUnsafePointer(to: &mutable) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                sendto(fd, buffer.baseAddress, buffer.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }
}

private final class MockPortalGateway {
    let fd: Int32
    let ip: [UInt8]
    let port: UInt16
    let rejectLoginCode: UInt8?
    let expectUploadClientVersion: Bool
    let injectStaleSerialBeforeReply: Bool
    let heartbeatIntervalMilliseconds: UInt64
    let heartbeatTimeoutMilliseconds: UInt64
    let logoutReplyDelaySeconds: TimeInterval
    let heartbeatAttr111: UInt8?
    let dropFirstHeartbeat: Bool
    let secondHeartbeatDelaySeconds: TimeInterval
    let sendNotify129: Bool
    private let running = Flag()
    private var thread: Thread?
    private(set) var heartbeatCount = 0
    private(set) var loginAttempts = 0
    private(set) var sawLogout = false
    let validationErrors = ResultBox()
    private let serverSerial: UInt16 = 0x4d4d
    private let sessionID = Data([0x81, 0xa9, 0x67, 0x89, 0xc8, 0x96, 0x76, 0x45])
    private let expectedPassword = "0414b04dfa8f2412fc3f3503122ec3c5d2b3265832d34baad2b3265832d34baa"

    init(ip: [UInt8],
         rejectLoginCode: UInt8? = nil,
         uploadClientVersion: Bool = true,
         injectStaleSerialBeforeReply: Bool = false,
         heartbeatIntervalMilliseconds: UInt64 = 250,
         heartbeatTimeoutMilliseconds: UInt64 = 2000,
         logoutReplyDelaySeconds: TimeInterval = 0,
         heartbeatAttr111: UInt8? = nil,
         dropFirstHeartbeat: Bool = false,
         secondHeartbeatDelaySeconds: TimeInterval = 0,
         sendNotify129: Bool = false) throws {
        self.ip = ip
        self.rejectLoginCode = rejectLoginCode
        self.expectUploadClientVersion = uploadClientVersion
        self.injectStaleSerialBeforeReply = injectStaleSerialBeforeReply
        self.heartbeatIntervalMilliseconds = heartbeatIntervalMilliseconds
        self.heartbeatTimeoutMilliseconds = heartbeatTimeoutMilliseconds
        self.logoutReplyDelaySeconds = logoutReplyDelaySeconds
        self.heartbeatAttr111 = heartbeatAttr111
        self.dropFirstHeartbeat = dropFirstHeartbeat
        self.secondHeartbeatDelaySeconds = secondHeartbeatDelaySeconds
        self.sendNotify129 = sendNotify129
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw NSError(domain: "mock", code: 1) }
        self.fd = fd
        let ipBytes = ip
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        withUnsafeMutableBytes(of: &addr.sin_addr) { $0.copyBytes(from: ipBytes) }
        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            close(fd)
            throw NSError(domain: "mock", code: 2, userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(errno))])
        }
        var bound = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &length)
            }
        }
        guard nameResult == 0 else {
            close(fd)
            throw NSError(domain: "mock", code: 3)
        }
        self.port = UInt16(bigEndian: bound.sin_port)
    }

    deinit {
        stop()
    }

    func start() {
        running.set(true)
        let thread = Thread { [weak self] in self?.run() }
        self.thread = thread
        thread.start()
    }

    func stop() {
        running.set(false)
        if let thread, thread !== Thread.current {
            thread.cancel()
            close(fd)
        }
    }

    private func run() {
        var buffer = [UInt8](repeating: 0, count: 4096)
        while running.value {
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, 100)
            if ready <= 0 { continue }
            var from = sockaddr_in()
            var fromLength = socklen_t(MemoryLayout<sockaddr_in>.size)
            let count: Int = withUnsafeMutablePointer(to: &from) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(fd, &buffer, buffer.count, 0, $0, &fromLength)
                }
            }
            if count <= 0 { continue }
            guard let packet = try? PortalPacketCodec.decode(Data(buffer.prefix(count))) else { continue }
            handle(packet, from: from)
        }
    }

    private func reply(kind: UInt8, authType: UInt8, serial: UInt16, error: UInt8 = 0, attrs: [PortalAttribute], to addr: sockaddr_in) throws {
        let bytes = try PortalPacketCodec.encode(kind: kind, authType: authType, serial: serial, ip: ip, attributes: attrs, error: error)
        sendPacket(fd, bytes, to: addr)
    }

    private func handle(_ packet: PortalPacket, from addr: sockaddr_in) {
        do {
            switch packet.kind {
            case 110:
                let attrs: [PortalAttribute] = [
                    PortalAttribute(type: 100, value: sessionID),
                    PortalAttribute(type: 55, value: Data([1])),
                    PortalAttribute(type: 97, value: Data(NetworkInfo.formatIPv4(ip).utf8)),
                    PortalAttribute(type: 98, value: u32Data(UInt32(port))),
                    PortalAttribute(type: 60, value: Data()),
                    PortalAttribute(type: 61, value: Data()),
                    PortalAttribute(type: 71, value: Data("default".utf8)),
                    PortalAttribute(type: 109, value: u64Data(heartbeatIntervalMilliseconds)),
                    PortalAttribute(type: 116, value: u64Data(15_000)),
                    PortalAttribute(type: 117, value: u64Data(6_000)),
                    PortalAttribute(type: 119, value: u64Data(heartbeatTimeoutMilliseconds)),
                    PortalAttribute(type: 10, value: Data(ip)),
                ]
                if injectStaleSerialBeforeReply {
                    try reply(kind: 111, authType: 1, serial: packet.serial &+ 1, error: 9, attrs: [], to: addr)
                }
                try reply(kind: 111, authType: 1, serial: packet.serial, attrs: attrs, to: addr)
            case 100:
                loginAttempts += 1
                validateLogin(packet)
                if let rejectLoginCode {
                    let reason = rejectLoginCode == 2
                        ? "user is already online or has an unfinished session"
                        : "invalid user name or password"
                    let attrs: [PortalAttribute] = [
                        PortalAttribute(type: 115, value: Data(reason.utf8)),
                    ]
                    try reply(kind: 101, authType: 1, serial: packet.serial, error: rejectLoginCode, attrs: attrs, to: addr)
                    return
                }
                let attrs: [PortalAttribute] = [
                    PortalAttribute(type: 100, value: sessionID),
                    PortalAttribute(type: 114, value: Data("mockuser".utf8)),
                    PortalAttribute(type: 109, value: u64Data(heartbeatIntervalMilliseconds)),
                    PortalAttribute(type: 119, value: u64Data(heartbeatTimeoutMilliseconds)),
                    PortalAttribute(type: 120, value: u32Data(1)),
                    PortalAttribute(type: 125, value: Data([1])),
                    PortalAttribute(type: 10, value: Data(ip)),
                ]
                if sendNotify129 {
                    try reply(kind: 129, authType: 1, serial: packet.serial, attrs: [
                        PortalAttribute(type: 33, value: Data([1, 2, 0, 0])),
                    ], to: addr)
                }
                try reply(kind: 101, authType: 1, serial: packet.serial, attrs: attrs, to: addr)
            case 104:
                heartbeatCount += 1
                if dropFirstHeartbeat && heartbeatCount == 1 {
                    return
                }
                if heartbeatCount == 2 && secondHeartbeatDelaySeconds > 0 {
                    Thread.sleep(forTimeInterval: secondHeartbeatDelaySeconds)
                }
                var attrs: [PortalAttribute] = [
                    PortalAttribute(type: 109, value: u64Data(heartbeatIntervalMilliseconds)),
                    PortalAttribute(type: 119, value: u64Data(heartbeatTimeoutMilliseconds)),
                    PortalAttribute(type: 125, value: Data([2])),
                ]
                if let attr111 = heartbeatAttr111 {
                    attrs.append(PortalAttribute(type: 111, value: Data([attr111])))
                }
                if sendNotify129 {
                    try reply(kind: 129, authType: 1, serial: packet.serial, attrs: [
                        PortalAttribute(type: 33, value: Data([1, 2, 0, 0])),
                    ], to: addr)
                }
                try reply(kind: 105, authType: 1, serial: packet.serial, attrs: attrs, to: addr)
            case 102:
                sawLogout = true
                if packet.value(101).flatMap({ String(data: $0, encoding: .utf8) }) != "example-user" {
                    validationErrors.append("Logout did not use the raw login username")
                }
                if packet.value(10) != Data(ip) {
                    validationErrors.append("Logout missing BAS IP attribute 10")
                }
                if logoutReplyDelaySeconds > 0 {
                    Thread.sleep(forTimeInterval: logoutReplyDelaySeconds)
                }
                try reply(kind: 103, authType: 1, serial: packet.serial, attrs: [], to: addr)
            default:
                break
            }
        } catch {
            validationErrors.append("Reply failed: \(error)")
        }
    }

    private func validateLogin(_ packet: PortalPacket) {
        let required: [UInt8] = [33, 104, 103, 10, 101, 102, 56, 113]
        for type in required where packet.value(type) == nil {
            validationErrors.append("Missing login attribute \(type)")
        }
        if let pw = packet.value(102) {
            let hex = pw.map { String(format: "%02x", $0) }.joined()
            if hex != expectedPassword { validationErrors.append("Unexpected password encoding: \(hex)") }
        }
        if let username = packet.value(101) {
            let bytes = Array(username)
            if !expectUploadClientVersion {
                if String(bytes: bytes, encoding: .utf8) != "example-user" {
                    validationErrors.append("Unexpected plain username: \(String(bytes: bytes, encoding: .utf8) ?? "")")
                }
            } else if bytes.count < 35 || bytes[0] != 0x06 || bytes[1] != 0x07 {
                validationErrors.append("Username lacks 06 07 version prefix")
            } else {
                let field = Array(bytes[2..<32])
                let fieldString = String(bytes: field, encoding: .utf8) ?? ""
                let suffix = String(bytes: bytes[32...], encoding: .utf8) ?? ""
                if suffix != "example-user" { validationErrors.append("Unexpected username suffix: \(suffix)") }
                let trimmed = fieldString.trimmingCharacters(in: .whitespaces)
                if let decoded = Data(base64Encoded: trimmed), decoded.count == 20, !decoded.contains(0) {
                    // valid mixed version
                } else {
                    validationErrors.append("Invalid base64 version field: \(fieldString)")
                }
            }
        }
        if let info = packet.value(33) {
            let bytes = Array(info)
            if bytes.count < 4 || bytes[0] != 1 {
                validationErrors.append("Malformed client info attribute")
            } else {
                let firstLength = Int(bytes[1])
                if firstLength != 30 || bytes.count < 2 + 28 { validationErrors.append("Unexpected version TLV length") }
            }
        }
        if packet.value(56) != Data([1]) { validationErrors.append("Missing password encoding flag 56") }
        if packet.authType != 1 { validationErrors.append("Unexpected login auth type \(packet.authType)") }
    }
}

final class MockGatewayTests: XCTestCase {
    func testDiscoverLoginHeartbeatLogoutAgainstMockGateway() throws {
        let local = try NetworkInfo.resolve(toward: "127.0.0.1", port: 50200)
        let gateway = try MockPortalGateway(ip: local.ipBytes)
        gateway.start()
        defer { gateway.stop() }

        let client = try PortalClient(server: local.ip, port: gateway.port)
        defer { client.closeSocket() }

        let domainInfo = try client.discover()
        XCTAssertEqual(domainInfo.authType, 1)
        XCTAssertEqual(domainInfo.passwordEncodingFlag, 1)
        XCTAssertEqual(domainInfo.loginEndpoint.port, gateway.port)
        XCTAssertEqual(domainInfo.initialResponse.uint64(109), 250)

        _ = try client.login(username: "example-user", password: "example-password")
        XCTAssertTrue(gateway.validationErrors.values.isEmpty, "\(gateway.validationErrors.values)")

        let stopFlag = Flag()
        let heartbeatSeen = expectation(description: "heartbeat acknowledged")
        let loopFinished = expectation(description: "heartbeat loop finished")
        let errors = ResultBox()
        var heartbeats = 0
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try client.runHeartbeat(stop: { stopFlag.value }, onHeartbeat: { status in
                    heartbeats += 1
                    XCTAssertEqual(status.beatStatus, 2)
                    XCTAssertEqual(status.intervalMilliseconds, 250)
                    heartbeatSeen.fulfill()
                    stopFlag.set(true)
                })
            } catch {
                errors.append("\(error)")
            }
            loopFinished.fulfill()
        }
        wait(for: [heartbeatSeen, loopFinished], timeout: 8)
        XCTAssertTrue(errors.values.isEmpty, "\(errors.values)")
        XCTAssertGreaterThanOrEqual(heartbeats, 1)
        XCTAssertGreaterThanOrEqual(gateway.heartbeatCount, 1)

        try client.logout()
        XCTAssertTrue(gateway.sawLogout)
        XCTAssertTrue(gateway.validationErrors.values.isEmpty, "\(gateway.validationErrors.values)")
    }

    func testRejectedLoginReportsServerReasonAndDoesNotRetry() throws {
        let local = try NetworkInfo.resolve(toward: "127.0.0.1", port: 50200)
        let gateway = try MockPortalGateway(ip: local.ipBytes, rejectLoginCode: 1)
        gateway.start()
        defer { gateway.stop() }

        let client = try PortalClient(server: local.ip, port: gateway.port)
        defer { client.closeSocket() }
        _ = try client.discover()

        XCTAssertThrowsError(try client.login(username: "example-user", password: "example-password")) { error in
            guard case PortalError.authenticationRejected(let code, let explanation) = error else {
                XCTFail("Expected authenticationRejected, got \(error)")
                return
            }
            XCTAssertEqual(code, 1)
            XCTAssertTrue(explanation.contains("rejected"))
            XCTAssertTrue(explanation.contains("Username or password check failed"))
            XCTAssertFalse(explanation.contains("example-password"))
        }
        // Give any unexpected background retry a chance to appear.
        Thread.sleep(forTimeInterval: 0.25)
        XCTAssertEqual(gateway.loginAttempts, 1, "A rejected password must not be retried automatically.")
        XCTAssertTrue(gateway.validationErrors.values.isEmpty, "\(gateway.validationErrors.values)")
    }

    func testLogoutCanEndSessionAfterAlreadyOnlineLoginRejection() throws {
        let local = try NetworkInfo.resolve(toward: "127.0.0.1", port: 50200)
        let gateway = try MockPortalGateway(ip: local.ipBytes, rejectLoginCode: 2)
        gateway.start()
        defer { gateway.stop() }

        let client = try PortalClient(server: local.ip, port: gateway.port)
        defer { client.closeSocket() }
        _ = try client.discover()

        XCTAssertThrowsError(try client.login(username: "example-user", password: "example-password")) { error in
            guard case PortalError.authenticationRejected(let code, _) = error else {
                XCTFail("Expected authenticationRejected, got \(error)")
                return
            }
            XCTAssertEqual(code, 2)
        }
        XCTAssertFalse(gateway.sawLogout)

        // A rejected login must still be able to end the existing server
        // session using the username that was just rejected.
        try client.logout()
        XCTAssertTrue(gateway.sawLogout)
        Thread.sleep(forTimeInterval: 0.1)
        XCTAssertEqual(gateway.loginAttempts, 1, "A rejected login must not be retried automatically.")
        XCTAssertTrue(gateway.validationErrors.values.isEmpty, "\(gateway.validationErrors.values)")
    }

    func testLoginWithoutUploadClientVersionSendsPlainUsername() throws {
        let local = try NetworkInfo.resolve(toward: "127.0.0.1", port: 50200)
        let gateway = try MockPortalGateway(ip: local.ipBytes, uploadClientVersion: false)
        gateway.start()
        defer { gateway.stop() }

        let client = try PortalClient(server: local.ip, port: gateway.port)
        defer { client.closeSocket() }
        _ = try client.discover()
        _ = try client.login(username: "example-user",
                             password: "example-password",
                             uploadClientVersion: false)
        try client.logout()
        XCTAssertTrue(gateway.validationErrors.values.isEmpty, "\(gateway.validationErrors.values)")
    }

    func testDiscoverIgnoresMismatchedSerialAndReadsDefaultDomainAndTimeouts() throws {
        let local = try NetworkInfo.resolve(toward: "127.0.0.1", port: 50200)
        let gateway = try MockPortalGateway(ip: local.ipBytes, injectStaleSerialBeforeReply: true)
        gateway.start()
        defer { gateway.stop() }

        let client = try PortalClient(server: local.ip, port: gateway.port)
        defer { client.closeSocket() }

        let info = try client.discover()
        XCTAssertEqual(info.defaultDomain, "default")
        XCTAssertEqual(info.loginTimeoutMilliseconds, 15_000)
        XCTAssertEqual(info.logoutTimeoutMilliseconds, 3_000)
    }

    func testTriggerImmediateHeartbeatWakesLongIntervalLoop() throws {
        let local = try NetworkInfo.resolve(toward: "127.0.0.1", port: 50200)
        let gateway = try MockPortalGateway(ip: local.ipBytes, heartbeatIntervalMilliseconds: 60_000)
        gateway.start()
        defer { gateway.stop() }

        let client = try PortalClient(server: local.ip, port: gateway.port)
        defer { client.closeSocket() }
        _ = try client.discover()
        _ = try client.login(username: "example-user", password: "example-password")

        let stopFlag = Flag()
        let firstBeat = expectation(description: "initial heartbeat")
        let secondBeat = expectation(description: "wake heartbeat")
        let finished = expectation(description: "heartbeat loop finished")
        let errors = ResultBox()
        var count = 0
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try client.runHeartbeat(stop: { stopFlag.value }, onHeartbeat: { _ in
                    count += 1
                    if count == 1 {
                        firstBeat.fulfill()
                    } else if count == 2 {
                        secondBeat.fulfill()
                        stopFlag.set(true)
                    }
                })
            } catch {
                errors.append("\(error)")
            }
            finished.fulfill()
        }

        wait(for: [firstBeat], timeout: 5)
        client.triggerImmediateHeartbeat()
        wait(for: [secondBeat, finished], timeout: 5)
        XCTAssertTrue(errors.values.isEmpty, "\(errors.values)")
        XCTAssertEqual(count, 2)
    }

    func testLogoutSucceedsWithUnreadWakeByteAndDelayedReply() throws {
        let local = try NetworkInfo.resolve(toward: "127.0.0.1", port: 50200)
        let gateway = try MockPortalGateway(ip: local.ipBytes,
                                            rejectLoginCode: 2,
                                            logoutReplyDelaySeconds: 0.06)
        gateway.start()
        defer { gateway.stop() }

        let client = try PortalClient(server: local.ip, port: gateway.port)
        defer { client.closeSocket() }
        _ = try client.discover()
        XCTAssertThrowsError(try client.login(username: "example-user", password: "example-password"))

        // Leave an unread wake byte in the self-pipe just like requestLogout() does
        // while the worker is blocked in alreadyOnline waitForStop().
        client.wake()
        try client.logout()
        XCTAssertTrue(gateway.sawLogout)
        XCTAssertTrue(gateway.validationErrors.values.isEmpty, "\(gateway.validationErrors.values)")
    }

    func testHeartbeatAttr111TriggersForcedOffline() throws {
        let local = try NetworkInfo.resolve(toward: "127.0.0.1", port: 50200)
        let gateway = try MockPortalGateway(ip: local.ipBytes, heartbeatAttr111: 1)
        gateway.start()
        defer { gateway.stop() }

        let client = try PortalClient(server: local.ip, port: gateway.port)
        defer { client.closeSocket() }
        _ = try client.discover()
        _ = try client.login(username: "example-user", password: "example-password")

        XCTAssertThrowsError(try client.runHeartbeat(stop: { false }, onHeartbeat: { _ in })) { error in
            guard case PortalError.forcedOffline = error else {
                XCTFail("Expected forcedOffline for attr 111 != 0, got \(error)")
                return
            }
        }
    }

    func testWakeProbeExtendsExpiringHeartbeatDeadline() throws {
        let local = try NetworkInfo.resolve(toward: "127.0.0.1", port: 50200)
        // First heartbeat is dropped while timeout is 300 ms; after 180 ms we
        // fire a wake probe whose reply takes 200 ms (total 380 ms > 300 ms).
        let gateway = try MockPortalGateway(ip: local.ipBytes,
                                            heartbeatIntervalMilliseconds: 60_000,
                                            heartbeatTimeoutMilliseconds: 300,
                                            dropFirstHeartbeat: true,
                                            secondHeartbeatDelaySeconds: 0.20)
        gateway.start()
        defer { gateway.stop() }

        let client = try PortalClient(server: local.ip, port: gateway.port)
        defer { client.closeSocket() }
        _ = try client.discover()
        _ = try client.login(username: "example-user", password: "example-password")

        let stopFlag = Flag()
        let ackSeen = expectation(description: "wake probe acknowledged")
        let finished = expectation(description: "heartbeat loop finished")
        let errors = ResultBox()

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try client.runHeartbeat(stop: { stopFlag.value }, onHeartbeat: { _ in
                    ackSeen.fulfill()
                    stopFlag.set(true)
                })
            } catch {
                errors.append("\(error)")
            }
            finished.fulfill()
        }

        Thread.sleep(forTimeInterval: 0.18)
        client.triggerImmediateHeartbeat()
        wait(for: [ackSeen, finished], timeout: 5)
        XCTAssertTrue(errors.values.isEmpty, "\(errors.values)")
        XCTAssertEqual(gateway.heartbeatCount, 2)
    }

    func testServerNotifyPacket129IsIgnoredDuringLoginAndHeartbeat() throws {
        let local = try NetworkInfo.resolve(toward: "127.0.0.1", port: 50200)
        let gateway = try MockPortalGateway(ip: local.ipBytes, sendNotify129: true)
        gateway.start()
        defer { gateway.stop() }

        let client = try PortalClient(server: local.ip, port: gateway.port)
        defer { client.closeSocket() }
        _ = try client.discover()
        _ = try client.login(username: "example-user", password: "example-password")

        let stopFlag = Flag()
        let ackSeen = expectation(description: "heartbeat acknowledged after type 129 push")
        let finished = expectation(description: "heartbeat loop finished")
        let errors = ResultBox()

        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try client.runHeartbeat(stop: { stopFlag.value }, onHeartbeat: { _ in
                    ackSeen.fulfill()
                    stopFlag.set(true)
                })
            } catch {
                errors.append("\(error)")
            }
            finished.fulfill()
        }

        wait(for: [ackSeen, finished], timeout: 5)
        XCTAssertTrue(errors.values.isEmpty, "\(errors.values)")
        try client.logout()
        XCTAssertTrue(gateway.sawLogout)
    }
}
