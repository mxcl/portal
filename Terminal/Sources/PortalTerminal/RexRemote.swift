#if os(macOS)
import Foundation

struct RexDirectoryEntry: Decodable {
    let name: String
    let file: Bool?
}

/// Pin a tab to a Rex machine, independently of the mutable label in Rex's host list.
struct RexRemote: Codable, Equatable {
    let endpoint: String
    let hostID: UUID

    static func endpoint(for peer: String, hosts: Data) throws -> String {
        struct Inventory: Decodable {
            struct Entry: Decodable {
                struct Host: Decodable { let label: String; let endpoints: [String] }
                let host: Host
            }
            let hosts: [Entry]
        }
        let matches = try JSONDecoder().decode(Inventory.self, from: hosts).hosts
            .map(\.host).filter { $0.label.caseInsensitiveCompare(peer) == .orderedSame }
        guard matches.count == 1, let endpoint = matches[0].endpoints.first(where: allowed) else {
            throw RexError("Add a direct Tailscale host named \(peer) in Rex.")
        }
        return endpoint
    }

    static func allowed(_ endpoint: String) -> Bool {
        guard let url = URLComponents(string: endpoint), let host = url.host,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.path.isEmpty, host == url.percentEncodedHost else { return false }
        switch url.scheme {
        case "https": return host.hasSuffix(".ts.net")
        case "http":
            let octets = host.split(separator: ".", omittingEmptySubsequences: false).compactMap { UInt8($0) }
            return octets.count == 4 && octets[0] == 100 && (64...127).contains(octets[1])
                && octets.map(String.init).joined(separator: ".") == host && url.port != nil
        default: return false
        }
    }

    static func resolve(peer: String) throws -> Self {
        let endpoint = try endpoint(for: peer, hosts: RexClient.run(["hosts", "--json"]))
        return try identify(endpoint)
    }

    private static func identify(_ endpoint: String) throws -> Self {
        struct Identity: Decodable {
            struct Principal: Decodable { let kind: String }
            let principal: Principal
            let host_id: UUID
            let endpoint: String
        }
        guard allowed(endpoint) else { throw RexError("Expected a direct Tailscale endpoint") }
        let identity = try JSONDecoder().decode(Identity.self,
            from: RexClient.run(["whoami", "--json"], endpoint: endpoint))
        guard identity.principal.kind == "tailscale", identity.endpoint == endpoint else {
            throw RexError("Rex did not authenticate over Tailscale")
        }
        try JSONDecoder().decode(RexServer.self,
            from: RexClient.run(["api", "call", "server.version"], endpoint: endpoint)).validate()
        return Self(endpoint: endpoint, hostID: identity.host_id)
    }

    func validate() throws {
        guard try Self.identify(endpoint) == self else { throw RexError("Remote Rex machine changed") }
    }
}
#endif
