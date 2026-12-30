import Foundation
import Darwin

public struct PortalEndpoint: Equatable, Sendable {
    public let ip: [UInt8]
    public let port: UInt16

    public init(ip: [UInt8], port: UInt16) {
        self.ip = ip
        self.port = port
    }

    public var address: String {
        "\(NetworkInfo.formatIPv4(ip)):\(port)"
    }
}

public struct PortalSessionInfo: Sendable {
    public let initialResponse: PortalPacket
    public let authType: UInt8
    public let passwordEncodingFlag: UInt8
    public let loginEndpoint: PortalEndpoint
    public let localNetwork: LocalNetworkInfo
    public let domains: [DomainOption]
    public let defaultDomain: String?
    public let loginTimeoutMilliseconds: Int
    public let logoutTimeoutMilliseconds: Int
    public let startedAt: UInt32
}

public struct PortalHeartbeatStatus: Sendable {
    public let roundTripMilliseconds: Int
    public let intervalMilliseconds: UInt64?
    public let timeoutMilliseconds: UInt64
    public let beatStatus: UInt8
}

/// Blocking, thread-per-session Portal client for one IPv4 gateway.
///
/// Use one instance for the full lifecycle: discover -> login -> heartbeat
/// loop -> logout. It binds an unconnected UDP socket to the local interface
/// IP and accepts responses from the target IP on any source port, matching
/// the original client's behaviour.
public final class PortalClient {
    private let server: String
    private let serverPort: UInt16
    private let socketLock = NSLock()
    private var fd: Int32 = -1
    private var wakeReadFD: Int32 = -1
    private var wakeWriteFD: Int32 = -1
    private var cancelled = false
    private var immediateHeartbeatRequested = false
    private var localNetwork: LocalNetworkInfo
    private var serial: UInt16
    private var key: Data = PortalPacketCodec.defaultKey
    private var startedAt: UInt32 = 0
    private var session: PortalSessionInfo?
    private var username: String = ""
    private var heartbeatState: HeartbeatState?
    private var loggedIn = false
    private var rejectedLoginCanLogout = false
    private var loginAttemptSessionID: Data?

    private struct HeartbeatState {
        var intervalMilliseconds: UInt64?
        var timeoutMilliseconds: UInt64
        var name: Data
        var ipStatus: UInt32
        var beatStatus: UInt8
        var sessionID: Data?
        var basIP: Data?
    }

    public init(server: String, port: UInt16 = 50200) throws {
        guard NetworkInfo.parseIPv4(server) != nil else {
            throw PortalError.invalidServer(server)
        }
        self.server = server
        self.serverPort = port
        self.localNetwork = try NetworkInfo.resolve(toward: server, port: port)
        var generator = SystemRandomNumberGenerator()
        self.serial = UInt16.random(in: 1...65534, using: &generator)
        self.fd = try PortalClient.openBoundSocket(localIP: localNetwork.ipBytes, server: server)
        var wakeFDs: [Int32] = [-1, -1]
        guard Darwin.pipe(&wakeFDs) == 0 else {
            let message = String(cString: strerror(errno))
            close(self.fd)
            self.fd = -1
            throw PortalError.socket("Could not create wake pipe: \(message)")
        }
        _ = fcntl(wakeFDs[0], F_SETFL, O_NONBLOCK)
        _ = fcntl(wakeFDs[1], F_SETFL, O_NONBLOCK)
        self.wakeReadFD = wakeFDs[0]
        self.wakeWriteFD = wakeFDs[1]
    }

    deinit {
        closeSocket()
    }

    public var localInfo: LocalNetworkInfo { localNetwork }

    /// Thread-safe cancellation signal. Wakes any blocking `poll()` on the
    /// worker thread immediately without racing `close(fd)` across threads.
    public func cancel() {
        socketLock.lock()
        cancelled = true
        if wakeWriteFD >= 0 {
            var byte: UInt8 = 1
            _ = Darwin.write(wakeWriteFD, &byte, 1)
        }
        socketLock.unlock()
    }

