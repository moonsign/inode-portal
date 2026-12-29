import Foundation
import CommonCrypto

public struct LegacyPortalProfile: Equatable, Sendable {
    public let server: String
    public let username: String
    public let password: String?
    public let savePassword: Bool
    public let uploadClientVersion: Bool
    public let autoReconnect: Bool

    public init(server: String,
                username: String,
                password: String?,
                savePassword: Bool,
                uploadClientVersion: Bool,
                autoReconnect: Bool) {
        self.server = server
        self.username = username
        self.password = password
        self.savePassword = savePassword
        self.uploadClientVersion = uploadClientVersion
        self.autoReconnect = autoReconnect
    }
}

/// Pure parser and DES-ECB/PKCS#7 decoder for stock iNodeClient `.icnf`
/// Portal profiles (`/Applications/iNodeClient/clientfiles/5020/*.icnf`).
///
/// The stock client stores `PASSWORD` as Base64(DES-ECB/PKCS#7(password)) with
/// the vendor's fixed legacy local key (`utl_encrpt`/`utl_decrpt` in the
/// shipped libiNodeUtility). That is obfuscation, not secure storage.
public enum LegacyProfileParser {
    private static let stockPasswordKey: [UInt8] = [
        0x6c, 0x69, 0x75, 0x61, 0x6e, 0x38, 0x31, 0x34,
    ]

    public static func parse(data: Data) -> LegacyPortalProfile? {
        let content = PortalText.decode(data)
        var values: [String: String] = [:]
        for line in content.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            let key = parts[0].trimmingCharacters(in: .whitespacesAndNewlines)
            let value = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
            values[key] = value
        }
        func nonEmpty(_ key: String) -> String? {
            guard let raw = values[key], !raw.isEmpty else { return nil }
            return raw
        }
        let server = nonEmpty("PORTAL_SERVER") ?? nonEmpty("TRANSFER_SERVER") ?? ""
        let username = nonEmpty("USER_NAME") ?? ""
        guard !server.isEmpty, !username.isEmpty else { return nil }
        let savedFlag = nonEmpty("SAVE_PASSWORD") != "0"
        let savedPassword = savedFlag ? nonEmpty("PASSWORD").flatMap(decryptSavedPassword) : nil
        let uploadVersion = nonEmpty("UPSEND_VERSION") != "0"
        let autoReconnect = nonEmpty("NEED_RESUME_CONN") != "0"
        return LegacyPortalProfile(
            server: server,
            username: username,
            password: savedPassword,
            savePassword: savedFlag && savedPassword != nil,
            uploadClientVersion: uploadVersion,
            autoReconnect: autoReconnect
        )
    }

    /// Match the stock `utl_decrpt` profile field. The stock cipher uses its
    /// fixed legacy DES key, ECB mode and PKCS#7 padding, then Base64.
    public static func decryptSavedPassword(_ encoded: String) -> String? {
        guard !encoded.isEmpty, let cipher = Data(base64Encoded: encoded), !cipher.isEmpty else {
            return nil
        }
        let outputCapacity = cipher.count + kCCBlockSizeDES
        var output = Data(count: outputCapacity)
        var outputLength = 0
        let options = CCOptions(kCCOptionECBMode | kCCOptionPKCS7Padding)
        let status = stockPasswordKey.withUnsafeBytes { keyBytes in
            cipher.withUnsafeBytes { cipherBytes in
                output.withUnsafeMutableBytes { outputBytes in
                    CCCrypt(
                        CCOperation(kCCDecrypt),
                        CCAlgorithm(kCCAlgorithmDES),
                        options,
                        keyBytes.baseAddress,
                        kCCKeySizeDES,
                        nil,
                        cipherBytes.baseAddress,
                        cipher.count,
                        outputBytes.baseAddress,
                        outputCapacity,
                        &outputLength
                    )
                }
            }
        }
        guard status == kCCSuccess, outputLength > 0 else { return nil }
        output.removeSubrange(outputLength..<output.count)
        let password = PortalText.decode(output)
        guard !password.isEmpty else { return nil }
        return password
    }
}
