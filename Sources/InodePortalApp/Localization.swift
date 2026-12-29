import Foundation
import InodePortalCore

enum AppLanguage: String, CaseIterable, Identifiable {
    case english = "en"
    case chinese = "zh-Hans"

    var id: String { rawValue }

    var shortTitle: String {
        switch self {
        case .english: return "EN"
        case .chinese: return "中文"
        }
    }

    static var systemDefault: AppLanguage {
        language(from: Locale.preferredLanguages.first ?? "en") ?? .english
    }

    static func language(from code: String) -> AppLanguage? {
        let lower = code.lowercased()
        if lower.hasPrefix("zh") { return .chinese }
        if lower.hasPrefix("en") { return .english }
        return nil
    }

    /// Choose between an English and Simplified Chinese wording.
    func text(_ english: String, _ chinese: String) -> String {
        self == .chinese ? chinese : english
    }
}

final class LanguageStore: ObservableObject {
    static let defaultsKey = "interfaceLanguage"

    @Published var language: AppLanguage {
        didSet {
            UserDefaults.standard.set(language.rawValue, forKey: Self.defaultsKey)
        }
    }

    init() {
        #if DEBUG
        let environment = ProcessInfo.processInfo.environment
        if let override = environment["INODE_SNAPSHOT_LANGUAGE"],
           let selected = AppLanguage.language(from: override) {
            self.language = selected
            return
        }
        #endif
        if let saved = UserDefaults.standard.string(forKey: Self.defaultsKey),
           let selected = AppLanguage(rawValue: saved) {
            self.language = selected
        } else {
            self.language = AppLanguage.systemDefault
        }
    }
}

/// Cached thread-safe medium-time formatter used across UI views and status
/// messages to avoid recreating `DateFormatter` on every SwiftUI render or
/// refresh tick.
enum AppTimeFormat {
    private static let lock = NSLock()
    private static let mediumTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .medium
        return formatter
    }()

    static func mediumTime(_ date: Date) -> String {
        lock.lock()
        defer { lock.unlock() }
        return mediumTimeFormatter.string(from: date)
    }
}

/// A message carried in both languages so already-visible status text and
/// Activity entries can switch language immediately.
struct LocalizedMessage: Equatable {
    let english: String
    let chinese: String

    init(_ english: String, _ chinese: String) {
        self.english = english
        self.chinese = chinese
    }

    func text(_ language: AppLanguage) -> String {
        language == .chinese ? chinese : english
    }
}

struct LegacyCleanupError: LocalizedError {
    let message: LocalizedMessage
    var errorDescription: String? { message.english }
}

extension LocalizedMessage {
    static func forError(_ error: Error) -> LocalizedMessage {
        if let failure = error as? LegacyCleanupError { return failure.message }
        if let portal = error as? PortalError { return portalError(portal) }
        if let network = error as? NetworkInfoError { return networkError(network) }
        if let packet = error as? PortalPacketError { return packetError(packet) }
        if let password = error as? PortalCrypto.PasswordEncodingError { return passwordError(password) }
        let raw = error.localizedDescription
        return LocalizedMessage(raw, raw)
    }

    private static func portalError(_ error: PortalError) -> LocalizedMessage {
        let english = error.description
        let chinese: String
        switch error {
        case .invalidServer(let server):
            chinese = "Portal 服务器无效：\(server)"
        case .invalidEndpoint(let endpoint):
            chinese = "Portal 服务器返回的端点无效：\(endpoint)"
        case .emptyCredentials:
            chinese = "请输入账号和密码。"
        case .socket(let detail):
            chinese = "套接字错误：\(detail)"
        case .sendFailed(let detail):
            chinese = "无法发送 Portal 请求：\(detail)"
        case .receiveFailed(let detail):
            chinese = "无法接收 Portal 响应：\(detail)"
        case .timeout(let phase, let target, let detail):
            chinese = "\(chinesePhase(phase))超时 — 未收到来自 \(target) 的有效响应。\(chineseTimeoutDetail(detail))"
        case .rejected(let phase, let code):
            chinese = "\(chinesePhase(phase))失败（服务器错误码 \(code)）。"
        case .authenticationRejected(let code, let explanation):
            chinese = "服务器拒绝登录（错误码 \(code)）。\(chineseAuthenticationExplanation(explanation))"
        case .unsupportedAuthType(let type):
            chinese = "服务器请求的认证类型 \(type) 不受此版本支持。"
        case .forcedOffline:
            chinese = "Portal 服务器已结束会话（强制下线）。"
        case .additionalVerificationRequired(let kind):
            chinese = "服务器要求额外的客户端验证（数据包类型 \(kind)），此版本尚未实现。"
        case .heartbeatRejected(let code):
            chinese = "Portal 心跳被拒绝（服务器错误码 \(code)）。"
        case .notAuthenticated:
            chinese = "尚未登录 Portal。"
        }
        return LocalizedMessage(english, chinese)
    }

    private static func chinesePhase(_ phase: String) -> String {
        switch phase {
        case "Domain query": return "域查询"
        case "Login": return "登录"
        case "Logout": return "退出登录"
        case "Portal heartbeat": return "Portal 心跳"
        default: return phase
        }
    }