    /// Wake a blocking `poll()` without marking the socket cancelled or
    /// scheduling an extra heartbeat (for example, when transitioning from
    /// heartbeat polling to explicit logout).
    public func wake() {
        socketLock.lock()
        if wakeWriteFD >= 0 {
            var byte: UInt8 = 3
            _ = Darwin.write(wakeWriteFD, &byte, 1)
        }
        socketLock.unlock()
    }

    /// Wake an active heartbeat loop (for example after system wake from sleep)
    /// so it immediately probes the gateway instead of waiting for the full interval.
    public func triggerImmediateHeartbeat() {
        socketLock.lock()
        immediateHeartbeatRequested = true
        if wakeWriteFD >= 0 {
            var byte: UInt8 = 2
            _ = Darwin.write(wakeWriteFD, &byte, 1)
        }
        socketLock.unlock()
    }

    /// Close owned descriptors safely. Call from the owning worker thread (or
    /// `deinit`) once I/O has finished; use `cancel()` to interrupt from another thread.
    public func closeSocket() {
        socketLock.lock()
        cancelled = true
        let socketFD = fd
        fd = -1
        if wakeWriteFD >= 0 {
            var byte: UInt8 = 1
            _ = Darwin.write(wakeWriteFD, &byte, 1)
            close(wakeWriteFD)
            wakeWriteFD = -1
        }
        if wakeReadFD >= 0 {
            close(wakeReadFD)
            wakeReadFD = -1
        }
        socketLock.unlock()

        if socketFD >= 0 {
            close(socketFD)
        }
    }

    private func currentSocketFD() -> Int32 {
        socketLock.lock()
        defer { socketLock.unlock() }
        return cancelled ? -1 : fd
    }

    private func consumeImmediateHeartbeatRequest() -> Bool {
        socketLock.lock()
        defer { socketLock.unlock() }
        let requested = immediateHeartbeatRequested
        immediateHeartbeatRequested = false
        return requested
    }

    private static func openBoundSocket(localIP: [UInt8], server: String) throws -> Int32 {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else {
            throw PortalError.socket(String(cString: strerror(errno)))
        }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        withUnsafeMutableBytes(of: &addr.sin_addr) { dst in
            dst.copyBytes(from: localIP)
        }
        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else {
            let err = errno
            let message = String(cString: strerror(err))
            close(fd)
            if err == EADDRNOTAVAIL || err == EHOSTUNREACH || err == ENETUNREACH {
                throw NetworkInfoError.noRoute(server)
            }
            throw PortalError.socket("Could not bind UDP socket to \(NetworkInfo.formatIPv4(localIP)): \(message)")
        }
        return fd
    }

    // MARK: - Public operations

    /// Send a read-only domain query (kind 110). No credentials are sent.
    public func discover() throws -> PortalSessionInfo {
        guard currentSocketFD() >= 0 else { throw PortalError.socket("Socket is closed.") }
        let target = PortalEndpoint(ip: try ipv4Bytes(server), port: serverPort)
        let attrs = [
            PortalAttribute(type: 103, value: Data(localNetwork.ipBytes)),
            PortalAttribute(type: 104, value: Data(localNetwork.ipBytes)),
        ]
        let request = try PortalPacketCodec.encode(kind: 110, serial: serial, ip: localNetwork.ipBytes, attributes: attrs, key: key)
        let response = try exchange(request: request, target: target, expectedKind: 111, phase: "Domain query", timeoutMilliseconds: 8000)
        guard response.error == 0 else {
            throw PortalError.rejected(phase: "Domain query", code: response.error)
        }
        guard response.authType <= 1 else {
            throw PortalError.unsupportedAuthType(response.authType)
        }
        let loginEndpoint = try endpoint(from: response, fallback: target)
        let flag = response.byte(55) ?? 0
        let domains = PortalText.domainOptions(from: response)
        let defaultDomain = PortalText.defaultDomain(from: response)
        let loginTimeout = Self.clampedTimeout(response.uint64(116), fallback: 25_000, min: 5_000, max: 60_000)
        // Stock SendOfflinePacket is fire-and-forget; keep logout confirmation
        // bounded to a short window so silent gateways never stall the UI.
        let logoutTimeout = Self.clampedTimeout(response.uint64(117), fallback: 2_000, min: 1_500, max: 3_000)
        let started = UInt32(truncatingIfNeeded: Int64(Date().timeIntervalSince1970))
        self.startedAt = started
        let info = PortalSessionInfo(initialResponse: response,
                                     authType: response.authType,
                                     passwordEncodingFlag: flag,
                                     loginEndpoint: loginEndpoint,
                                     localNetwork: localNetwork,
                                     domains: domains,
                                     defaultDomain: defaultDomain,
                                     loginTimeoutMilliseconds: loginTimeout,
                                     logoutTimeoutMilliseconds: logoutTimeout,
                                     startedAt: started)
        self.session = info
        self.loggedIn = false
        self.heartbeatState = nil
        return info
    }

