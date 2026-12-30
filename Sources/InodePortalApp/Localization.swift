import Foundation
import InodePortalCore

/// User-selectable language preference stored in Settings.
enum AppLanguagePreference: String, CaseIterable, Identifiable {
    case system = "system"
    case english = "en"
    case chinese = "zh-Hans"

    var id: String { rawValue }

    var resolvedLanguage: AppLanguage {
        switch self {
        case .system: return AppLanguage.systemDefault
        case .english: return .english
        case .chinese: return .chinese
        }
    }
}

/// Active resolved interface language backed by native macOS `.lproj` bundles.
enum AppLanguage: String, CaseIterable, Identifiable {
    case english = "en"
    case chinese = "zh-Hans"

    var id: String { rawValue }

    var locale: Locale {
        Locale(identifier: rawValue)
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

    /// Look up a key in the active `.lproj/Localizable.strings` bundle.
    func localized(_ key: String) -> String {
        L10n.string(key, language: self)
    }

    /// Look up and format a key in the active `.lproj/Localizable.strings` bundle.
    func localized(_ key: String, _ args: CVarArg...) -> String {
        L10n.format(key, language: self, arguments: args)
    }
}

/// Resolves strings from native macOS `en.lproj` / `zh-Hans.lproj` bundles.
///
/// Looks in `Bundle.main` first (the standard `.app/Contents/Resources/*.lproj`
/// layout used by packaged builds and macOS system localization), falling back
/// to `Bundle.module` when launched via `swift run`.
enum L10n {
    private static let englishBundle: Bundle = resolveBundle(for: "en")
    private static let chineseBundle: Bundle = resolveBundle(for: "zh-Hans")

    private static func resolveBundle(for code: String) -> Bundle {
        if let path = Bundle.main.path(forResource: code, ofType: "lproj"),
           let bundle = Bundle(path: path) {
            return bundle
        }
        #if SWIFT_PACKAGE
        if let path = Bundle.module.path(forResource: code, ofType: "lproj"),
           let bundle = Bundle(path: path) {
            return bundle
        }
        return Bundle.module
        #else
        return Bundle.main
        #endif
    }

    static func bundle(for language: AppLanguage) -> Bundle {
        switch language {
        case .english: return englishBundle
        case .chinese: return chineseBundle
        }
    }

    static func string(_ key: String, language: AppLanguage) -> String {
        let target = bundle(for: language)
        let localized = target.localizedString(forKey: key, value: nil, table: nil)
        if localized != key || language == .english {
            return localized
        }
        return englishBundle.localizedString(forKey: key, value: key, table: nil)
    }

    static func format(_ key: String, language: AppLanguage, arguments: [CVarArg]) -> String {
        let template = string(key, language: language)
        guard !arguments.isEmpty else { return template }
        return String(format: template, locale: language.locale, arguments: arguments)
    }
}

final class LanguageStore: ObservableObject {
    static let defaultsKey = "interfaceLanguage"

    @Published var preference: AppLanguagePreference {
        didSet {
            UserDefaults.standard.set(preference.rawValue, forKey: Self.defaultsKey)
            let resolved = preference.resolvedLanguage
            if language != resolved {
                language = resolved
            }
        }
    }

    @Published private(set) var language: AppLanguage

