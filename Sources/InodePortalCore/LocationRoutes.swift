import Foundation
import Darwin

/// A local IPv4 address discovered on a network interface.
public struct LocalIPv4Address: Equatable, Sendable {
    public let interfaceName: String
    public let address: String

    public init(interfaceName: String, address: String) {
        self.interfaceName = interfaceName
        self.address = address
    }
}

/// One auto-route location rule.
///
/// JSON example:
/// ```json
/// {
///   "id": "lab-a",
///   "match": ["192.0.2.*"],
///   "gateway": "192.0.2.254",
///   "routes": ["198.51.100.0/24"]
/// }
/// ```
public struct LocationRouteProfile: Codable, Equatable, Sendable {
    public let id: String
    public let match: [String]
    public let gateway: String
    public let routes: [String]

    public init(id: String, match: [String], gateway: String, routes: [String]) {
        self.id = id
        self.match = match
        self.gateway = gateway
        self.routes = routes
    }
}

public struct LocationRouteConfig: Codable, Equatable, Sendable {
    public static let currentVersion = 1

    public let version: Int
    public let locations: [LocationRouteProfile]

    public init(version: Int = LocationRouteConfig.currentVersion,
                locations: [LocationRouteProfile]) {
        self.version = version
        self.locations = locations
    }

    /// The app ships with no route locations; users add them with Edit… or
    /// import their own JSON config.
    public static let empty = LocationRouteConfig(version: currentVersion, locations: [])

    public static func decode(from data: Data) throws -> LocationRouteConfig {
        let decoded = try JSONDecoder().decode(LocationRouteConfig.self, from: data)
        return try decoded.validated()
    }

    public func validated() throws -> LocationRouteConfig {
        guard version == Self.currentVersion else {
            throw LocationRouteConfigError.unsupportedVersion(version)
        }
        var seen = Set<String>()
        var normalizedLocations: [LocationRouteProfile] = []
        for location in locations {
            let id = location.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty else { throw LocationRouteConfigError.emptyLocationID }
            guard seen.insert(id).inserted else {
                throw LocationRouteConfigError.duplicateLocationID(id)
            }
            guard !location.match.isEmpty else { throw LocationRouteConfigError.emptyMatch(id) }
            var patterns: [String] = []
            for rawPattern in location.match {
                let pattern = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines)
                guard LocationRouteMatcher.isValidPattern(pattern) else {
                    throw LocationRouteConfigError.invalidMatchPattern(location: id, pattern: rawPattern)
                }
                patterns.append(pattern)
            }
            let gateway = location.gateway.trimmingCharacters(in: .whitespacesAndNewlines)
            guard LocationRouteGateway.isValidTemplate(gateway) else {
                throw LocationRouteConfigError.invalidGateway(location: id, gateway: location.gateway)
            }
            guard !location.routes.isEmpty else { throw LocationRouteConfigError.emptyRoutes(id) }
            var normalizedRoutes: [String] = []
            var routeSet = Set<String>()
            for rawRoute in location.routes {
                guard let normalized = LocationIPv4Network.normalize(rawRoute),
                      !LocationIPv4Network.isDefaultOrSplitDefault(normalized) else {
                    throw LocationRouteConfigError.invalidRoute(location: id, route: rawRoute)
                }
                if routeSet.insert(normalized).inserted {
                    normalizedRoutes.append(normalized)
                }
            }
            normalizedLocations.append(LocationRouteProfile(
                id: id,
                match: patterns,
                gateway: gateway,
                routes: normalizedRoutes
            ))
        }
        return LocationRouteConfig(version: version, locations: normalizedLocations)
    }

    public func encodedJSON() throws -> Data {
        let normalized = try validated()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(normalized)
    }
}

public enum LocationRouteConfigError: Error, Equatable, CustomStringConvertible {
    case unsupportedVersion(Int)
    case emptyLocations
    case emptyLocationID
    case duplicateLocationID(String)
    case emptyMatch(String)
    case invalidMatchPattern(location: String, pattern: String)
    case emptyRoutes(String)
    case invalidRoute(location: String, route: String)
    case invalidGateway(location: String, gateway: String)

    public var description: String {
        switch self {
        case .unsupportedVersion(let version):
            return "Unsupported route config version \(version); expected \(LocationRouteConfig.currentVersion)."
        case .emptyLocations:
            return "The route config does not contain any locations."
        case .emptyLocationID:
            return "A location has an empty id."
        case .duplicateLocationID(let id):
            return "The location id \"\(id)\" appears more than once."
        case .emptyMatch(let id):
            return "Location \"\(id)\" has no match patterns."
        case .invalidMatchPattern(let location, let pattern):
            return "Location \"\(location)\" has an invalid match pattern \"\(pattern)\"."
        case .emptyRoutes(let id):
            return "Location \"\(id)\" has no routes."
        case .invalidRoute(let location, let route):
            return "Location \"\(location)\" has an invalid IPv4 route \"\(route)\"."
        case .invalidGateway(let location, let gateway):
            return "Location \"\(location)\" has an invalid gateway \"\(gateway)\"."
        }
    }
}

