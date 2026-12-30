import XCTest
@testable import InodePortalCore

final class ReleaseMetadataTests: XCTestCase {
    func testSemanticVersionParsingAndComparison() {
        XCTAssertEqual(SemanticVersion(parsing: "v0.1.1"), SemanticVersion(major: 0, minor: 1, patch: 1))
        XCTAssertEqual(SemanticVersion(parsing: "0.2"), SemanticVersion(major: 0, minor: 2, patch: 0))
        XCTAssertEqual(SemanticVersion(parsing: "v1.2.3-rc.1"), SemanticVersion(major: 1, minor: 2, patch: 3, prerelease: "rc.1"))
        XCTAssertNil(SemanticVersion(parsing: ""))
        XCTAssertNil(SemanticVersion(parsing: "v1"))
        XCTAssertNil(SemanticVersion(parsing: "v1.2.x"))

        XCTAssertTrue(SemanticVersion(parsing: "0.1.1")! < SemanticVersion(parsing: "0.1.2")!)
        XCTAssertTrue(SemanticVersion(parsing: "0.1.9")! < SemanticVersion(parsing: "0.2.0")!)
        XCTAssertTrue(SemanticVersion(parsing: "0.2.0-beta.1")! < SemanticVersion(parsing: "0.2.0")!)
        XCTAssertFalse(SemanticVersion(parsing: "0.1.1")! < SemanticVersion(parsing: "0.1.1")!)
    }

    func testParseGitHubReleaseAndVerifyChecksum() throws {
        let zipPayload = Data("synthetic-zip-payload".utf8)
        let hash = ReleaseMetadataParser.sha256Hex(of: zipPayload)
        let json = """
        {
          "tag_name": "v0.2.0",
          "html_url": "https://github.com/moonsign/inode-portal/releases/tag/v0.2.0",
          "body": "Bug fixes and auto-update support.",
          "draft": false,
          "prerelease": false,
          "assets": [
            {
              "name": "iNode-Portal-0.2.0-arm64.zip",
              "browser_download_url": "https://github.com/moonsign/inode-portal/releases/download/v0.2.0/iNode-Portal-0.2.0-arm64.zip",
              "digest": "sha256:\(hash)"
            },
            {
              "name": "SHA256SUMS.txt",
              "browser_download_url": "https://github.com/moonsign/inode-portal/releases/download/v0.2.0/SHA256SUMS.txt"
            }
          ]
        }
        """
        let release = try ReleaseMetadataParser.parseGitHubRelease(from: Data(json.utf8))
        XCTAssertEqual(release.version, SemanticVersion(major: 0, minor: 2, patch: 0))
        XCTAssertEqual(release.zipAssetName, "iNode-Portal-0.2.0-arm64.zip")
        XCTAssertEqual(release.zipExpectedSHA256, hash)

        let sums = "\(hash)  iNode-Portal-0.2.0-arm64.zip\n"
        XCTAssertNoThrow(try ReleaseMetadataParser.verifyDownloadedZip(
            zipPayload,
            filename: release.zipAssetName,
            checksumsText: sums,
            apiDigest: release.zipExpectedSHA256
        ))

        XCTAssertThrowsError(try ReleaseMetadataParser.verifyDownloadedZip(
            Data("tampered".utf8),
            filename: release.zipAssetName,
            checksumsText: sums,
            apiDigest: release.zipExpectedSHA256
        )) { error in
            guard case ReleaseMetadataError.checksumMismatch = error else {
                XCTFail("Expected checksumMismatch, got \(error)")
                return
            }
        }
    }

    func testRejectsUntrustedDownloadHostAndPrerelease() {
        let untrustedJSON = """
        {
          "tag_name": "v0.2.0",
          "html_url": "https://github.com/moonsign/inode-portal/releases/tag/v0.2.0",
          "draft": false,
          "prerelease": false,
          "assets": [
            {
              "name": "iNode-Portal-0.2.0-arm64.zip",
              "browser_download_url": "https://evil.example/iNode-Portal-0.2.0-arm64.zip"
            },
            {
              "name": "SHA256SUMS.txt",
              "browser_download_url": "https://github.com/moonsign/inode-portal/releases/download/v0.2.0/SHA256SUMS.txt"
            }
          ]
        }
        """
        XCTAssertThrowsError(try ReleaseMetadataParser.parseGitHubRelease(from: Data(untrustedJSON.utf8))) { error in
            guard case ReleaseMetadataError.untrustedDownloadURL = error else {
                XCTFail("Expected untrustedDownloadURL, got \(error)")
                return
            }
        }

        let prereleaseJSON = """
        {
          "tag_name": "v0.2.0-rc.1",
          "html_url": "https://github.com/moonsign/inode-portal/releases/tag/v0.2.0-rc.1",
          "draft": false,
          "prerelease": true,
          "assets": []
        }
        """
        XCTAssertThrowsError(try ReleaseMetadataParser.parseGitHubRelease(from: Data(prereleaseJSON.utf8))) { error in
            XCTAssertEqual(error as? ReleaseMetadataError, .unsupportedRelease)
        }
    }

    func testRejectsMalformedAPIDigestAndDisallowedRedirects() {
        let badDigestJSON = """
        {
          "tag_name": "v0.2.1",
          "html_url": "https://github.com/moonsign/inode-portal/releases/tag/v0.2.1",
          "draft": false,
          "prerelease": false,
          "assets": [
            {
              "name": "iNode-Portal-0.2.1-arm64.zip",
              "browser_download_url": "https://github.com/moonsign/inode-portal/releases/download/v0.2.1/iNode-Portal-0.2.1-arm64.zip",
              "digest": "sha256:not-a-valid-hex-digest"
            },
            {
              "name": "SHA256SUMS.txt",
              "browser_download_url": "https://github.com/moonsign/inode-portal/releases/download/v0.2.1/SHA256SUMS.txt"
            }
          ]
        }
        """
        XCTAssertThrowsError(try ReleaseMetadataParser.parseGitHubRelease(from: Data(badDigestJSON.utf8))) { error in
            guard case ReleaseMetadataError.invalidDigest = error else {
                XCTFail("Expected invalidDigest, got \(error)")
                return
            }
        }

        let apiURL = URL(string: "https://api.github.com/repos/moonsign/inode-portal/releases/latest")!
        let apiRedirectOK = URL(string: "https://api.github.com/repositories/12345/releases/latest")!
        let githubAssetURL = URL(string: "https://github.com/moonsign/inode-portal/releases/download/v0.2.1/iNode-Portal-0.2.1-arm64.zip")!
        let cdnRedirectOK = URL(string: "https://release-assets.githubusercontent.com/github-production-release-asset/1/2")!
        let evilRedirect = URL(string: "https://evil.example/payload.zip")!
        let insecureRedirect = URL(string: "http://release-assets.githubusercontent.com/payload.zip")!

        XCTAssertTrue(ReleaseMetadataParser.isAllowedRedirect(from: apiURL, to: apiRedirectOK))
        XCTAssertFalse(ReleaseMetadataParser.isAllowedRedirect(from: apiURL, to: cdnRedirectOK))
        XCTAssertFalse(ReleaseMetadataParser.isAllowedRedirect(from: apiURL, to: evilRedirect))

        XCTAssertTrue(ReleaseMetadataParser.isAllowedRedirect(from: githubAssetURL, to: cdnRedirectOK))
        XCTAssertFalse(ReleaseMetadataParser.isAllowedRedirect(from: githubAssetURL, to: evilRedirect))
        XCTAssertFalse(ReleaseMetadataParser.isAllowedRedirect(from: githubAssetURL, to: insecureRedirect))
    }
}