    /// Authenticate using credentials entered by the user. Call `discover()`
    /// first. Throws `authenticationRejected` if the server rejects the login;
    /// failed logins are never retried automatically.
    public func login(username rawUsername: String,
                      password: String,
                      domain: String = "",
                      uploadClientVersion: Bool = true) throws -> PortalSessionInfo {
        guard let session else { throw PortalError.notAuthenticated }
        guard !rawUsername.isEmpty, !password.isEmpty else { throw PortalError.emptyCredentials }
        let user: String
        if domain.isEmpty || rawUsername.contains("@") {
            user = rawUsername
        } else {
            user = "\(rawUsername)@\(domain)"
        }

        let encodedPassword = try PortalCrypto.encodePassword(password, encryptionFlag: session.passwordEncodingFlag)
        let info = PortalCrypto.clientInfo(mac: localNetwork.mac)
        let usernameAttribute = uploadClientVersion
            ? PortalCrypto.usernameWithVersion(user)
            : PortalText.encodeUsername(user)
        var attrs: [PortalAttribute] = [
            PortalAttribute(type: 33, value: info),
            PortalAttribute(type: 104, value: Data(localNetwork.ipBytes)),
            PortalAttribute(type: 103, value: Data(localNetwork.ipBytes)),
        ]
        if let basIP = session.initialResponse.value(10), basIP.count == 4 {
            attrs.append(PortalAttribute(type: 10, value: basIP))
        }
        attrs.append(PortalAttribute(type: 101, value: usernameAttribute))
        attrs.append(PortalAttribute(type: 102, value: encodedPassword))
        if session.passwordEncodingFlag != 0 {
            attrs.append(PortalAttribute(type: 56, value: Data([session.passwordEncodingFlag])))
        }
        attrs.append(PortalAttribute(type: 113, value: Self.uint32(session.startedAt)))

        let request = try PortalPacketCodec.encode(kind: 100,
                                                   authType: session.authType,
                                                   serial: serial,
                                                   ip: localNetwork.ipBytes,
                                                   attributes: attrs,
                                                   key: key)
        username = user
        loginAttemptSessionID = nil
        rejectedLoginCanLogout = false
        let response = try exchange(request: request,
                                    target: session.loginEndpoint,
                                    expectedKind: 101,
                                    phase: "Login",
                                    timeoutMilliseconds: session.loginTimeoutMilliseconds)
        guard response.error == 0 else {
            loginAttemptSessionID = response.value(100)
            // Error 2 means the account still has a session on the server.
            // Remember the attempted username so logout() can end it even
            // though this login was rejected.
            rejectedLoginCanLogout = response.error == 2
            throw PortalError.authenticationRejected(code: response.error,
                                                     explanation: PortalText.authenticationFailure(from: response))
        }

        var state = try makeHeartbeatState(loginResponse: response, domainResponse: session.initialResponse)
        if state.sessionID == nil {
            state.sessionID = session.initialResponse.value(100)
        }
        if state.basIP == nil {
            let candidate = session.initialResponse.value(10)
            if let candidate, candidate.count == 4 { state.basIP = candidate }
        }
        self.username = user
        self.rejectedLoginCanLogout = false
        self.loginAttemptSessionID = nil
        self.heartbeatState = state
        self.loggedIn = true
        return session
    }

