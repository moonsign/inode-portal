import Foundation
import Darwin

public struct LocalNetworkInfo: Equatable, Sendable {
    public let ip: String
    public let ipBytes: [UInt8]
    public let mac: String?
    public let interfaceName: String?

    public init(ip: String, ipBytes: [UInt8], mac: String?, interfaceName: String?) {
        self.ip = ip
        self.ipBytes = ipBytes
        self.mac = mac
        self.interfaceName = interfaceName
    }
}

public enum NetworkInfoError: Error, CustomStringConvertible {
    case invalidIPv4(String)
    case noRoute(String)
    case noMAC(String)

    public var description: String {
        switch self {
        case .invalidIPv4(let s): return "Not a valid IPv4 address: \(s)"
        case .noRoute(let s): return "No local IPv4 route towards \(s)."
        case .noMAC(let s): return "Could not determine a MAC address for the interface with IP \(s)."
        }
    }
}

public enum NetworkInfo {
    public static func parseIPv4(_ string: String) -> [UInt8]? {
        var addr = in_addr()
        guard inet_pton(AF_INET, string, &addr) == 1 else { return nil }
        return withUnsafeBytes(of: addr.s_addr) { Array($0) }
    }

    public static func formatIPv4(_ bytes: [UInt8]) -> String {
        bytes.map(String.init).joined(separator: ".")
    }

    /// Determine which local IPv4 address (and its interface MAC) the kernel
    /// would use to reach a Portal server, without sending a packet.
    public static func resolve(toward server: String, port: UInt16 = 50200) throws -> LocalNetworkInfo {
        guard let targetBytes = parseIPv4(server) else { throw NetworkInfoError.invalidIPv4(server) }
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw NetworkInfoError.noRoute(server) }
        defer { close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        withUnsafeMutableBytes(of: &addr.sin_addr) { $0.copyBytes(from: targetBytes) }
        let connectResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connectResult == 0 else { throw NetworkInfoError.noRoute(server) }

        var local = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        guard nameResult == 0 else { throw NetworkInfoError.noRoute(server) }
        let bytes = withUnsafeBytes(of: local.sin_addr.s_addr) { Array($0) }
        let ip = formatIPv4(bytes)

        let (mac, interfaceName) = try macAddress(forIPv4: bytes)
        return LocalNetworkInfo(ip: ip, ipBytes: bytes, mac: mac, interfaceName: interfaceName)
    }

    private struct LinkAddress {
        let name: String
        let mac: String
    }

    private static func macAddress(forIPv4 ip: [UInt8]) throws -> (String?, String?) {
        var interfaceName: String?
        var links: [LinkAddress] = []
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return (nil, nil) }
        defer { freeifaddrs(list) }

        var cursor = list
        while let entry = cursor {
            cursor = entry.pointee.ifa_next
            guard let address = entry.pointee.ifa_addr else { continue }
            let family = address.pointee.sa_family
            let name = String(cString: entry.pointee.ifa_name)
            if family == AF_INET {
                let sock = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in.self)
                let bytes = withUnsafeBytes(of: sock.pointee.sin_addr.s_addr) { Array($0) }
                if bytes == ip {
                    interfaceName = name
                }
            } else if family == AF_LINK {
                let link = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_dl.self)
                let nlen = Int(link.pointee.sdl_nlen)
                let alen = Int(link.pointee.sdl_alen)
                if alen >= 6 {
                    let offset = MemoryLayout<sockaddr_dl>.offset(of: \.sdl_data) ?? 8
                    let raw = UnsafeRawPointer(link)
                    let data = raw.advanced(by: offset)
                    let macBytes = (0..<6).map { data.advanced(by: nlen + $0).load(as: UInt8.self) }
                    let mac = macBytes.map { String(format: "%02x", $0) }.joined(separator: ":")
                    links.append(LinkAddress(name: String(cString: entry.pointee.ifa_name), mac: mac))
                }
            }
        }
        if let interfaceName, let match = links.first(where: { $0.name == interfaceName }) {
            if match.mac != "02:00:00:00:00:00" {
                return (match.mac, interfaceName)
            }
            if let fallback = macFromIfconfig(interfaceName) {
                return (fallback, interfaceName)
            }
            return (match.mac, interfaceName)
        }
        return (nil, interfaceName)
    }

    /// Some restricted environments return the synthetic link address
    /// 02:00:00:00:00:00 from getifaddrs. Fall back to ifconfig in that case
    /// so the server's optional MAC binding still sees the real interface.
    private static func macFromIfconfig(_ interfaceName: String) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/sbin/ifconfig")
        process.arguments = [interfaceName]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard let output = String(data: data, encoding: .utf8) else { return nil }
            for line in output.split(separator: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard trimmed.hasPrefix("ether ") else { continue }
                let fields = trimmed.split(separator: " ")
                if fields.count >= 2 { return String(fields[1]).lowercased() }
            }
        } catch {
            return nil
        }
        return nil
    }
}
