import XCTest
import CommonCrypto
@testable import InodePortalCore

final class InodePortalCoreTests: XCTestCase {
    func testPacketRoundTripAndIntegrity() throws {
        let ip: [UInt8] = [192, 0, 2, 7]
        let packet = try PortalPacketCodec.encode(
            kind: 110,
            serial: 0x1234,
            ip: ip,
            attributes: [
                PortalAttribute(type: 103, value: Data(ip)),
                PortalAttribute(type: 104, value: Data(ip)),
            ]
        )
        let decoded = try PortalPacketCodec.decode(packet)
        XCTAssertEqual(decoded.kind, 110)
        XCTAssertEqual(decoded.serial, 0x1234)
        XCTAssertEqual(decoded.attributes.count, 2)
        XCTAssertEqual(decoded.value(103), Data(ip))

        var corrupted = [UInt8](packet)
        corrupted[40] ^= 0x01
        XCTAssertThrowsError(try PortalPacketCodec.decode(Data(corrupted))) { error in
            XCTAssertEqual(error as? PortalPacketError, .invalidIntegrity)
        }
    }

    func testSyntheticDomainResponseParses() throws {
        func bigEndian(_ value: UInt64) -> Data {
            Data((0..<8).reversed().map { UInt8((value >> ($0 * 8)) & 0xff) })
        }
        let payload = try PortalPacketCodec.encode(
            kind: 111,
            authType: 1,
            serial: 0x1234,
            ip: [192, 0, 2, 7],
            attributes: [
                PortalAttribute(type: 109, value: bigEndian(600_000)),
                PortalAttribute(type: 119, value: bigEndian(1_800_000)),
                PortalAttribute(type: 55, value: Data([1])),
                PortalAttribute(type: 97, value: Data("192.0.2.10".utf8)),
                PortalAttribute(type: 60, value: Data()),
                PortalAttribute(type: 61, value: Data()),
            ]
        )
        let packet = try PortalPacketCodec.decode(payload)
        XCTAssertEqual(packet.kind, 111)
        XCTAssertEqual(packet.authType, 1)
        XCTAssertEqual(packet.error, 0)
        XCTAssertEqual(packet.uint64(109), 600_000)
        XCTAssertEqual(packet.uint64(119), 1_800_000)
        XCTAssertEqual(packet.byte(55), 1)
        XCTAssertEqual(packet.value(97), Data("192.0.2.10".utf8))
        XCTAssertTrue(PortalText.domainOptions(from: packet).isEmpty)
    }

    func testPasswordEncoderMatchesE0660RawPasswordVector() throws {
        // Output of the installed E0660 arm64 libiNodeUtility.dylib
        // utl_EncryptHashKey for a synthetic password zero-padded to 32 bytes,
        // key words [0x35469812, 0x83479025, 0x23192486, 0x36615829], 16 rounds.
        let encoded = try PortalCrypto.encodePassword("example-password", encryptionFlag: 1)
        let expected = "0414b04dfa8f2412fc3f3503122ec3c5d2b3265832d34baad2b3265832d34baa"
        XCTAssertEqual(encoded.map { String(format: "%02x", $0) }.joined(), expected)
        XCTAssertEqual(encoded.count, 32)
    }

    func testPlaintextPasswordIsSentRawInE0660() throws {
        let encoded = try PortalCrypto.encodePassword("abc", encryptionFlag: 0)
        XCTAssertEqual(Array(encoded), [0x61, 0x62, 0x63])
    }

    func testPasswordLengthLimit() {
        XCTAssertThrowsError(try PortalCrypto.encodePassword(String(repeating: "a", count: 33), encryptionFlag: 1))
        XCTAssertNoThrow(try PortalCrypto.encodePassword(String(repeating: "a", count: 32), encryptionFlag: 1))
    }

