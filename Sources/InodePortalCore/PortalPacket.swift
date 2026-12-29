import Foundation
import CryptoKit

/// A single type-length-value attribute inside a Portal v2 packet.
public struct PortalAttribute: Equatable, Sendable {
    public let type: UInt8
    public let value: Data

    public init(type: UInt8, value: Data) {
        self.type = type
        self.value = value
    }
}

/// Decoded H3C iNode Portal v2 packet.
public struct PortalPacket: Equatable, Sendable {
    public let kind: UInt8
    public let authType: UInt8
    public let serial: UInt16
    public let error: UInt8
    public let attributes: [PortalAttribute]

    public init(kind: UInt8, authType: UInt8, serial: UInt16, error: UInt8, attributes: [PortalAttribute]) {
        self.kind = kind
        self.authType = authType
        self.serial = serial
        self.error = error
        self.attributes = attributes
    }

    public func value(_ type: UInt8) -> Data? {
        attributes.first(where: { $0.type == type })?.value
    }

    public func byte(_ type: UInt8) -> UInt8? {
        value(type)?.first
    }

    public func uint16(_ type: UInt8) -> UInt16? {
        guard let data = value(type), data.count >= 2 else { return nil }
        let bytes = [UInt8](data.prefix(2))
        return UInt16(bytes[0]) << 8 | UInt16(bytes[1])
    }

    public func uint32(_ type: UInt8) -> UInt32? {
        guard let data = value(type), data.count >= 4 else { return nil }
        let b = [UInt8](data.prefix(4))
        return UInt32(b[0]) << 24 | UInt32(b[1]) << 16 | UInt32(b[2]) << 8 | UInt32(b[3])
    }

    public func uint64(_ type: UInt8) -> UInt64? {
        guard let data = value(type), data.count == 8 else { return nil }
        var result: UInt64 = 0
        for byte in data { result = result << 8 | UInt64(byte) }
        return result
    }
}

public enum PortalPacketError: Error, Equatable, CustomStringConvertible {
    case tooShort
    case unsupportedVersion(UInt8)
    case tooManyAttributes
    case attributeTooLong
    case packetTooLarge
    case invalidIntegrity
    case attributeCountMismatch
    case truncatedAttribute
    case invalidAttributeLength(Int)
    case trailingBytes(Int)

    public var description: String {
        switch self {
        case .tooShort: return "Portal packet is shorter than the 32-byte header."
        case .unsupportedVersion(let v): return "Unsupported Portal packet version \(v)."
        case .tooManyAttributes: return "Portal packet has more than 64 attributes."
        case .attributeTooLong: return "Portal attribute value is longer than 253 bytes."
        case .packetTooLarge: return "Portal packet is larger than 4096 bytes."
        case .invalidIntegrity: return "Portal packet MD5 integrity check failed."
        case .attributeCountMismatch: return "Portal attribute count does not match the packet body."
        case .truncatedAttribute: return "Portal attribute is truncated."
        case .invalidAttributeLength(let n): return "Portal attribute has invalid length \(n)."
        case .trailingBytes(let n): return "Portal packet has \(n) trailing bytes."
        }
    }
}

public enum PortalPacketCodec {
    /// Compatibility key used by the iNode 7.30 client for packet integrity.
    public static let defaultKey = Data("hello".utf8)
    public static let headerSize = 32

    /// Encode a request. Header bytes 0..15 carry metadata, 16..31 carry
    /// MD5(zeroed_header_and_attrs || key).
    public static func encode(kind: UInt8,
                              authType: UInt8 = 0,
                              serial: UInt16,
                              ip: [UInt8],
                              attributes: [PortalAttribute],
                              error: UInt8 = 0,
                              key: Data = defaultKey) throws -> Data {
        guard attributes.count <= 64 else { throw PortalPacketError.tooManyAttributes }
        guard key.count <= 128 else { throw PortalPacketError.attributeTooLong }
        guard ip.count == 4 else { throw PortalPacketError.tooShort }

        var out = [UInt8](repeating: 0, count: headerSize)
        out[0] = 2
        out[1] = kind
        out[2] = authType
        out[4] = UInt8(truncatingIfNeeded: serial >> 8)
        out[5] = UInt8(truncatingIfNeeded: serial)
        out[8..<12] = ip[0..<4]
        out[14] = error
        out[15] = UInt8(attributes.count)

        for attribute in attributes {
            guard attribute.value.count <= 253 else { throw PortalPacketError.attributeTooLong }
            out.append(attribute.type)
            out.append(UInt8(attribute.value.count + 2))
            out.append(contentsOf: attribute.value)
        }
        guard out.count <= 4096 else { throw PortalPacketError.packetTooLarge }

        var stamped = out
        stamped.append(contentsOf: key)
        let digest = Array(Insecure.MD5.hash(data: Data(stamped)))
        out.replaceSubrange(16..<32, with: digest)
        return Data(out)
    }

    public static func decode(_ data: Data, key: Data = defaultKey) throws -> PortalPacket {
        let bytes = [UInt8](data)
        guard bytes.count >= headerSize else { throw PortalPacketError.tooShort }
        guard bytes.count <= 4096 else { throw PortalPacketError.packetTooLarge }
        guard bytes[0] == 2 else { throw PortalPacketError.unsupportedVersion(bytes[0]) }

        var check = bytes
        for i in 16..<32 { check[i] = 0 }
        check.append(contentsOf: key)
        let digest = [UInt8](Insecure.MD5.hash(data: Data(check)))
        guard digest == Array(bytes[16..<32]) else { throw PortalPacketError.invalidIntegrity }

        let count = Int(bytes[15])
        guard count <= 64 else { throw PortalPacketError.tooManyAttributes }
        var offset = headerSize
        var attributes: [PortalAttribute] = []
        attributes.reserveCapacity(count)
        for _ in 0..<count {
            guard offset + 2 <= bytes.count else { throw PortalPacketError.truncatedAttribute }
            let type = bytes[offset]
            let length = Int(bytes[offset + 1])
            guard length >= 2 else { throw PortalPacketError.invalidAttributeLength(length) }
            guard offset + length <= bytes.count else { throw PortalPacketError.truncatedAttribute }
            attributes.append(PortalAttribute(type: type, value: Data(bytes[(offset + 2)..<(offset + length)])))
            offset += length
        }
        if offset != bytes.count {
            if offset > bytes.count { throw PortalPacketError.truncatedAttribute }
            throw PortalPacketError.trailingBytes(bytes.count - offset)
        }
        let serial = UInt16(bytes[4]) << 8 | UInt16(bytes[5])
        return PortalPacket(kind: bytes[1], authType: bytes[2], serial: serial, error: bytes[14], attributes: attributes)
    }
}