    /// Blocking heartbeat loop. Sends the first heartbeat immediately when
    /// the server supplied a non-zero interval, follows the server's
    /// retransmission/timeout window, and returns normally only when `stop`
    /// returns true. Errors mean the session was rejected, forced offline or
    /// timed out.
    public func runHeartbeat(stop: () -> Bool, onHeartbeat: (PortalHeartbeatStatus) -> Void) throws {
        guard let session, let initialState = heartbeatState, loggedIn else {
            throw PortalError.notAuthenticated
        }
        var state = initialState
        var nextSend: Date? = state.intervalMilliseconds == nil ? nil : Date()
        var lastSentAt: Date?
        var deadline: Date?

        while !stop() {
            let retryMilliseconds: UInt64 = min(state.intervalMilliseconds ?? 5_000, 5_000)
            let immediateProbe = consumeImmediateHeartbeatRequest()
            if immediateProbe {
                nextSend = Date()
            }
            let now = Date()
            if let sendAt = nextSend, sendAt <= now {
                let packet = try makeHeartbeatPacket(state: state, session: session)
                let sendTime = Date()
                try send(packet, to: session.loginEndpoint)
                lastSentAt = sendTime
                if deadline == nil {
                    deadline = sendTime.addingTimeInterval(Double(state.timeoutMilliseconds) / 1000.0)
                } else if immediateProbe {
                    let wakeGrace = sendTime.addingTimeInterval(Double(retryMilliseconds) / 1000.0)
                    if let current = deadline, current < wakeGrace {
                        deadline = wakeGrace
                    }
                }
                nextSend = sendTime.addingTimeInterval(Double(retryMilliseconds) / 1000.0)
            }

            var waitMilliseconds = 250.0
            if let nextSend { waitMilliseconds = min(waitMilliseconds, nextSend.timeIntervalSinceNow * 1000.0) }
            if let deadline { waitMilliseconds = min(waitMilliseconds, deadline.timeIntervalSinceNow * 1000.0) }
            let wait = max(0, min(1000, Int(waitMilliseconds.rounded(.up))))

            if let received = try receiveRaw(timeoutMilliseconds: wait) {
                guard received.sourceIP == session.loginEndpoint.ip else { continue }
                let packet: PortalPacket
                do {
                    packet = try PortalPacketCodec.decode(received.data, key: key)
                } catch {
                    throw PortalError.receiveFailed("Invalid Portal heartbeat response: \(PortalPacketErrorDescription(error))")
                }
                switch packet.kind {
                case 118:
                    throw PortalError.forcedOffline
                case 121, 127:
                    throw PortalError.additionalVerificationRequired(packet.kind)
                case 129:
                    // Unsolicited CAMS/EAD notification push (doCamsNotify in
                    // stock E0660); one-way info packet with no reply required.
                    continue
                case 105:
                    guard packet.serial == serial else { continue }
                    guard packet.error == 0 else { throw PortalError.heartbeatRejected(packet.error) }
                    if let beatReject = packet.byte(111), beatReject != 0 {
                        throw PortalError.forcedOffline
                    }
                    if packet.value(130) != nil {
                        throw PortalError.additionalVerificationRequired(130)
                    }
                    state = try updatedHeartbeatState(from: packet, current: state)
                    deadline = nil
                    nextSend = state.intervalMilliseconds.map { Date().addingTimeInterval(Double($0) / 1000.0) }
                    let rtt = lastSentAt.map { Int(Date().timeIntervalSince($0) * 1000.0) } ?? 0
                    lastSentAt = nil
                    heartbeatState = state
                    onHeartbeat(PortalHeartbeatStatus(roundTripMilliseconds: max(0, rtt),
                                                      intervalMilliseconds: state.intervalMilliseconds,
                                                      timeoutMilliseconds: state.timeoutMilliseconds,
                                                      beatStatus: state.beatStatus))
                default:
                    continue
                }
            }

            if let deadline, Date() >= deadline {
                let seconds = Double(state.timeoutMilliseconds) / 1000.0
                throw PortalError.timeout(phase: "Portal heartbeat",
                                          target: session.loginEndpoint.address,
                                          detail: "No valid heartbeat acknowledgement arrived within the \(Int(seconds))-second timeout window.")
            }
        }
    }

