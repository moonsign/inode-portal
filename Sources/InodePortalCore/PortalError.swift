import Foundation
import CoreFoundation

public enum PortalError: Error, LocalizedError, CustomStringConvertible {
    case invalidServer(String)
    case invalidEndpoint(String)
    case emptyCredentials
    case socket(String)
    case sendFailed(String)
    case receiveFailed(String)
    case timeout(phase: String, target: String, detail: String)
    case rejected(phase: String, code: UInt8)
    case authenticationRejected(code: UInt8, explanation: String)
    case unsupportedAuthType(UInt8)
    case forcedOffline
    case additionalVerificationRequired(UInt8)
    case heartbeatRejected(UInt8)
    case notAuthenticated

    public var errorDescription: String? { description }

    public var description: String {
        switch self {
        case .invalidServer(let s): return "Invalid Portal server: \(s)"
        case .invalidEndpoint(let s): return "Invalid endpoint returned by the Portal server: \(s)"
        case .emptyCredentials: return "Please enter both account and password."
        case .socket(let s): return "Socket error: \(s)"
        case .sendFailed(let s): return "Could not send Portal request: \(s)"
        case .receiveFailed(let s): return "Could not receive Portal response: \(s)"
        case .timeout(let phase, let target, let detail):
            return "\(phase) timed out — no matching response from \(target). \(detail)"
        case .rejected(let phase, let code):
            return "\(phase) failed (server error code \(code))."
        case .authenticationRejected(let code, let explanation):
            return "Login was rejected by the server (error code \(code)). \(explanation)"
        case .unsupportedAuthType(let t):
            return "The server requested authentication type \(t), which is not supported by this build."
        case .forcedOffline:
            return "The Portal server ended the session (forced offline)."
        case .additionalVerificationRequired(let kind):
            return "The server requires additional client verification (packet type \(kind)), which is not implemented."
        case .heartbeatRejected(let code):
            return "Portal heartbeat was rejected (server error code \(code))."
        case .notAuthenticated:
            return "Not logged in to Portal."
        }
    }
}

public enum PortalText {
    private static let gb18030Encoding: String.Encoding = {
        let gbRaw = CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(gbRaw))
    }()

    /// Decode a Portal text attribute (UTF-8 or GBK/GB18030).
    public static func decode(_ data: Data) -> String {
        let bytes = Array(data.prefix(while: { $0 != 0 }))
        if let utf8 = String(bytes: bytes, encoding: .utf8) { return utf8 }
        if let gbk = String(data: Data(bytes), encoding: gb18030Encoding) { return gbk }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Encode a Portal username attribute to match the stock E0660 client:
    /// ASCII stays UTF-8, while non-ASCII (e.g. Chinese) usernames are
    /// encoded as GBK/GB18030 with UTF-8 fallback.
    public static func encodeUsername(_ username: String) -> Data {
        if username.utf8.allSatisfy({ $0 < 0x80 }) {
            return Data(username.utf8)
        }
        if let gbk = username.data(using: gb18030Encoding) {
            return gbk
        }
        return Data(username.utf8)
    }

    public static func domainOptions(from packet: PortalPacket) -> [DomainOption] {
        let rawIDs = decode(packet.value(60) ?? Data())
        let rawNames = decode(packet.value(61) ?? Data())
        let ids = rawIDs.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        let names = rawNames.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        var result: [DomainOption] = []
        for (i, id) in ids.enumerated() where !id.isEmpty {
            let name = i < names.count && !names[i].isEmpty ? names[i] : id
            result.append(DomainOption(id: id, name: name))
        }
        return result
    }

    /// Parse the server-advertised default domain/service type (attr 71 / 0x47).
    public static func defaultDomain(from packet: PortalPacket) -> String? {
        guard let raw = packet.value(71) else { return nil }
        let value = decode(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    /// Map the server's rejection reason without echoing arbitrary raw text
    /// that could contain account details.
    public static func authenticationFailure(from packet: PortalPacket) -> String {
        let mapped: String
        switch packet.error {
        case 1: mapped = "The authentication request was rejected."
        case 2: mapped = "The user is already online or has an unfinished session."
        case 3: mapped = "A login for this user is already in progress; try again shortly."
        case 4: mapped = "Authentication challenge processing failed."
        case 6: mapped = "The client version was rejected by the server."
        case 124: mapped = "Authentication network error."
        case 125: mapped = "Username or password length is not accepted."
        case 126: mapped = "This IP address is outside the Portal server's managed range."
        case 127: mapped = "The Portal server is stopping service."
        default: mapped = "Authentication failed."
        }
        var detail = mapped
        if let raw = packet.value(115) {
            let message = decode(raw).lowercased()
            let categories: [(String, [String])] = [
                ("Username or password check failed", ["用户名或密码", "用户名密码", "username or password", "user name or password"]),
                ("User does not exist", ["用户不存在", "账号不存在", "unknown user", "user does not exist", "user not found"]),
                ("Password check failed", ["密码错误", "密码不正确", "invalid password", "incorrect password", "wrong password"]),
                ("Account is locked or disabled", ["锁定", "禁用", "locked", "disabled"]),
                ("Account or password expired", ["过期", "expired"]),
                ("Domain or service type restricted", ["域", "服务类型", "domain", "service type"]),
                ("Terminal or MAC binding check failed", ["绑定", "终端", "mac", "网卡", "binding"]),
                ("Client version check failed", ["版本", "client version"]),
                ("Already online or concurrent session limit", ["在线", "并发", "already online", "concurrent"]),
                ("Authentication server or network problem", ["认证服务器", "radius", "authentication server", "超时", "timeout"]),
                ("No access permission", ["无权限", "权限不足", "not allowed", "permission denied"]),
            ]
            let found = categories.filter { _, patterns in patterns.contains(where: { message.contains($0) }) }.map(\.0)
            if !found.isEmpty {
                detail += " Server explanation: " + found.joined(separator: "; ") + "."
            } else if !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                detail += " The server attached an additional rejection reason; check the server's authentication log."
            }
        }
        return detail
    }
}

public struct DomainOption: Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}
