import XCTest
@testable import InodePortalCore

final class RouteTableTests: XCTestCase {
    private let netstatSample = """
    Routing tables

    Internet:
    Destination        Gateway            Flags               Netif Expire
    default            link#24            UCSg                utun4
    default            192.0.2.254     UGScIg              en0
    192                192.0.2.254     UGSc                en0
    192.0.2/24      link#14            UCS                 en0      !
    203.0.113.53            link#24            UHW3I               utun4      5
    203.0.113.10       192.0.2.1        UGHS                en0

    Internet6:
    Destination        Gateway            Flags               Netif Expire
    default            fe80::1%en0        UGcIg               en0
    """

    func testParsesIPv4RoutesAndHighlightsMultipleDefaults() {
        let snapshot = RouteTableParser.parse(
            netstatOutput: netstatSample,
            effectiveDefaultOutput: """
               route to: default
            destination: default
               mask: default
            interface: utun4
               flags: <UP,DONE,CLONING,STATIC,GLOBAL>
            """
        )

        XCTAssertEqual(snapshot.routes.count, 6)
        XCTAssertEqual(snapshot.routes[0].destination, "default")
        XCTAssertEqual(snapshot.routes[1].destination, "default")
        XCTAssertEqual(snapshot.defaultRoutes.count, 2)
        XCTAssertTrue(snapshot.hasMultipleDefaultRoutes)
        XCTAssertEqual(snapshot.routes[0].gateway, "link#24")
        XCTAssertEqual(snapshot.routes[1].gateway, "192.0.2.254")
        XCTAssertEqual(snapshot.routes[1].flags, "UGScIg")
        XCTAssertEqual(snapshot.routes[3].expire, "!")
        XCTAssertEqual(snapshot.routes[4].expire, "5")
        XCTAssertEqual(snapshot.interfaces, ["en0", "utun4"])
        XCTAssertEqual(snapshot.effectiveDefault?.interface, "utun4")
        XCTAssertNil(snapshot.effectiveDefault?.gateway)
        XCTAssertTrue(snapshot.isEffectiveDefault(snapshot.routes[0]))
        XCTAssertFalse(snapshot.isEffectiveDefault(snapshot.routes[1]))
        XCTAssertFalse(snapshot.routes.contains(where: { $0.interface == "en0" && $0.gateway == "fe80::1%en0" }))
    }

    func testNumericEffectiveDefaultMatchesGatewayAndFallsBackToPreviousSnapshot() {
        let effective = """
        destination: default
            gateway: 192.0.2.254
          interface: en0
             flags: <UP,GATEWAY,DONE,STATIC>
        """
        let snapshot = RouteTableParser.parse(
            netstatOutput: netstatSample,
            effectiveDefaultOutput: effective
        )
        XCTAssertEqual(snapshot.effectiveDefault?.interface, "en0")
        XCTAssertEqual(snapshot.effectiveDefault?.gateway, "192.0.2.254")
        XCTAssertFalse(snapshot.isEffectiveDefault(snapshot.routes[0]))
        XCTAssertTrue(snapshot.isEffectiveDefault(snapshot.routes[1]))

        let noEffective = RouteTableParser.parse(netstatOutput: netstatSample)
        XCTAssertNil(noEffective.effectiveDefault)
        XCTAssertTrue(noEffective.hasMultipleDefaultRoutes)
        XCTAssertTrue(noEffective.defaultRoutes.allSatisfy { !noEffective.isEffectiveDefault($0) })
    }

