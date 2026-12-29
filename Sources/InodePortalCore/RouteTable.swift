import Foundation

public struct EffectiveDefaultRoute: Equatable, Sendable {
    public let interface: String?
    public let gateway: String?

    public init(interface: String?, gateway: String?) {
        self.interface = interface
        self.gateway = gateway
    }
}

public struct RouteEntry: Identifiable, Equatable, Sendable {
    public let id: String
    public let destination: String
    public let gateway: String
    public let flags: String
    public let interface: String
    public let expire: String?

    public init(id: String,
                destination: String,
                gateway: String,
                flags: String,
                interface: String,
                expire: String?) {
        self.id = id
        self.destination = destination
        self.gateway = gateway
        self.flags = flags
        self.interface = interface
        self.expire = expire
    }

    public var isDefault: Bool {
        destination.lowercased() == "default"
    }

    public var isHostRoute: Bool {
        flags.contains("H")
    }

    public var isInterfaceScoped: Bool {
        flags.contains("I")
    }

    public var hasNumericGateway: Bool {
        NetworkInfo.parseIPv4(gateway) != nil
    }
}

public struct RouteTableSnapshot: Equatable, Sendable {
    public let routes: [RouteEntry]
    public let effectiveDefault: EffectiveDefaultRoute?
    public let readAt: Date

    public init(routes: [RouteEntry],
                effectiveDefault: EffectiveDefaultRoute?,
                readAt: Date) {
        self.routes = routes
        self.effectiveDefault = effectiveDefault
        self.readAt = readAt
    }

    public var defaultRoutes: [RouteEntry] {
        routes.filter(\.isDefault)
    }

    public var hasMultipleDefaultRoutes: Bool {
        defaultRoutes.count > 1
    }

    public var interfaces: [String] {
        Array(Set(routes.map(\.interface))).sorted()
    }

    /// Whether this row is the default route currently chosen by the kernel.
    public func isEffectiveDefault(_ route: RouteEntry) -> Bool {
        guard route.isDefault, let effective = effectiveDefault else { return false }
        guard effective.interface == route.interface else { return false }
        if let gateway = effective.gateway {
            return gateway == route.gateway
        }
        return true
    }
}

public enum RouteTableParser {
    /// Parse macOS `netstat -rn -f inet` output. Rows are returned in display
    /// order with all default routes first, followed by the remaining routes.
    public static func parse(netstatOutput: String,
                             effectiveDefaultOutput: String = "",
                             readAt: Date = Date()) -> RouteTableSnapshot {
        var routes: [RouteEntry] = []
        var duplicates: [String: Int] = [:]
        var inIPv4Section = false

        for rawLine in netstatOutput.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line == "Internet:" {
                inIPv4Section = true
                continue
            }
            if line.hasPrefix("Internet6:") {
                inIPv4Section = false
                continue
            }
            guard inIPv4Section, !line.isEmpty, !line.hasPrefix("Destination") else { continue }

            let fields = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard fields.count >= 4 else { continue }
            let destination = fields[0]
            let gateway = fields[1]
            let flags = fields[2]
            let interface = fields[3]
            let expire = fields.count >= 5 ? fields[4] : nil
            let baseID = "\(destination)|\(gateway)|\(flags)|\(interface)"
            let occurrence = duplicates[baseID, default: 0] + 1
            duplicates[baseID] = occurrence
            let id = occurrence == 1 ? baseID : "\(baseID)#\(occurrence)"
            routes.append(RouteEntry(id: id,
                                     destination: destination,
                                     gateway: gateway,
                                     flags: flags,
                                     interface: interface,
                                     expire: expire))
        }

        let defaultRoutes = routes.filter(\.isDefault)
        let otherRoutes = routes.filter { !$0.isDefault }
        return RouteTableSnapshot(routes: defaultRoutes + otherRoutes,
                                  effectiveDefault: parseEffectiveDefault(effectiveDefaultOutput),
                                  readAt: readAt)
    }

    private static func parseEffectiveDefault(_ output: String) -> EffectiveDefaultRoute? {
        var interface: String?
        var gateway: String?
        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if key == "interface", !value.isEmpty { interface = value }
            if key == "gateway", !value.isEmpty { gateway = value }
        }
        guard interface != nil || gateway != nil else { return nil }
        return EffectiveDefaultRoute(interface: interface, gateway: gateway)
    }
}