    func testVersionBytesAndClientInfoShape() {
        let seed: [UInt8] = [1, 2, 3, 4]
        let version = PortalCrypto.versionBytes(seed: seed)
        XCTAssertEqual(version.count, 20)
        XCTAssertFalse(version.contains(0))
        let base64 = Data(version).base64EncodedString()
        XCTAssertEqual(base64.count, 28)
        let info = PortalCrypto.clientInfo(mac: "aa:bb:cc:dd:ee:ff", versionSeed: seed)
        XCTAssertEqual(Array(info.prefix(2)), [1, 30])
        XCTAssertEqual(Array(info.dropFirst(2).prefix(28)), Array(base64.utf8))
        let username = PortalCrypto.usernameWithVersion("example-user", versionSeed: seed)
        XCTAssertEqual(Array(username.prefix(2)), [0x06, 0x07])
        XCTAssertEqual(username.count, 2 + 30 + "example-user".utf8.count)
        let field = Array(username[2..<32])
        XCTAssertEqual(field.count, 30)
        XCTAssertEqual(String(bytes: field.prefix(28), encoding: .utf8), base64)
        XCTAssertEqual(field.suffix(2), [0x20, 0x20])
    }

    func testVersionMixMatchesOriginalLibraryOutput() {
        // Reproduces the 20 bytes returned by the installed original
        // libiNodeUtility GetMixedProductVersion when no
        // resource version is loaded (text "EN1") and the recovered random
        // seed is 58 aa fc f8.
        let seed: [UInt8] = [0x58, 0xaa, 0xfc, 0xf8]
        let out = PortalCrypto.mixedVersion(text: "EN1", seed: seed)
        XCTAssertEqual(out.map { String(format: "%02x", $0) }.joined(),
                       "31387f4b2f7b5b1c58227e521607272514e6d481")
    }

    func testVersionBytesUsesE0660ProductText() {
        let out = PortalCrypto.versionBytes(seed: [1, 2, 3, 4])
        XCTAssertEqual(out.map { String(format: "%02x", $0) }.joined(),
                       "38677e181d5437257c4d49612306782c4d4e2b7d")
    }

    func testHelperEncodings() {
        let data = Data([0, 0, 0, 0, 0, 0x09, 0x27, 0xc0])
        var result: UInt64 = 0
        for byte in data { result = result << 8 | UInt64(byte) }
        XCTAssertEqual(result, 600_000)
    }

    func testUnsupportedPasswordEncodingFlagThrows() {
        XCTAssertThrowsError(try PortalCrypto.encodePassword("abc", encryptionFlag: 2)) { error in
            guard case PortalCrypto.PasswordEncodingError.unsupportedFlag(let flag) = error else {
                XCTFail("Expected unsupportedFlag, got \(error)")
                return
            }
            XCTAssertEqual(flag, 2)
        }
    }

    func testVersionBytesExplicitSeedDoesNotHangWhenZeroByteProduced() {
        // Construct a 4-byte seed whose mixedVersion output contains a 0x00 byte
        // (by choosing seed byte 0 so mixed byte 16 becomes 0).
        let text = "EN1\(PortalCrypto.clientVersion)"
        var zeroProducingSeed: [UInt8]?
        for b0: UInt8 in 0...255 {
            let candidate: [UInt8] = [b0, 1, 2, 3]
            if PortalCrypto.mixedVersion(text: text, seed: candidate).contains(0) {
                zeroProducingSeed = candidate
                break
            }
        }
        guard let seed = zeroProducingSeed else {
            XCTFail("Expected to find a seed producing a zero byte")
            return
        }
        let out = PortalCrypto.versionBytes(seed: seed)
        XCTAssertEqual(out.count, 20)
        XCTAssertTrue(out.contains(0))
    }

    func testNonASCIIUsernameUsesGBKEncoding() {
        XCTAssertEqual(PortalText.encodeUsername("alice"), Data("alice".utf8))
        let chinese = "测试"
        let encoded = PortalText.encodeUsername(chinese)
        // GBK/GB18030 for "测试" is B2 E2 CA D4 (4 bytes, not 6-byte UTF-8)
        XCTAssertEqual(Array(encoded), [0xb2, 0xe2, 0xca, 0xd4])
        let withVersion = PortalCrypto.usernameWithVersion(chinese, versionSeed: [1, 2, 3, 4])
        XCTAssertEqual(Array(withVersion.suffix(4)), [0xb2, 0xe2, 0xca, 0xd4])
    }

