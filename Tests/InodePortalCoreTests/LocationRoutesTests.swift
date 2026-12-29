import XCTest
@testable import InodePortalCore

private extension LocationRouteConfig {
    /// Synthetic configuration using reserved documentation/benchmark ranges.
    static let exampleConfig: LocationRouteConfig = {
        let sharedRoutes = [
            "198.51.100.0/24",
            "203.0.113.0/24",
        ]
        return LocationRouteConfig(version: 1, locations: [
            LocationRouteProfile(id: "lab-a", match: ["192.0.2.*"],
                                 gateway: "192.0.2.254", routes: sharedRoutes),
            LocationRouteProfile(id: "lab-b", match: ["203.0.113.*"],
                                 gateway: "203.0.113.254", routes: sharedRoutes),
            LocationRouteProfile(id: "template", match: ["198.18.*"],
                                 gateway: "198.18.{third}.254", routes: ["198.18.0.0/16"]),
        ])
    }()
}

final class LocationRoutesTests: XCTestCase {
    func testExampleConfigValidates() throws {
        let normalized = try LocationRouteConfig.exampleConfig.validated()
        XCTAssertEqual(normalized.version, 1)
        XCTAssertEqual(normalized.locations.map(\.id), ["lab-a", "lab-b", "template"])
        XCTAssertEqual(normalized.locations[0].gateway, "192.0.2.254")
        XCTAssertEqual(normalized.locations[1].gateway, "203.0.113.254")
        XCTAssertEqual(normalized.locations[1].match, ["203.0.113.*"])
        XCTAssertEqual(normalized.locations[2].gateway, "198.18.{third}.254")
        XCTAssertEqual(normalized.locations[0].routes,
                       ["198.51.100.0/24", "203.0.113.0/24"])
    }

    func testJSONRoundTripAndRouteShorthandNormalization() throws {
        let json = """
        {
          "version": 1,
          "locations": [
            {
              "id": "lab-a",
              "match": ["192.0.2.*"],
              "gateway": "192.0.2.254",
              "routes": ["198.51.100/24", "203.0.113/24"]
            },
            {
              "id": "template",
              "match": ["198.18.*"],
              "gateway": "198.18.{third}.254",
              "routes": ["198.18/16"]
            }
          ]
        }
        """
        let config = try LocationRouteConfig.decode(from: Data(json.utf8))
        XCTAssertEqual(config.locations[0].routes,
                       ["198.51.100.0/24", "203.0.113.0/24"])
        let encoded = try config.encodedJSON()
        let redecoded = try LocationRouteConfig.decode(from: encoded)
        XCTAssertEqual(config, redecoded)
        let text = String(decoding: encoded, as: UTF8.self)
        XCTAssertTrue(text.contains("\"locations\""))
        XCTAssertTrue(text.contains("198.18.0.0/16"))
    }

    func testInvalidConfigsAreRejected() {
        XCTAssertThrowsError(try LocationRouteConfig(version: 2, locations: []).validated())
        XCTAssertNoThrow(try LocationRouteConfig(locations: []).validated())
        let duplicate = LocationRouteProfile(id: "lab-a", match: ["192.0.2.*"],
                                             gateway: "192.0.2.254", routes: ["198.51.100.0/24"])
        XCTAssertThrowsError(try LocationRouteConfig(locations: [duplicate, duplicate]).validated())
        let badRoute = LocationRouteProfile(id: "lab-a", match: ["192.0.2.*"],
                                            gateway: "192.0.2.254", routes: ["default"])
        XCTAssertThrowsError(try LocationRouteConfig(locations: [badRoute]).validated())
        for globalRoute in ["0.0.0.0/0", "0.0.0.0/1", "128.0.0.0/1", "192.0.2.0/1"] {
            let profile = LocationRouteProfile(id: "lab-a", match: ["192.0.2.*"],
                                               gateway: "192.0.2.254", routes: [globalRoute])
            XCTAssertThrowsError(try LocationRouteConfig(locations: [profile]).validated(), globalRoute)
        }
        let unvalidatedSplit = LocationRouteConfig(locations: [
            LocationRouteProfile(id: "lab-a", match: ["192.0.2.*"],
                                 gateway: "192.0.2.254",
                                 routes: ["0.0.0.0/1", "128.0.0.0/1", "198.51.100.0/24"])
        ])
        let splitPlan = LocationRoutePlanner.plan(
            config: unvalidatedSplit,
            localAddresses: [LocalIPv4Address(interfaceName: "en0", address: "192.0.2.42")]
        )
        XCTAssertEqual(splitPlan.routes.map(\.destination), ["198.51.100.0/24"])
        let badGateway = LocationRouteProfile(id: "lab-a", match: ["192.0.2.*"],
                                              gateway: "not-an-ip", routes: ["198.51.100.0/24"])
        XCTAssertThrowsError(try LocationRouteConfig(locations: [badGateway]).validated())
        let badPattern = LocationRouteProfile(id: "lab-a", match: ["192.0.2[01]"],
                                              gateway: "192.0.2.254", routes: ["198.51.100.0/24"])
        XCTAssertThrowsError(try LocationRouteConfig(locations: [badPattern]).validated())
        for malformed in ["192..0.*", ".192.*", "999.0.*", "1.2.3.4.5*", "192.0.2.1.*", "192.00.2.*", "192.0.2"] {
            let profile = LocationRouteProfile(id: "lab-a", match: [malformed],
                                               gateway: "192.0.2.254", routes: ["198.51.100.0/24"])
            XCTAssertThrowsError(try LocationRouteConfig(locations: [profile]).validated(), malformed)
        }
        for valid in ["192.0.2.*", "198.18.*", "192.0.2*", "192.0.2.42"] {
            let profile = LocationRouteProfile(id: "lab-a", match: [valid],
                                               gateway: "192.0.2.254", routes: ["198.51.100.0/24"])
            XCTAssertNoThrow(try LocationRouteConfig(locations: [profile]).validated(), valid)
        }
    }