    /// Ask the Portal server to log this session off.
    public func logout() throws {
        guard let session else { throw PortalError.notAuthenticated }
        guard loggedIn || rejectedLoginCanLogout else { return }
        var attrs: [PortalAttribute] = [
            PortalAttribute(type: 103, value: Data(localNetwork.ipBytes)),
            PortalAttribute(type: 104, value: Data(localNetwork.ipBytes)),
        ]
        if let basIP = heartbeatState?.basIP ?? session.initialResponse.value(10), basIP.count == 4 {
            attrs.append(PortalAttribute(type: 10, value: basIP))
        }
        attrs.append(PortalAttribute(type: 101, value: PortalText.encodeUsername(username)))
        if let id = heartbeatState?.sessionID ?? loginAttemptSessionID ?? session.initialResponse.value(100) {
            attrs.append(PortalAttribute(type: 100, value: id))
        }
        let request = try PortalPacketCodec.encode(kind: 102,
                                                   authType: session.authType,
                                                   serial: serial,
                                                   ip: localNetwork.ipBytes,
                                                   attributes: attrs,
                                                   key: key)
        let response = try exchange(request: request,
                                    target: session.loginEndpoint,
                                    expectedKind: 103,
                                    phase: "Logout",
                                    timeoutMilliseconds: session.logoutTimeoutMilliseconds)
        guard response.error == 0 else {
            throw PortalError.rejected(phase: "Logout", code: response.error)
        }
        loggedIn = false
        rejectedLoginCanLogout = false
        loginAttemptSessionID = nil
        heartbeatState = nil
    }

    // MARK: - Heartbeat helpers

    private func makeHeartbeatState(loginResponse: PortalPacket, domainResponse: PortalPacket) throws -> HeartbeatState {
        let interval: UInt64?
        if let raw = loginResponse.value(109) {
            guard raw.count == 8, let value = Self.uint64(raw) else {
                throw PortalError.receiveFailed("Invalid heartbeat interval attribute (109).")
            }
            interval = value == 0 ? nil : value
        } else {
            interval = nil
        }
        var timeout: UInt64 = 90_000
        if let raw = loginResponse.value(119) {
            guard raw.count == 8, let value = Self.uint64(raw) else {
                throw PortalError.receiveFailed("Invalid heartbeat timeout attribute (119).")
            }
            if value != 0 { timeout = value }
        }
        let name: Data
        if let raw = loginResponse.value(114), !raw.isEmpty {
            name = raw
        } else {
            name = Data("m".utf8)
        }
        let ipStatus: UInt32 = loginResponse.uint32(120) ?? 1
        return HeartbeatState(intervalMilliseconds: interval,
                              timeoutMilliseconds: timeout,
                              name: name,
                              ipStatus: ipStatus,
                              beatStatus: 99,
                              sessionID: loginResponse.value(100) ?? domainResponse.value(100),
                              basIP: loginResponse.value(10))
    }

    private func updatedHeartbeatState(from packet: PortalPacket, current: HeartbeatState) throws -> HeartbeatState {
        var state = current
        if let raw = packet.value(109) {
            guard raw.count == 8, let value = Self.uint64(raw) else {
                throw PortalError.receiveFailed("Invalid heartbeat interval in acknowledgement.")
            }
            state.intervalMilliseconds = value == 0 ? nil : value
        }
        if let raw = packet.value(119) {
            guard raw.count == 8, let value = Self.uint64(raw) else {
                throw PortalError.receiveFailed("Invalid heartbeat timeout in acknowledgement.")
            }
            if value != 0 { state.timeoutMilliseconds = value }
        }
        if let status = packet.byte(125) {
            state.beatStatus = status
        }
        if let id = packet.value(100), !id.isEmpty {
            state.sessionID = id
        }
        return state
    }