enum LocationRouteMatcher {
    static func isValidPattern(_ pattern: String) -> Bool {
        guard !pattern.isEmpty else { return false }
        let starCount = pattern.filter { $0 == "*" }.count
        guard starCount <= 1 else { return false }
        let hasWildcard = starCount == 1
        if hasWildcard && !pattern.hasSuffix("*") { return false }
        let body = hasWildcard ? String(pattern.dropLast()) : pattern
        guard !body.isEmpty, !body.hasPrefix("."), !body.contains("..") else { return false }
        let allowed = CharacterSet(charactersIn: "0123456789.")
        guard body.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return false }
        if !hasWildcard {
            return NetworkInfo.parseIPv4(body) != nil
        }
        let endsWithDot = body.hasSuffix(".")
        let trimmed = endsWithDot ? String(body.dropLast()) : body
        let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(parts.count) else { return false }
        if endsWithDot && parts.count >= 4 { return false }
        for (index, part) in parts.enumerated() {
            guard !part.isEmpty, part.count <= 3,
                  let value = Int(part), (0...255).contains(value) else { return false }
            let isPartialTrailing = !endsWithDot && index == parts.count - 1
            if !isPartialTrailing && part.count > 1 && part.first == "0" {
                return false
            }
        }
        return true
    }

    static func matches(_ pattern: String, ip: String) -> Bool {
        guard isValidPattern(pattern) else { return false }
        if pattern.hasSuffix("*") {
            return ip.hasPrefix(String(pattern.dropLast()))
        }
        return ip == pattern
    }
}

enum LocationRouteGateway {
    static let thirdPlaceholder = "{third}"

    static func isValidTemplate(_ gateway: String) -> Bool {
        guard !gateway.isEmpty else { return false }
        let withoutPlaceholder = gateway.replacingOccurrences(of: thirdPlaceholder, with: "")
        guard !withoutPlaceholder.contains("{"), !withoutPlaceholder.contains("}") else { return false }
        let probe = gateway.replacingOccurrences(of: thirdPlaceholder, with: "1")
        return (try? RouteCommandBuilder.validatedGateway(probe)) != nil
    }

    static func resolve(_ template: String, address: String) -> String? {
        var gateway = template
        if template.contains(thirdPlaceholder) {
            let parts = address.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 4 else { return nil }
            let third = String(parts[2])
            guard !third.isEmpty, third.allSatisfy(\.isNumber) else { return nil }
            gateway = template.replacingOccurrences(of: thirdPlaceholder, with: third)
        }
        guard let normalized = try? RouteCommandBuilder.validatedGateway(gateway) else { return nil }
        return normalized
    }
}

/// IPv4 network normalization that also accepts abbreviated CIDR shorthand such
/// as `198.51.100/24` and macOS netstat destinations in the same form.
public enum LocationIPv4Network {
    public static func normalize(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.lowercased() == "default" { return "default" }
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 1 || parts.count == 2 else { return nil }
        let octetTexts = parts[0].split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(octetTexts.count) else { return nil }
        // macOS netstat/route prints classful abbreviations without a prefix:
        // a two-octet value expands with zeroed lower octets to /16, and a
        // one-octet value to /8. With four octets the shorthand is a /32 host
        // route.
        let prefix: Int
        if parts.count == 2 {
            let text = String(parts[1])
            guard !text.isEmpty,
                  text.allSatisfy({ $0 >= "0" && $0 <= "9" }),
                  let parsed = Int(text),
                  (0...32).contains(parsed) else { return nil }
            prefix = parsed
        } else {
            prefix = octetTexts.count * 8
        }
        var octets: [UInt32] = []
        for text in octetTexts {
            guard !text.isEmpty,
                  text.allSatisfy({ $0 >= "0" && $0 <= "9" }) else { return nil }
            // Reject multi-digit leading zeros as route tools generally do.
            if text.count > 1 && text.first == "0" { return nil }
            guard let value = UInt32(text), value <= 255 else { return nil }
            octets.append(value)
        }
        while octets.count < 4 { octets.append(0) }
        let address = (octets[0] << 24) | (octets[1] << 16) | (octets[2] << 8) | octets[3]
        let mask: UInt32 = prefix == 0 ? 0 : UInt32.max << (32 - UInt32(prefix))
        let network = address & mask
        if prefix == 0 { return "default" }
        return "\((network >> 24) & 0xff).\((network >> 16) & 0xff).\((network >> 8) & 0xff).\(network & 0xff)/\(prefix)"
    }

    /// Returns true for destinations that replace or split the system default
    /// route (`default`, `/0`, or `/1` such as `0.0.0.0/1` and `128.0.0.0/1`).
    public static func isDefaultOrSplitDefault(_ normalized: String) -> Bool {
        normalized == "default" || normalized.hasSuffix("/0") || normalized.hasSuffix("/1")
    }
}