    func testDefaultDomainAttribute71Parses() throws {
        let payload = try PortalPacketCodec.encode(
            kind: 111,
            authType: 1,
            serial: 0x1234,
            ip: [192, 0, 2, 7],
            attributes: [
                PortalAttribute(type: 60, value: Data("corp,guest".utf8)),
                PortalAttribute(type: 61, value: Data("Corporate,Guest".utf8)),
                PortalAttribute(type: 71, value: Data("guest".utf8)),
            ]
        )
        let packet = try PortalPacketCodec.decode(payload)
        XCTAssertEqual(PortalText.defaultDomain(from: packet), "guest")
    }

    func testLegacyProfileParserFallbacksGBKAndSaveFlag() {
        func encryptStockPassword(_ plain: String) -> String {
            let key: [UInt8] = [0x6c, 0x69, 0x75, 0x61, 0x6e, 0x38, 0x31, 0x34]
            let input = Data(plain.utf8)
            var out = Data(count: input.count + kCCBlockSizeDES)
            var outLen = 0
            let status = key.withUnsafeBytes { kb in
                input.withUnsafeBytes { ib in
                    out.withUnsafeMutableBytes { ob in
                        CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmDES),
                                CCOptions(kCCOptionECBMode | kCCOptionPKCS7Padding),
                                kb.baseAddress, kCCKeySizeDES, nil,
                                ib.baseAddress, input.count,
                                ob.baseAddress, ob.count, &outLen)
                    }
                }
            }
            XCTAssertEqual(status, CCCryptorStatus(kCCSuccess))
            return out.prefix(outLen).base64EncodedString()
        }

        let encrypted = encryptStockPassword("example-password")
        let gbRaw = CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        let gbEncoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(gbRaw))

        // Blank PORTAL_SERVER falls back to TRANSFER_SERVER; GB18030 CONNECT_NAME decodes cleanly;
        // SAVE_PASSWORD=1 decrypts saved password.
        let icnfWithFallback = """
        CONNECT_NAME=测试连接\t
        PORTAL_SERVER=\t
        TRANSFER_SERVER=192.0.2.10\t
        USER_NAME=alice\t
        SAVE_PASSWORD=1\t
        PASSWORD=\(encrypted)\t
        UPSEND_VERSION=0\t
        NEED_RESUME_CONN=1\t
        """
        let gbData = icnfWithFallback.data(using: gbEncoding)!
        let parsed = LegacyProfileParser.parse(data: gbData)
        XCTAssertEqual(parsed?.server, "192.0.2.10")
        XCTAssertEqual(parsed?.username, "alice")
        XCTAssertEqual(parsed?.password, "example-password")
        XCTAssertEqual(parsed?.savePassword, true)
        XCTAssertEqual(parsed?.uploadClientVersion, false)
        XCTAssertEqual(parsed?.autoReconnect, true)

        // Blank USER_NAME must NOT fall back to CONNECT_NAME.
        let missingUser = """
        CONNECT_NAME=Portal连接
        PORTAL_SERVER=192.0.2.10
        USER_NAME=\t
        """
        XCTAssertNil(LegacyProfileParser.parse(data: Data(missingUser.utf8)))

        // SAVE_PASSWORD=0 must not import PASSWORD.
        let unsaved = """
        PORTAL_SERVER=192.0.2.10
        USER_NAME=alice
        SAVE_PASSWORD=0
        PASSWORD=\(encrypted)
        """
        let parsedUnsaved = LegacyProfileParser.parse(data: Data(unsaved.utf8))
        XCTAssertEqual(parsedUnsaved?.savePassword, false)
        XCTAssertNil(parsedUnsaved?.password)
    }
}