    private func makeHeartbeatPacket(state: HeartbeatState, session: PortalSessionInfo) throws -> Data {
        var attrs: [PortalAttribute] = [
            PortalAttribute(type: 103, value: Data(localNetwork.ipBytes)),
            PortalAttribute(type: 104, value: Data(localNetwork.ipBytes)),
            PortalAttribute(type: 126, value: Data(localNetwork.ipBytes)),
            PortalAttribute(type: 127, value: Data(localNetwork.ipBytes)),
            PortalAttribute(type: 114, value: state.name),
        ]
        if let sessionID = state.sessionID {
            attrs.append(PortalAttribute(type: 100, value: sessionID))
        }
        if let basIP = state.basIP, basIP.count == 4 {
            attrs.append(PortalAttribute(type: 10, value: basIP))
        }
        attrs.append(PortalAttribute(type: 113, value: Self.uint32(startedAt)))
        attrs.append(PortalAttribute(type: 122, value: Self.uint32(0)))
        attrs.append(PortalAttribute(type: 120, value: Self.uint32(state.ipStatus)))
        attrs.append(PortalAttribute(type: 125, value: Data([state.beatStatus])))
        attrs.append(PortalAttribute(type: 96, value: Data([1])))
        return try PortalPacketCodec.encode(kind: 104,
                                            authType: session.authType,
                                            serial: serial,
                                            ip: localNetwork.ipBytes,
                                            attributes: attrs,
                                            key: key)
    }

    // MARK: - UDP transport

    private struct ReceivedRaw {
        let data: Data
        let sourceIP: [UInt8]
        let sourcePort: UInt16
    }

    private func ipv4Bytes(_ string: String) throws -> [UInt8] {
        guard let bytes = NetworkInfo.parseIPv4(string) else { throw PortalError.invalidServer(string) }
        return bytes
    }