/// Local IPv4 addresses currently assigned to non-loopback interfaces.
public enum LocalIPv4Addresses {
    public static func current() -> [LocalIPv4Address] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }

        var seen = Set<String>()
        var result: [LocalIPv4Address] = []
        var cursor = list
        while let entry = cursor {
            cursor = entry.pointee.ifa_next
            guard let address = entry.pointee.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: entry.pointee.ifa_name)
            if name == "lo0" { continue }
            let sock = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in.self)
            let bytes = withUnsafeBytes(of: sock.pointee.sin_addr.s_addr) { Array($0) }
            let ip = NetworkInfo.formatIPv4(bytes)
            if ip.hasPrefix("127.") || ip == "0.0.0.0" { continue }
            let key = "\(name)|\(ip)"
            if seen.insert(key).inserted {
                result.append(LocalIPv4Address(interfaceName: name, address: ip))
            }
        }
        return result.sorted { left, right in
            if left.interfaceName != right.interfaceName {
                return left.interfaceName < right.interfaceName
            }
            return left.address < right.address
        }
    }
}

public struct LocationRouteMatch: Equatable, Sendable {
    public let profileID: String
    public let interfaceName: String
    public let address: String
    public let gateway: String
    public let pattern: String

    public init(profileID: String,
                interfaceName: String,
                address: String,
                gateway: String,
                pattern: String) {
        self.profileID = profileID
        self.interfaceName = interfaceName
        self.address = address
        self.gateway = gateway
        self.pattern = pattern
    }
}

public struct PlannedLocationRoute: Equatable, Sendable {
    public let destination: String
    public let gateway: String
    public let winningProfileID: String
    public let appliedByProfileIDs: [String]

    public init(destination: String,
                gateway: String,
                winningProfileID: String,
                appliedByProfileIDs: [String]) {
        self.destination = destination
        self.gateway = gateway
        self.winningProfileID = winningProfileID
        self.appliedByProfileIDs = appliedByProfileIDs
    }

    /// True when more than one active location targets this destination and
    /// the later location in config order overrides the earlier one.
    public var isOverridden: Bool {
        appliedByProfileIDs.count > 1
    }
}

public struct LocationRoutePlan: Equatable, Sendable {
    public let matches: [LocationRouteMatch]
    public let routes: [PlannedLocationRoute]

    public init(matches: [LocationRouteMatch], routes: [PlannedLocationRoute]) {
        self.matches = matches
        self.routes = routes
    }

    public static let empty = LocationRoutePlan(matches: [], routes: [])

    public var isEmpty: Bool { matches.isEmpty }
    public var matchedProfileIDs: [String] { matches.map(\.profileID) }

    public func isRoutePresent(_ route: PlannedLocationRoute,
                               in snapshot: RouteTableSnapshot) -> Bool {
        snapshot.routes.contains { entry in
            guard !entry.isInterfaceScoped,
                  let destination = LocationIPv4Network.normalize(entry.destination) else {
                return false
            }
            return destination == route.destination && entry.gateway == route.gateway
        }
    }

    public func isSatisfied(by snapshot: RouteTableSnapshot) -> Bool {
        guard !routes.isEmpty else { return false }
        return routes.allSatisfy { isRoutePresent($0, in: snapshot) }
    }
}

public enum LocationRoutePlanner {
    /// Match each configured location against local IPv4 addresses, then build
    /// the effective route table in config order: later matched locations
    /// override earlier ones for the same destination.
    public static func plan(config: LocationRouteConfig,
                            localAddresses: [LocalIPv4Address]) -> LocationRoutePlan {
        var matches: [LocationRouteMatch] = []
        var order: [String] = []
        var effective: [String: (gateway: String, winner: String, sources: [String])] = [:]

        for profile in config.locations {
            guard let local = localAddresses.first(where: { address in
                profile.match.contains { LocationRouteMatcher.matches($0, ip: address.address) }
            }) else { continue }
            guard let pattern = profile.match.first(where: {
                LocationRouteMatcher.matches($0, ip: local.address)
            }) else { continue }
            guard let gateway = LocationRouteGateway.resolve(profile.gateway, address: local.address) else {
                continue
            }
            matches.append(LocationRouteMatch(profileID: profile.id,
                                              interfaceName: local.interfaceName,
                                              address: local.address,
                                              gateway: gateway,
                                              pattern: pattern))
            for rawDestination in profile.routes {
                guard let destination = LocationIPv4Network.normalize(rawDestination),
                      !LocationIPv4Network.isDefaultOrSplitDefault(destination) else { continue }
                if var existing = effective[destination] {
                    existing.gateway = gateway
                    existing.winner = profile.id
                    existing.sources.append(profile.id)
                    effective[destination] = existing
                } else {
                    order.append(destination)
                    effective[destination] = (gateway, profile.id, [profile.id])
                }
            }
        }

        let routes = order.compactMap { destination -> PlannedLocationRoute? in
            guard let entry = effective[destination] else { return nil }
            return PlannedLocationRoute(destination: destination,
                                        gateway: entry.gateway,
                                        winningProfileID: entry.winner,
                                        appliedByProfileIDs: entry.sources)
        }
        return LocationRoutePlan(matches: matches, routes: routes)
    }
}
