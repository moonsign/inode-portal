import Foundation
import CryptoKit

/// Semantic version parsed from a release tag (`v0.1.2`) or Info.plist
/// `CFBundleShortVersionString` (`0.1.2`).
public struct SemanticVersion: Equatable, Comparable, Sendable, CustomStringConvertible {
    public let major: Int
    public let minor: Int
    public let patch: Int
    public let prerelease: String?

    public init(major: Int, minor: Int, patch: Int, prerelease: String? = nil) {
        self.major = major
        self.minor = minor
        self.patch = patch
        self.prerelease = prerelease
    }

    public init?(parsing raw: String) {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("v") || text.hasPrefix("V") {
            text.removeFirst()
        }
        guard !text.isEmpty else { return nil }
        let mainAndPre = text.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let numericParts = mainAndPre[0].split(separator: ".", omittingEmptySubsequences: false)
        guard (2...3).contains(numericParts.count) else { return nil }
        let parsed = numericParts.compactMap { part -> Int? in
            guard !part.isEmpty, part.allSatisfy({ $0 >= "0" && $0 <= "9" }) else { return nil }
            return Int(part)
        }
        guard parsed.count == numericParts.count else { return nil }
        self.major = parsed[0]
        self.minor = parsed[1]
        self.patch = parsed.count == 3 ? parsed[2] : 0
        if mainAndPre.count == 2 {
            let pre = String(mainAndPre[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !pre.isEmpty else { return nil }
            self.prerelease = pre
        } else {
            self.prerelease = nil
        }
    }

    public var description: String {
        let base = "\(major).\(minor).\(patch)"
        if let prerelease { return "\(base)-\(prerelease)" }
        return base
    }

    public static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }
        switch (lhs.prerelease, rhs.prerelease) {
        case (nil, nil): return false
        case (nil, .some): return false
        case (.some, nil): return true
        case (.some(let a), .some(let b)):
            return a.compare(b, options: .numeric) == .orderedAscending
        }
    }
}

public struct GitHubReleaseInfo: Equatable, Sendable {
    public let tagName: String
    public let version: SemanticVersion
    public let releaseURL: URL
    public let notes: String
    public let zipAssetName: String
    public let zipDownloadURL: URL
    public let zipExpectedSHA256: String?
    public let checksumsDownloadURL: URL

    public init(tagName: String,
                version: SemanticVersion,
                releaseURL: URL,
                notes: String,
                zipAssetName: String,
                zipDownloadURL: URL,
                zipExpectedSHA256: String?,
                checksumsDownloadURL: URL) {
        self.tagName = tagName
        self.version = version
        self.releaseURL = releaseURL
        self.notes = notes
        self.zipAssetName = zipAssetName
        self.zipDownloadURL = zipDownloadURL
        self.zipExpectedSHA256 = zipExpectedSHA256
        self.checksumsDownloadURL = checksumsDownloadURL
    }
}

public enum ReleaseMetadataError: Error, Equatable {
    case invalidJSON
    case unsupportedRelease
    case invalidVersion(String)
    case missingAppZipAsset
    case missingChecksumsAsset
    case untrustedDownloadURL(String)
    case invalidDigest(String)
    case missingChecksumEntry(String)
    case checksumMismatch(expected: String, actual: String)
}

public enum ReleaseMetadataParser {
    private struct APIRelease: Decodable {
        let tag_name: String
        let html_url: String
        let body: String?
        let draft: Bool?
        let prerelease: Bool?
        let assets: [APIAsset]
    }

    private struct APIAsset: Decodable {
        let name: String
        let browser_download_url: String
        let digest: String?
    }

    private static let allowedDownloadHosts: Set<String> = [
        "github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com",
    ]