    private func endpoint(from packet: PortalPacket, fallback: PortalEndpoint) throws -> PortalEndpoint {
        var ip = fallback.ip
        var port = fallback.port
        if let rawIP = packet.value(97) {
            let text = String(bytes: rawIP.prefix(while: { $0 != 0 }), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard let parsed = NetworkInfo.parseIPv4(text) else {
                throw PortalError.invalidEndpoint(text)
            }
            ip = parsed
        }
        if let rawPort = packet.value(98) {
            guard rawPort.count == 4 else { throw PortalError.invalidEndpoint("attribute 98 has \(rawPort.count) bytes") }
            let b = [UInt8](rawPort)
            let value = UInt32(b[0]) << 24 | UInt32(b[1]) << 16 | UInt32(b[2]) << 8 | UInt32(b[3])
            guard value > 0, value <= 65535 else { throw PortalError.invalidEndpoint("port \(value)") }
            port = UInt16(value)
        }
        return PortalEndpoint(ip: ip, port: port)
    }

    private func exchange(request: Data, target: PortalEndpoint, expectedKind: UInt8, phase: String, timeoutMilliseconds: Int) throws -> PortalPacket {
        try send(request, to: target)
        let deadline = Date().addingTimeInterval(Double(timeoutMilliseconds) / 1000.0)
        var observedKind: UInt8?
        var observedError: UInt8?
        while true {
            let remaining = Int((deadline.timeIntervalSinceNow * 1000.0).rounded(.up))
            if remaining <= 0 { break }
            guard let raw = try receiveRaw(timeoutMilliseconds: remaining) else { continue }
            guard raw.sourceIP == target.ip else { continue }
            let packet: PortalPacket
            do {
                packet = try PortalPacketCodec.decode(raw.data, key: key)
            } catch {
                throw PortalError.receiveFailed("Invalid response to \(phase): \(PortalPacketErrorDescription(error))")
            }
            observedKind = packet.kind
            observedError = packet.error
            switch packet.kind {
            case 118:
                throw PortalError.forcedOffline
            case 121, 127:
                throw PortalError.additionalVerificationRequired(packet.kind)
            case 129:
                // Unsolicited CAMS/EAD notification push; ignore and keep
                // waiting for the expected response packet.
                continue
            case expectedKind:
                guard packet.serial == serial else { continue }
                return packet
            default:
                continue
            }
        }
        var detail = "No response was received from the server."
        if let observedKind {
            detail = "Last response had type \(observedKind), error code \(observedError ?? 0)."
        }
        throw PortalError.timeout(phase: phase, target: target.address, detail: detail)
    }

    private func send(_ packet: Data, to target: PortalEndpoint) throws {
        let socketFD = currentSocketFD()
        guard socketFD >= 0 else { throw PortalError.socket("Socket is closed.") }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = target.port.bigEndian
        withUnsafeMutableBytes(of: &address.sin_addr) { $0.copyBytes(from: target.ip) }

        let sent: Int = packet.withUnsafeBytes { buffer in
            withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                    sendto(socketFD, buffer.baseAddress, buffer.count, 0, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        if sent != packet.count {
            throw PortalError.sendFailed("\(sent) of \(packet.count) bytes sent: \(String(cString: strerror(errno)))")
        }
    }

    private func receiveRaw(timeoutMilliseconds: Int) throws -> ReceivedRaw? {
        socketLock.lock()
        let isCancelled = cancelled
        let socketFD = fd
        let wakeFD = wakeReadFD
        socketLock.unlock()
        guard !isCancelled, socketFD >= 0 else { throw PortalError.socket("Socket is closed.") }

        let wait = min(max(0, timeoutMilliseconds), Int(Int32.max))
        var descriptors: [pollfd] = [pollfd(fd: socketFD, events: Int16(POLLIN), revents: 0)]
        if wakeFD >= 0 {
            descriptors.append(pollfd(fd: wakeFD, events: Int16(POLLIN), revents: 0))
        }
        let ready = poll(&descriptors, nfds_t(descriptors.count), Int32(wait))
        if ready < 0 {
            if errno == EINTR { return nil }
            throw PortalError.receiveFailed(String(cString: strerror(errno)))
        }
        if ready == 0 { return nil }
        if descriptors.count > 1 && (descriptors[1].revents & Int16(POLLIN)) != 0 {
            var scratch = [UInt8](repeating: 0, count: 64)
            while Darwin.read(wakeFD, &scratch, scratch.count) > 0 {}
            if currentSocketFD() < 0 {
                throw PortalError.socket("Socket is closed.")
            }
            if (descriptors[0].revents & Int16(POLLIN)) == 0 {
                return nil
            }
        }
        if (descriptors[0].revents & Int16(POLLIN)) == 0 {
            if (descriptors[0].revents & Int16(POLLERR)) != 0 {
                throw PortalError.receiveFailed("UDP socket reported an error.")
            }
            return nil
        }

        var storage = sockaddr_in()
        var storageLength = socklen_t(MemoryLayout<sockaddr_in>.size)
        var buffer = [UInt8](repeating: 0, count: 4096)
        let count: Int = withUnsafeMutablePointer(to: &storage) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                recvfrom(socketFD, &buffer, buffer.count, 0, sockaddrPointer, &storageLength)
            }
        }
        if count < 0 {
            if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { return nil }
            throw PortalError.receiveFailed(String(cString: strerror(errno)))
        }
        let ipBytes = withUnsafeBytes(of: storage.sin_addr.s_addr) { Array($0) }
        return ReceivedRaw(data: Data(buffer.prefix(count)), sourceIP: ipBytes, sourcePort: UInt16(storage.sin_port).bigEndian)
    }

    private static func clampedTimeout(_ raw: UInt64?, fallback: Int, min lower: Int, max upper: Int) -> Int {
        guard let raw, raw > 0 else { return fallback }
        let clamped = Swift.min(UInt64(upper), Swift.max(UInt64(lower), raw))
        return Int(clamped)
    }

    private static func uint32(_ value: UInt32) -> Data {
        Data([UInt8(truncatingIfNeeded: value >> 24),
              UInt8(truncatingIfNeeded: value >> 16),
              UInt8(truncatingIfNeeded: value >> 8),
              UInt8(truncatingIfNeeded: value)])
    }

    private static func uint64(_ data: Data) -> UInt64? {
        guard data.count == 8 else { return nil }
        var result: UInt64 = 0
        for byte in data { result = result << 8 | UInt64(byte) }
        return result
    }
}

private func PortalPacketErrorDescription(_ error: Error) -> String {
    if let packetError = error as? PortalPacketError { return packetError.description }
    return String(describing: error)
}
