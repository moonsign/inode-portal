import Foundation
import InodePortalCore

func usage() -> Never {
    print("""
    inode-portal-probe — read-only H3C iNode Portal probe

    Usage:
      inode-portal-probe domains SERVER [PORT]

    SERVER is required; PORT defaults to 50200.
    The domains command only performs the public Portal domain query (type 110);
    it sends no username or password.
    """)
    exit(2)
}

var arguments = Array(CommandLine.arguments.dropFirst())
guard let command = arguments.first else { usage() }
arguments.removeFirst()

switch command {
case "domains":
    guard arguments.count > 0 else { usage() }
    let server = arguments[0]
    let port = arguments.count > 1 ? (UInt16(arguments[1]) ?? 50200) : 50200
    do {
        let client = try PortalClient(server: server, port: port)
        let info = try client.discover()
        print("Local network : \(info.localNetwork.ip) (\(info.localNetwork.interfaceName ?? "?"), MAC \(info.localNetwork.mac ?? "unknown"))")
        print("Portal server : \(info.loginEndpoint.address)")
        print("Auth type     : \(info.authType)")
        print("Password enc. : \(info.passwordEncodingFlag)")
        print("Heartbeat     : interval=\(info.initialResponse.uint64(109).map(String.init) ?? "none") ms, timeout=\(info.initialResponse.uint64(119).map(String.init) ?? "none") ms")
        if info.domains.isEmpty {
            print("Domains       : (none offered; attribute 60/61 empty)")
        } else {
            print("Domains       :")
            for domain in info.domains { print("  - \(domain.id)  [\(domain.name)]") }
        }
        print("OK: native arm64 Portal domain query succeeded.")
    } catch {
        fputs("ERROR: \(error)\n", stderr)
        exit(1)
    }
default:
    usage()
}