    init() {
        #if DEBUG
        let environment = ProcessInfo.processInfo.environment
        if let override = environment["INODE_SNAPSHOT_LANGUAGE"],
           let selected = AppLanguage.language(from: override) {
            let pref: AppLanguagePreference = selected == .chinese ? .chinese : .english
            self.preference = pref
            self.language = selected
            return
        }
        #endif
        if let saved = UserDefaults.standard.string(forKey: Self.defaultsKey),
           let storedPreference = AppLanguagePreference(rawValue: saved) {
            self.preference = storedPreference
            self.language = storedPreference.resolvedLanguage
        } else {
            self.preference = .system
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

/// Value-type localization argument so stored status messages and Activity
/// entries switch language immediately without retaining hardcoded literals.
enum LocalizedArg: Equatable {
    case string(String)
    case int(Int)
    case message(LocalizedMessage)
}

/// A message backed by a native `.lproj/Localizable.strings` key (with
/// optional format arguments) so already-visible status text and Activity
/// entries re-render immediately when the user switches language.
struct LocalizedMessage: Equatable {
    enum Content: Equatable {
        case key(String, [LocalizedArg])
        case verbatim(String)
    }

    let content: Content

    init(key: String, _ args: LocalizedArg...) {
        self.content = .key(key, args)
    }

    init(key: String, args: [LocalizedArg]) {
        self.content = .key(key, args)
    }

    static func verbatim(_ text: String) -> LocalizedMessage {
        LocalizedMessage(content: .verbatim(text))
    }

    private init(content: Content) {
        self.content = content
    }

    func text(_ language: AppLanguage) -> String {
        switch content {
        case .verbatim(let raw):
            return raw
        case .key(let key, let args):
            guard !args.isEmpty else { return language.localized(key) }
            let formattedArgs: [CVarArg] = args.map { arg in
                switch arg {
                case .string(let value): return value as NSString
                case .int(let value): return value
                case .message(let nested): return nested.text(language) as NSString
                }
            }
            return L10n.format(key, language: language, arguments: formattedArgs)
        }
    }
}

struct LegacyCleanupError: LocalizedError {
    let message: LocalizedMessage
    var errorDescription: String? { message.text(.english) }
}

extension LocalizedMessage {
    static func forError(_ error: Error) -> LocalizedMessage {
        if let failure = error as? LegacyCleanupError { return failure.message }
        if let portal = error as? PortalError { return portalError(portal) }
        if let network = error as? NetworkInfoError { return networkError(network) }
        if let packet = error as? PortalPacketError { return packetError(packet) }
        if let password = error as? PortalCrypto.PasswordEncodingError { return passwordError(password) }
        if let release = error as? ReleaseMetadataError { return releaseError(release) }
        return .verbatim(error.localizedDescription)
    }

    private static func portalError(_ error: PortalError) -> LocalizedMessage {
        switch error {
        case .invalidServer(let server):
            return LocalizedMessage(key: "error.portal.invalid_server", .string(server))
        case .invalidEndpoint(let endpoint):
            return LocalizedMessage(key: "error.portal.invalid_endpoint", .string(endpoint))
        case .emptyCredentials:
            return LocalizedMessage(key: "error.portal.empty_credentials")
        case .socket(let detail):
            return LocalizedMessage(key: "error.portal.socket", .string(detail))
        case .sendFailed(let detail):
            return LocalizedMessage(key: "error.portal.send_failed", .string(detail))
        case .receiveFailed(let detail):
            return LocalizedMessage(key: "error.portal.receive_failed", .string(detail))
        case .timeout(let phase, let target, let detail):
            return LocalizedMessage(
                key: "error.portal.timeout",
                .message(phaseMessage(phase)),
                .string(target),
                .message(timeoutDetailMessage(detail))
            )
        case .rejected(let phase, let code):
            return LocalizedMessage(
                key: "error.portal.rejected",
                .message(phaseMessage(phase)),
                .int(Int(code))
            )
        case .authenticationRejected(let code, let explanation):
            return LocalizedMessage(
                key: "error.portal.auth_rejected",
                .int(Int(code)),
                .message(authenticationExplanationMessage(explanation))
            )
        case .unsupportedAuthType(let type):
            return LocalizedMessage(key: "error.portal.unsupported_auth_type", .int(Int(type)))
        case .forcedOffline:
            return LocalizedMessage(key: "error.portal.forced_offline")
        case .additionalVerificationRequired(let kind):
            return LocalizedMessage(key: "error.portal.additional_verification", .int(Int(kind)))
        case .heartbeatRejected(let code):
            return LocalizedMessage(key: "error.portal.heartbeat_rejected", .int(Int(code)))
        case .notAuthenticated:
            return LocalizedMessage(key: "error.portal.not_authenticated")
        }
    }

    private static func phaseMessage(_ phase: String) -> LocalizedMessage {
        switch phase {
        case "Domain query": return LocalizedMessage(key: "error.portal.phase.domain_query")
        case "Login": return LocalizedMessage(key: "error.portal.phase.login")
        case "Logout": return LocalizedMessage(key: "error.portal.phase.logout")
        case "Portal heartbeat": return LocalizedMessage(key: "error.portal.phase.heartbeat")
        default: return .verbatim(phase)
        }
    }

    private static func timeoutDetailMessage(_ detail: String) -> LocalizedMessage {
        if detail == "No response was received from the server." {
            return LocalizedMessage(key: "error.portal.timeout.no_response")
        }
        if detail.hasPrefix("No valid heartbeat acknowledgement arrived within the ") {
            let seconds = detail.split(whereSeparator: { !$0.isNumber }).joined()
            return LocalizedMessage(key: "error.portal.timeout.heartbeat_window", .string(seconds))
        }
        if detail.hasPrefix("Last response had type ") {
            let numbers = detail.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
            if numbers.count >= 2 {
                return LocalizedMessage(key: "error.portal.timeout.last_response", .int(numbers[0]), .int(numbers[1]))
            }
        }
        return .verbatim(detail)
    }

    private static let authExplanationKeyByEnglish: [String: String] = [
        "The authentication request was rejected.": "error.auth.rejected",
        "The user is already online or has an unfinished session.": "error.auth.already_online",
        "A login for this user is already in progress; try again shortly.": "error.auth.in_progress",
        "Authentication challenge processing failed.": "error.auth.challenge_failed",
        "The client version was rejected by the server.": "error.auth.client_version_rejected",
        "Authentication network error.": "error.auth.network_error",
        "Username or password length is not accepted.": "error.auth.length_invalid",
        "This IP address is outside the Portal server's managed range.": "error.auth.ip_out_of_range",
        "The Portal server is stopping service.": "error.auth.server_stopping",
        "Authentication failed.": "error.auth.generic",
        "Username or password check failed": "error.auth.reason.credentials",
        "User does not exist": "error.auth.reason.user_missing",
        "Password check failed": "error.auth.reason.password",
        "Account is locked or disabled": "error.auth.reason.locked",
        "Account or password expired": "error.auth.reason.expired",
        "Domain or service type restricted": "error.auth.reason.domain_restricted",
        "Terminal or MAC binding check failed": "error.auth.reason.mac_binding",
        "Client version check failed": "error.auth.reason.client_version",
        "Already online or concurrent session limit": "error.auth.reason.concurrent",
        "Authentication server or network problem": "error.auth.reason.radius",
        "No access permission": "error.auth.reason.no_permission",
    ]

    private static func mapExplanationFragment(_ text: String) -> LocalizedMessage {
        if let key = authExplanationKeyByEnglish[text] {
            return LocalizedMessage(key: key)
        }
        return .verbatim(text)
    }

    private static func authenticationExplanationMessage(_ explanation: String) -> LocalizedMessage {
        if let range = explanation.range(of: " Server explanation: ") {
            let base = String(explanation[..<range.lowerBound])
            var reasonsText = String(explanation[range.upperBound...])
            if reasonsText.hasSuffix(".") { reasonsText.removeLast() }
            let reasons = reasonsText.components(separatedBy: "; ").map(mapExplanationFragment)
            let joined = reasons.dropFirst().reduce(reasons.first ?? .verbatim("")) { acc, item in
                LocalizedMessage(key: "error.auth.reason_join", .message(acc), .message(item))
            }
            return LocalizedMessage(
                key: "error.auth.with_server_explanation",
                .message(mapExplanationFragment(base)),
                .message(joined)
            )
        }
        if explanation.contains("The server attached an additional rejection reason"),
           let range = explanation.range(of: " The server attached") {
            let base = String(explanation[..<range.lowerBound])
            return LocalizedMessage(
                key: "error.auth.with_additional_reason",
                .message(mapExplanationFragment(base))
            )
        }
        return mapExplanationFragment(explanation)
    }

    private static func networkError(_ error: NetworkInfoError) -> LocalizedMessage {
        switch error {
        case .invalidIPv4(let address):
            return LocalizedMessage(key: "error.network.invalid_ipv4", .string(address))
        case .noRoute(let server):
            return LocalizedMessage(key: "error.network.no_route", .string(server))
        case .noMAC(let ip):
            return LocalizedMessage(key: "error.network.no_mac", .string(ip))
        }
    }

    private static func packetError(_ error: PortalPacketError) -> LocalizedMessage {
        switch error {
        case .tooShort:
            return LocalizedMessage(key: "error.packet.too_short")
        case .unsupportedVersion(let version):
            return LocalizedMessage(key: "error.packet.unsupported_version", .int(Int(version)))
        case .tooManyAttributes:
            return LocalizedMessage(key: "error.packet.too_many_attributes")
        case .attributeTooLong:
            return LocalizedMessage(key: "error.packet.attribute_too_long")
        case .packetTooLarge:
            return LocalizedMessage(key: "error.packet.too_large")
        case .invalidIntegrity:
            return LocalizedMessage(key: "error.packet.invalid_integrity")
        case .attributeCountMismatch:
            return LocalizedMessage(key: "error.packet.attribute_count_mismatch")
        case .truncatedAttribute:
            return LocalizedMessage(key: "error.packet.truncated_attribute")
        case .invalidAttributeLength(let length):
            return LocalizedMessage(key: "error.packet.invalid_attribute_length", .int(length))
        case .trailingBytes(let count):
            return LocalizedMessage(key: "error.packet.trailing_bytes", .int(count))
        }
    }

    private static func passwordError(_ error: PortalCrypto.PasswordEncodingError) -> LocalizedMessage {
        switch error {
        case .unsupportedFlag(let flag):
            return LocalizedMessage(key: "error.password.unsupported_flag", .int(Int(flag)))
        case .tooLong(let maximum):
            return LocalizedMessage(key: "error.password.too_long", .int(maximum))
        }
    }

    private static func releaseError(_ error: ReleaseMetadataError) -> LocalizedMessage {
        switch error {
        case .invalidJSON:
            return LocalizedMessage(key: "error.update.invalid_json")
        case .unsupportedRelease:
            return LocalizedMessage(key: "error.update.unsupported_release")
        case .invalidVersion(let raw):
            return LocalizedMessage(key: "error.update.invalid_version", .string(raw))
        case .missingAppZipAsset:
            return LocalizedMessage(key: "error.update.missing_zip")
        case .missingChecksumsAsset:
            return LocalizedMessage(key: "error.update.missing_checksums")
        case .untrustedDownloadURL(let url):
            return LocalizedMessage(key: "error.update.untrusted_url", .string(url))
        case .invalidDigest(let raw):
            return LocalizedMessage(key: "error.update.invalid_digest", .string(raw))
        case .missingChecksumEntry(let file):
            return LocalizedMessage(key: "error.update.missing_checksum_entry", .string(file))
        case .checksumMismatch:
            return LocalizedMessage(key: "error.update.checksum_mismatch")
        }
    }
}