    private static func chineseTimeoutDetail(_ detail: String) -> String {
        if detail == "No response was received from the server." {
            return "服务器未返回响应。"
        }
        if detail.hasPrefix("No valid heartbeat acknowledgement arrived within the ") {
            let seconds = detail.split(whereSeparator: { !$0.isNumber }).joined()
            return "心跳在 \(seconds) 秒超时窗口内未收到有效确认。"
        }
        if detail.hasPrefix("Last response had type ") {
            let numbers = detail.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
            if numbers.count >= 2 {
                return "上一个响应类型为 \(numbers[0])，错误码 \(numbers[1])。"
            }
        }
        return detail
    }

    private static func chineseAuthenticationExplanation(_ explanation: String) -> String {
        let dictionary = [
            "The authentication request was rejected.": "认证请求已被拒绝。",
            "The user is already online or has an unfinished session.": "用户已在线或存在未结束的会话。",
            "A login for this user is already in progress; try again shortly.": "该用户正在登录，请稍后重试。",
            "Authentication challenge processing failed.": "认证质询处理失败。",
            "The client version was rejected by the server.": "服务器拒绝了客户端版本。",
            "Authentication network error.": "认证网络错误。",
            "Username or password length is not accepted.": "账号或密码长度不被接受。",
            "This IP address is outside the Portal server's managed range.": "此 IP 地址不在 Portal 服务器管理范围内。",
            "The Portal server is stopping service.": "Portal 服务器正在停止服务。",
            "Authentication failed.": "认证失败。",
            "Username or password check failed": "用户名或密码校验失败",
            "User does not exist": "用户不存在",
            "Password check failed": "密码错误",
            "Account is locked or disabled": "账号已锁定或已禁用",
            "Account or password expired": "账号或密码已过期",
            "Domain or service type restricted": "域或服务类型受限",
            "Terminal or MAC binding check failed": "终端或 MAC 绑定校验失败",
            "Client version check failed": "客户端版本校验失败",
            "Already online or concurrent session limit": "已在线或超出并发会话限制",
            "Authentication server or network problem": "认证服务器或网络故障",
            "No access permission": "无访问权限",
        ]

        var base = explanation
        var suffix = ""
        if let range = explanation.range(of: " Server explanation: ") {
            base = String(explanation[..<range.lowerBound])
            var reasons = String(explanation[range.upperBound...])
            if reasons.hasSuffix(".") { reasons.removeLast() }
            let mapped = reasons.components(separatedBy: "; ").map { dictionary[$0] ?? $0 }.joined(separator: "；")
            suffix = " 服务器说明：\(mapped)。"
        } else if explanation.contains("The server attached an additional rejection reason"),
                  let range = explanation.range(of: " The server attached") {
            base = String(explanation[..<range.lowerBound])
            suffix = " 服务器附加了其他拒绝原因，请检查服务器认证日志。"
        }
        return (dictionary[base] ?? base) + suffix
    }

    private static func networkError(_ error: NetworkInfoError) -> LocalizedMessage {
        let chinese: String
        switch error {
        case .invalidIPv4(let address):
            chinese = "IPv4 地址无效：\(address)"
        case .noRoute(let server):
            chinese = "没有通往 \(server) 的本地 IPv4 路由。"
        case .noMAC(let ip):
            chinese = "无法确定 IP 为 \(ip) 的接口的 MAC 地址。"
        }
        return LocalizedMessage(error.description, chinese)
    }

    private static func packetError(_ error: PortalPacketError) -> LocalizedMessage {
        let chinese: String
        switch error {
        case .tooShort:
            chinese = "Portal 数据包短于 32 字节头部。"
        case .unsupportedVersion(let version):
            chinese = "不支持的 Portal 数据包版本 \(version)。"
        case .tooManyAttributes:
            chinese = "Portal 数据包超过 64 个属性。"
        case .attributeTooLong:
            chinese = "Portal 属性值超过 253 字节。"
        case .packetTooLarge:
            chinese = "Portal 数据包超过 4096 字节。"
        case .invalidIntegrity:
            chinese = "Portal 数据包 MD5 完整性校验失败。"
        case .attributeCountMismatch:
            chinese = "Portal 属性数量与数据包正文不匹配。"
        case .truncatedAttribute:
            chinese = "Portal 属性被截断。"
        case .invalidAttributeLength(let length):
            chinese = "Portal 属性长度无效：\(length)。"
        case .trailingBytes(let count):
            chinese = "Portal 数据包末尾有多余的 \(count) 字节。"
        }
        return LocalizedMessage(error.description, chinese)
    }

    private static func passwordError(_ error: PortalCrypto.PasswordEncodingError) -> LocalizedMessage {
        let chinese: String
        switch error {
        case .unsupportedFlag(let flag):
            chinese = "服务器请求了不支持的 Portal 密码编码标志 \(flag)。"
        case .tooLong(let maximum):
            chinese = "密码（含可选的 RSA 密钥）超过了 Portal 字段的 \(maximum) 字节上限。"
        }
        return LocalizedMessage(error.description, chinese)
    }
}