    public static func isAllowedAPIURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased() else { return false }
        return host == "api.github.com"
    }

    public static func isAllowedDownloadURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased() else { return false }
        return allowedDownloadHosts.contains(host)
    }

    /// Validates an HTTP redirect target against the origin policy:
    /// API requests must stay on `api.github.com`, and release asset downloads
    /// must stay on HTTPS hosts in `allowedDownloadHosts`.
    public static func isAllowedRedirect(from originalURL: URL, to targetURL: URL) -> Bool {
        if isAllowedAPIURL(originalURL) {
            return isAllowedAPIURL(targetURL)
        }
        return isAllowedDownloadURL(targetURL)
    }

    /// Parse a GitHub `/releases/latest` response into verified download metadata.
    public static func parseGitHubRelease(from data: Data,
                                          allowPrerelease: Bool = false) throws -> GitHubReleaseInfo {
        let release: APIRelease
        do {
            release = try JSONDecoder().decode(APIRelease.self, from: data)
        } catch {
            throw ReleaseMetadataError.invalidJSON
        }
        if release.draft == true || (!allowPrerelease && release.prerelease == true) {
            throw ReleaseMetadataError.unsupportedRelease
        }
        guard let version = SemanticVersion(parsing: release.tag_name) else {
            throw ReleaseMetadataError.invalidVersion(release.tag_name)
        }
        guard let releaseURL = URL(string: release.html_url),
              isAllowedDownloadURL(releaseURL) else {
            throw ReleaseMetadataError.untrustedDownloadURL(release.html_url)
        }

        let expectedZipName = "iNode-Portal-\(version.description)-arm64.zip"
        guard let zipAsset = release.assets.first(where: { $0.name == expectedZipName })
            ?? release.assets.first(where: { $0.name.hasPrefix("iNode-Portal-") && $0.name.hasSuffix("-arm64.zip") }) else {
            throw ReleaseMetadataError.missingAppZipAsset
        }
        guard let zipURL = URL(string: zipAsset.browser_download_url),
              isAllowedDownloadURL(zipURL) else {
            throw ReleaseMetadataError.untrustedDownloadURL(zipAsset.browser_download_url)
        }

        guard let sumsAsset = release.assets.first(where: { $0.name == "SHA256SUMS.txt" }) else {
            throw ReleaseMetadataError.missingChecksumsAsset
        }
        guard let sumsURL = URL(string: sumsAsset.browser_download_url),
              isAllowedDownloadURL(sumsURL) else {
            throw ReleaseMetadataError.untrustedDownloadURL(sumsAsset.browser_download_url)
        }

        let apiDigest: String?
        if let rawDigest = zipAsset.digest?.trimmingCharacters(in: .whitespacesAndNewlines), !rawDigest.isEmpty {
            guard let parsed = parseSHA256Digest(rawDigest) else {
                throw ReleaseMetadataError.invalidDigest(rawDigest)
            }
            apiDigest = parsed
        } else {
            apiDigest = nil
        }
        return GitHubReleaseInfo(
            tagName: release.tag_name,
            version: version,
            releaseURL: releaseURL,
            notes: (release.body ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            zipAssetName: zipAsset.name,
            zipDownloadURL: zipURL,
            zipExpectedSHA256: apiDigest,
            checksumsDownloadURL: sumsURL
        )
    }

    public static func parseSHA256Digest(_ raw: String?) -> String? {
        guard var text = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !text.isEmpty else { return nil }
        if text.hasPrefix("sha256:") {
            text = String(text.dropFirst("sha256:".count))
        }
        guard text.count == 64,
              text.unicodeScalars.allSatisfy({
                  ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f")
              }) else { return nil }
        return text
    }

    /// Parse standard `shasum -a 256` output into `[basename: lowercaseHexSHA256]`.
    public static func parseChecksums(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
            let parts = trimmed.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard parts.count == 2 else { continue }
            guard let hash = parseSHA256Digest(String(parts[0])) else { continue }
            var file = String(parts[1]).trimmingCharacters(in: .whitespaces)
            if file.hasPrefix("*") { file.removeFirst() }
            let basename = URL(fileURLWithPath: file).lastPathComponent
            guard !basename.isEmpty else { continue }
            result[basename] = hash
        }
        return result
    }

    public static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func verifyDownloadedZip(_ zipData: Data,
                                           filename: String,
                                           checksumsText: String,
                                           apiDigest: String? = nil) throws {
        let checksums = parseChecksums(checksumsText)
        guard let expected = checksums[filename] else {
            throw ReleaseMetadataError.missingChecksumEntry(filename)
        }
        if let apiDigest, apiDigest != expected {
            throw ReleaseMetadataError.checksumMismatch(expected: apiDigest, actual: expected)
        }
        let actual = sha256Hex(of: zipData)
        guard actual == expected else {
            throw ReleaseMetadataError.checksumMismatch(expected: expected, actual: actual)
        }
    }
}
