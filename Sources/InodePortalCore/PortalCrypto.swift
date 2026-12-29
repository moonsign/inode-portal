import Foundation

/// Encoding helpers matching the H3C iNode 7.30 (E0660) Mac client.
///
/// These are protocol obfuscation constants, not secrets: the Portal protocol
/// protects packets with an unkeyed MD5 and "encrypts" passwords with a fixed
/// TEA key. The traffic is not confidential against a network observer.
public enum PortalCrypto {
    public static let teaKey: [UInt32] = [0x35469812, 0x83479025, 0x23192486, 0x36615829]
    public static let teaRounds = 16
    public static let mixKey = Array("Oly5D62FaE94W7".utf8)
    public static let clientVersion = "V7.30-0660"

    public enum PasswordEncodingError: Error, CustomStringConvertible {
        case unsupportedFlag(UInt8)
        case tooLong(max: Int)

        public var description: String {
            switch self {
            case .unsupportedFlag(let flag): return "Server requested unsupported Portal password encoding flag \(flag)."
            case .tooLong(let max): return "Password (plus optional RSA key) is longer than the \(max)-byte Portal field."
            }
        }
    }

    /// 32-bit arithmetic right shift.
    @inline(__always)
    static func sar(_ value: UInt32, _ amount: UInt32) -> UInt32 {
        UInt32(bitPattern: Int32(bitPattern: value) >> Int32(amount))
    }

    /// TEA encryption of one or more 8-byte blocks, matching the original
    /// `TeaCipher` routine (same in E0584 and E0660). Operates in place over 32-bit
    /// little-endian words.
    public static func teaEncrypt(_ input: [UInt8], key: [UInt32] = teaKey, rounds: Int = teaRounds) -> [UInt8] {
        precondition(input.count % 8 == 0)
        precondition(key.count == 4)
        var out = input
        var block = 0
        while block < out.count {
            var a = UInt32(out[block]) | UInt32(out[block + 1]) << 8 | UInt32(out[block + 2]) << 16 | UInt32(out[block + 3]) << 24
            var b = UInt32(out[block + 4]) | UInt32(out[block + 5]) << 8 | UInt32(out[block + 6]) << 16 | UInt32(out[block + 7]) << 24
            var sum: UInt32 = 0
            for _ in 0..<rounds {
                let mixB = (b << 4) ^ sar(b, 5)
                a = a &+ (mixB &+ (sum ^ b) &+ key[Int(sum & 3)])
                sum = sum &+ 0x9e37_79b9
                let mixA = (a << 4) ^ sar(a, 5)
                b = b &+ (mixA &+ (sum ^ a) &+ key[Int((sum >> 11) & 3)])
            }
            out[block] = UInt8(truncatingIfNeeded: a)
            out[block + 1] = UInt8(truncatingIfNeeded: a >> 8)
            out[block + 2] = UInt8(truncatingIfNeeded: a >> 16)
            out[block + 3] = UInt8(truncatingIfNeeded: a >> 24)
            out[block + 4] = UInt8(truncatingIfNeeded: b)
            out[block + 5] = UInt8(truncatingIfNeeded: b >> 8)
            out[block + 6] = UInt8(truncatingIfNeeded: b >> 16)
            out[block + 7] = UInt8(truncatingIfNeeded: b >> 24)
            block += 8
        }
        return out
    }

    /// Encode the password attribute (type 102) for the latest E0660 client.
    ///
    /// Normal logins (no optional RSA key in the saved profile) zero-pad the
    /// raw UTF-8 password to 32 bytes and TEA-encrypt those 32 bytes whenever
    /// the server requested password encoding. Unlike the old E0584 build,
    /// E0660 does not put a 0xA1/length prefix in front of the password.
    /// A non-empty RSA-key profile keeps the legacy prefixed structure.
    public static func encodePassword(_ password: String,
                                      rsaKey: Data = Data(),
                                      encryptionFlag: UInt8) throws -> Data {
        guard encryptionFlag == 0 || encryptionFlag == 1 else {
            throw PasswordEncodingError.unsupportedFlag(encryptionFlag)
        }
        let passwordBytes = Array(password.utf8)
        let rsaBytes = Array(rsaKey)
        if rsaBytes.isEmpty {
            guard passwordBytes.count <= 32 else {
                throw PasswordEncodingError.tooLong(max: 32)
            }
            if encryptionFlag == 0 {
                return Data(passwordBytes)
            }
            var buffer = [UInt8](repeating: 0, count: 32)
            buffer.replaceSubrange(0..<passwordBytes.count, with: passwordBytes)
            return Data(teaEncrypt(buffer))
        }
        let maxPayload = 32 - 2 - rsaBytes.count
        guard passwordBytes.count <= maxPayload else {
            throw PasswordEncodingError.tooLong(max: max(0, maxPayload))
        }
        var buffer = [UInt8](repeating: 0, count: 32)
        buffer[0] = 0xA1
        buffer[1] = UInt8(truncatingIfNeeded: rsaBytes.count)
        buffer.replaceSubrange(2..<(2 + rsaBytes.count), with: rsaBytes)
        buffer.replaceSubrange((2 + rsaBytes.count)..<(2 + rsaBytes.count + passwordBytes.count), with: passwordBytes)
        if encryptionFlag == 0 {
            return Data(buffer.prefix(2 + rsaBytes.count + passwordBytes.count))
        }
        return Data(teaEncrypt(buffer))
    }