    func testDestinationNormalizationAndValidation() throws {
        XCTAssertEqual(try RouteCommandBuilder.normalizedDestination("default"), "default")
        XCTAssertEqual(try RouteCommandBuilder.normalizedDestination(" DEFAULT "), "default")
        XCTAssertEqual(try RouteCommandBuilder.normalizedDestination("0.0.0.0/0"), "default")
        XCTAssertEqual(try RouteCommandBuilder.normalizedDestination("198.51.100.0/24"), "198.51.100.0/24")
        XCTAssertEqual(try RouteCommandBuilder.normalizedDestination("198.51.100.32/24"), "198.51.100.0/24")
        XCTAssertEqual(try RouteCommandBuilder.normalizedDestination("192.0.2.42"), "192.0.2.42/32")

        for invalid in ["", "198.51.100.0/33", "198.51.100.0/-1", "198.51.100.0/x", "999.1.1.1/24",
                        "198.51.100.0/16/1", "198.51.100.0/24 extra", "198"] {
            XCTAssertThrowsError(try RouteCommandBuilder.normalizedDestination(invalid), invalid) { error in
                XCTAssertEqual(error as? RouteTableValidationError, .invalidDestination)
            }
        }
    }

    func testGatewayAndInterfaceValidation() throws {
        XCTAssertEqual(try RouteCommandBuilder.validatedGateway("192.0.2.254"), "192.0.2.254")
        for invalid in ["", "192.0.2.254/32", "route.local", "0.0.0.0", "255.255.255.255", "192.0.2"] {
            XCTAssertThrowsError(try RouteCommandBuilder.validatedGateway(invalid), invalid) { error in
                XCTAssertEqual(error as? RouteTableValidationError, .invalidGateway)
            }
        }
        XCTAssertEqual(try RouteCommandBuilder.validatedInterface("utun4"), "utun4")
        XCTAssertEqual(try RouteCommandBuilder.validatedInterface("en0"), "en0")
        for invalid in ["", "en0; rm -rf /", "en0 --gateway", "a/b", "interface name too long 12345678901234567"] {
            XCTAssertThrowsError(try RouteCommandBuilder.validatedInterface(invalid), invalid) { error in
                XCTAssertEqual(error as? RouteTableValidationError, .invalidInterface)
            }
        }
    }

    func testAddRouteArguments() throws {
        XCTAssertEqual(
            try RouteCommandBuilder.addArguments(destination: "198.51.100.12/24",
                                                 gateway: "192.0.2.254"),
            ["-n", "add", "-net", "198.51.100.0/24", "192.0.2.254"]
        )
        XCTAssertEqual(
            try RouteCommandBuilder.addArguments(destination: "192.0.2.42",
                                                 gateway: "192.0.2.254"),
            ["-n", "add", "-host", "192.0.2.42", "192.0.2.254"]
        )
        XCTAssertEqual(
            try RouteCommandBuilder.addArguments(destination: "default",
                                                 gateway: "192.0.2.254",
                                                 interfaceScope: "en0"),
            ["-n", "add", "-net", "-ifscope", "en0", "default", "192.0.2.254"]
        )
    }

    func testDeleteRouteArgumentsAreSpecificAndRejectLinkRoutes() throws {
        let scopedDefault = RouteEntry(id: "default", destination: "default", gateway: "192.0.2.254",
                                       flags: "UGScIg", interface: "en0", expire: nil)
        XCTAssertTrue(RouteCommandBuilder.canDelete(scopedDefault))
        XCTAssertEqual(
            try RouteCommandBuilder.deleteArguments(for: scopedDefault),
            ["-n", "delete", "-net", "-ifscope", "en0", "default", "192.0.2.254"]
        )

        let hostRoute = RouteEntry(id: "host", destination: "198.51.100.1", gateway: "192.0.2.1",
                                   flags: "UGHS", interface: "en0", expire: nil)
        XCTAssertEqual(
            try RouteCommandBuilder.deleteArguments(for: hostRoute),
            ["-n", "delete", "-host", "198.51.100.1", "192.0.2.1"]
        )

        let linkRoute = RouteEntry(id: "link", destination: "192.0.2/24", gateway: "link#14",
                                   flags: "UCS", interface: "en0", expire: nil)
        XCTAssertFalse(RouteCommandBuilder.canDelete(linkRoute))
        XCTAssertThrowsError(try RouteCommandBuilder.deleteArguments(for: linkRoute)) { error in
            XCTAssertEqual(error as? RouteTableValidationError, .unsupportedDeleteRoute)
        }
    }
}