    func testDetectsLocationsAndDerivesGateway() {
        let addresses = [
            LocalIPv4Address(interfaceName: "en0", address: "192.0.2.42"),
            LocalIPv4Address(interfaceName: "utun4", address: "198.18.5.42"),
            LocalIPv4Address(interfaceName: "lo0", address: "127.0.0.1"),
        ]
        let plan = LocationRoutePlanner.plan(config: .exampleConfig, localAddresses: addresses)
        XCTAssertEqual(plan.matchedProfileIDs, ["lab-a", "template"])
        XCTAssertEqual(plan.matches.map(\.gateway), ["192.0.2.254", "198.18.5.254"])
        XCTAssertEqual(plan.routes.map(\.destination),
                       ["198.51.100.0/24", "203.0.113.0/24", "198.18.0.0/16"])
        for route in plan.routes {
            XCTAssertFalse(route.isOverridden)
            XCTAssertEqual(route.appliedByProfileIDs.count, 1)
        }
    }

    func testDetectsLabAWithGateway() {
        let plan = LocationRoutePlanner.plan(
            config: .exampleConfig,
            localAddresses: [LocalIPv4Address(interfaceName: "en5", address: "192.0.2.77")]
        )
        XCTAssertEqual(plan.matchedProfileIDs, ["lab-a"])
        XCTAssertEqual(plan.matches.first?.gateway, "192.0.2.254")
        XCTAssertEqual(plan.routes.count, 2)
    }

    func testLaterMatchedLocationOverridesEarlierForSameDestination() {
        let addresses = [
            LocalIPv4Address(interfaceName: "en0", address: "192.0.2.5"),
            LocalIPv4Address(interfaceName: "en1", address: "203.0.113.6"),
        ]
        let plan = LocationRoutePlanner.plan(config: .exampleConfig, localAddresses: addresses)
        XCTAssertEqual(plan.matchedProfileIDs, ["lab-a", "lab-b"])
        let first = plan.routes[0]
        XCTAssertEqual(first.destination, "198.51.100.0/24")
        XCTAssertEqual(first.gateway, "203.0.113.254")
        XCTAssertEqual(first.winningProfileID, "lab-b")
        XCTAssertEqual(first.appliedByProfileIDs, ["lab-a", "lab-b"])
        XCTAssertTrue(first.isOverridden)
    }

    func testSatisfiedByKernelRoutesWithShorthandDestinations() {
        let addresses = [LocalIPv4Address(interfaceName: "en0", address: "192.0.2.42")]
        let plan = LocationRoutePlanner.plan(config: .exampleConfig, localAddresses: addresses)
        let table = """
        Routing tables

        Internet:
        Destination        Gateway            Flags               Netif Expire
        198.51.100/24      192.0.2.254        UGSc                en0
        203.0.113/24       192.0.2.254        UGSc                en0
        """
        let snapshot = RouteTableParser.parse(netstatOutput: table)
        XCTAssertTrue(plan.isSatisfied(by: snapshot))
        let wrongGateway = table.replacingOccurrences(of: "203.0.113/24       192.0.2.254",
                                                      with: "203.0.113/24       192.0.2.1")
        XCTAssertFalse(plan.isSatisfied(by: RouteTableParser.parse(netstatOutput: wrongGateway)))
    }

    func testClassfulNetstatShorthandMatchesTemplateRoute() {
        XCTAssertEqual(LocationIPv4Network.normalize("198.18"), "198.18.0.0/16")
        XCTAssertEqual(LocationIPv4Network.normalize("192"), "192.0.0.0/8")
        XCTAssertEqual(LocationIPv4Network.normalize("192.0.2.42"), "192.0.2.42/32")

        let plan = LocationRoutePlanner.plan(
            config: .exampleConfig,
            localAddresses: [LocalIPv4Address(interfaceName: "en0", address: "198.18.5.42")]
        )
        let table = """
        Routing tables

        Internet:
        Destination        Gateway            Flags               Netif Expire
        default            link#24            UCSg                utun4
        198.18             198.18.5.254       UGSc                  en0
        198.18.5/24        link#14            UCS                   en0      !
        """
        let snapshot = RouteTableParser.parse(netstatOutput: table)
        XCTAssertTrue(plan.isSatisfied(by: snapshot))
    }
}