public enum RouteTableValidationError: Error, Equatable, Sendable {
    case invalidDestination
    case invalidGateway
    case invalidInterface
    case unsupportedDeleteRoute
}

public enum RouteCommandBuilder {
    /// Normalize an IPv4 CIDR (or `default`) and clear host bits.
    public static func normalizedDestination(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw RouteTableValidationError.invalidDestination }
        if trimmed.lowercased() == "default" { return "default" }

        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 2 else {
            throw RouteTableValidationError.invalidDestination
        }
        var prefix = 32
        if parts.count == 2 {
            let prefixText = String(parts[1])
            guard !prefixText.isEmpty,
                  prefixText.allSatisfy({ $0 >= "0" && $0 <= "9" }),
                  let parsed = Int(prefixText),
                  (0...32).contains(parsed) else {
                throw RouteTableValidationError.invalidDestination
            }
            prefix = parsed
        }
        guard let octets = NetworkInfo.parseIPv4(String(parts[0])) else {
            throw RouteTableValidationError.invalidDestination
        }
        let address = (UInt32(octets[0]) << 24)
            | (UInt32(octets[1]) << 16)
            | (UInt32(octets[2]) << 8)
            | UInt32(octets[3])
        let mask: UInt32 = prefix == 0 ? 0 : UInt32.max << (32 - UInt32(prefix))
        let network = address & mask
        if prefix == 0 { return "default" }
        let formatted = "\((network >> 24) & 0xff).\((network >> 16) & 0xff).\((network >> 8) & 0xff).\(network & 0xff)"
        return "\(formatted)/\(prefix)"
    }

    public static func validatedGateway(_ raw: String) throws -> String {
        let gateway = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard NetworkInfo.parseIPv4(gateway) != nil,
              gateway != "0.0.0.0",
              gateway != "255.255.255.255" else {
            throw RouteTableValidationError.invalidGateway
        }
        return gateway
    }

    public static func validatedInterface(_ raw: String) throws -> String {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-")
        guard !name.isEmpty,
              name.count <= 32,
              name.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            throw RouteTableValidationError.invalidInterface
        }
        return name
    }

    /// Arguments for `/sbin/route`, excluding the executable itself.
    public static func addArguments(destination: String,
                                    gateway: String,
                                    interfaceScope: String? = nil) throws -> [String] {
        let normalized = try normalizedDestination(destination)
        let nextHop = try validatedGateway(gateway)
        let isHost = normalized.hasSuffix("/32")
        let target = isHost ? String(normalized.dropLast(3)) : normalized
        var arguments = ["-n", "add", isHost ? "-host" : "-net"]
        if let interfaceScope, !interfaceScope.isEmpty {
            arguments += ["-ifscope", try validatedInterface(interfaceScope)]
        }
        arguments += [target, nextHop]
        return arguments
    }

    public static func canDelete(_ route: RouteEntry) -> Bool {
        route.hasNumericGateway && !route.interface.isEmpty
    }

    /// Delete only routes with an explicit IPv4 next hop. Interface/link-level
    /// routes are automatically maintained and remain read-only in the tool.
    public static func deleteArguments(for route: RouteEntry) throws -> [String] {
        guard route.hasNumericGateway else {
            throw RouteTableValidationError.unsupportedDeleteRoute
        }
        guard !route.interface.isEmpty else {
            throw RouteTableValidationError.invalidInterface
        }
        let interface = try validatedInterface(route.interface)
        let destination = try validatedDeleteDestination(route.destination)
        var arguments = ["-n", "delete", route.isHostRoute ? "-host" : "-net"]
        if route.isInterfaceScoped {
            arguments += ["-ifscope", interface]
        }
        arguments += [destination, route.gateway]
        return arguments
    }

    private static func validatedDeleteDestination(_ raw: String) throws -> String {
        if raw.lowercased() == "default" { return "default" }
        guard !raw.isEmpty,
              raw.allSatisfy({ ($0 >= "0" && $0 <= "9") || $0 == "." || $0 == "/" }) else {
            throw RouteTableValidationError.invalidDestination
        }
        return raw
    }
}
