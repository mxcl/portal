#if os(macOS)
import Foundation

struct RexDirectoryEntry: Decodable {
    let name: String
    let file: Bool?
}

/// Pin a tab to a Rex machine, independently of the mutable label in Rex's host list.
struct RexRemote: Codable, Equatable, Sendable {
    let endpoint: String
    let hostID: UUID

    struct Inventory: Decodable {
        struct Entry: Decodable {
            struct Host: Decodable { let label: String; let endpoints: [String] }
            let host: Host
        }
        let hosts: [Entry]
    }
    static func endpoint(for peer: String, hosts: Data) throws -> String {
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

    static func identify(_ endpoint: String) throws -> Self {
        try inspect(endpoint).remote
    }

    static func inspect(_ endpoint: String) throws -> (remote: Self, directory: String) {
        struct Identity: Decodable {
            struct Principal: Decodable { let kind: String }
            let principal: Principal
            let account: String?
            let host_id: UUID
            let endpoint: String
        }
        guard allowed(endpoint) else { throw RexError("Expected a direct Tailscale endpoint") }
        let identity = try JSONDecoder().decode(Identity.self,
            from: RexClient.run(["whoami", "--json"], endpoint: endpoint))
        guard identity.principal.kind == "tailscale", identity.endpoint == endpoint else {
            throw RexError("Rex did not authenticate over Tailscale")
        }
        let data = try RexClient.run(["api", "call", "server.version"], endpoint: endpoint)
        try JSONDecoder().decode(RexServer.self, from: data).validate()
        struct Platform: Decodable { let platform: String? }
        let platform = try JSONDecoder().decode(Platform.self, from: data).platform ?? ""
        var folder = "/"
        if let user = identity.account, !user.isEmpty, !user.contains("/"), user != ".", user != ".." {
            if platform.hasPrefix("darwin") { folder = "/Users/" + user }
            if platform.hasPrefix("linux") { folder = user == "root" ? "/root" : "/home/" + user }
        }
        return (Self(endpoint: endpoint, hostID: identity.host_id), folder)
    }

    func validate() throws {
        guard try Self.identify(endpoint) == self else { throw RexError("Remote Rex machine changed") }
    }
}
#endif