    /// XOR a buffer with a repeated key forwards and backwards. This mirrors
    /// `EOR_WithMix` in the original utility library.
    public static func mix(_ buffer: inout [UInt8], key: [UInt8]) {
        guard !key.isEmpty, !buffer.isEmpty else { return }
        let n = buffer.count
        for i in 0..<n {
            buffer[i] ^= key[i % key.count] ^ key[(n - 1 - i) % key.count]
        }
    }

    /// Apply the E0660 version mixing transform: a 16-byte zero-padded text
    /// buffer is XOR-mixed with the hex form of a 4-byte seed, the seed is
    /// appended, and the 20 bytes are mixed with the fixed version key.
    public static func mixedVersion(text: String, seed: [UInt8]) -> [UInt8] {
        precondition(seed.count == 4)
        var out = [UInt8](repeating: 0, count: 20)
        let textBytes = Array(text.utf8)
        let count = min(textBytes.count, 16)
        out.replaceSubrange(0..<count, with: textBytes.prefix(count))
        let hexKey = Array(seed.map { String(format: "%02x", $0) }.joined().utf8)
        var textBlock = Array(out[0..<16])
        mix(&textBlock, key: hexKey)
        out.replaceSubrange(0..<16, with: textBlock)
        out.replaceSubrange(16..<20, with: seed)
        mix(&out, key: mixKey)
        return out
    }

    /// Generate the 20-byte mixed client version embedded in login requests.
    /// Matches the E0660 English-locale output: "EN1" + "V7.30-0660",
    /// mixed with a random 4-byte seed, then mixed with the fixed key.
    public static func versionBytes(seed: [UInt8]? = nil) -> [UInt8] {
        if let supplied = seed {
            precondition(supplied.count == 4, "versionBytes seed must be exactly 4 bytes")
            return mixedVersion(text: "EN1\(clientVersion)", seed: supplied)
        }
        var rng = SystemRandomNumberGenerator()
        while true {
            let seedBytes = (0..<4).map { _ in UInt8.random(in: 0...255, using: &rng) }
            let out = mixedVersion(text: "EN1\(clientVersion)", seed: seedBytes)
            if !out.contains(0) { return out }
        }
    }

    /// Nested attribute 33: TLV 1 = base64(mixed version), TLV 255 = MAC.
    public static func clientInfo(mac: String?, versionSeed: [UInt8]? = nil) -> Data {
        let encoded = Data(versionBytes(seed: versionSeed)).base64EncodedString()
        let encodedBytes = Array(encoded.utf8)
        var out: [UInt8] = [1, UInt8(truncatingIfNeeded: encodedBytes.count + 2)]
        out.append(contentsOf: encodedBytes)
        if let mac {
            let macBytes = Array(mac.utf8)
            out.append(255)
            out.append(UInt8(truncatingIfNeeded: macBytes.count + 2))
            out.append(contentsOf: macBytes)
        }
        return Data(out)
    }

    /// Attribute 101 value: optional 30-byte space-padded version field
    /// preceded by bytes 06 07, followed by the user name (GBK for non-ASCII).
    public static func usernameWithVersion(_ username: String, versionSeed: [UInt8]? = nil) -> Data {
        let encoded = Array(Data(versionBytes(seed: versionSeed)).base64EncodedString().utf8)
        var field = [UInt8](repeating: 0x20, count: 30)
        let n = min(encoded.count, field.count)
        field.replaceSubrange(0..<n, with: encoded.prefix(n))
        var out: [UInt8] = [0x06, 0x07]
        out.append(contentsOf: field)
        out.append(contentsOf: PortalText.encodeUsername(username))
        return Data(out)
    }
}
