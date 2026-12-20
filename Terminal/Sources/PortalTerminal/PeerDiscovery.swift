#if os(macOS)
import Foundation
import Darwin

/// Inventory is a hint only. No discovery response grants access.
public struct TailnetPeer: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let name: String
    public let address: String
    public let dns: String
    public let owner: UInt64

    static func inventory(_ data: Data) throws -> [Self] {
        struct Status: Decodable {
            struct Node: Decodable {
                let ID: String
                let HostName: String
                let DNSName: String
                let TailscaleIPs: [String]?
                let Online: Bool
                let UserID: UInt64
                let Tags: [String]?
            }
            let BackendState: String
            let SelfNode: Node
            let Peer: [String: Node]?
            enum CodingKeys: String, CodingKey { case BackendState, SelfNode = "Self", Peer }
        }
        let status = try JSONDecoder().decode(Status.self, from: data)
        let me = status.SelfNode
        guard status.BackendState == "Running", me.UserID != 0, me.Tags?.isEmpty != false else {
            throw RexError("Connect Tailscale with a personal device account.")
        }
        return (status.Peer ?? [:]).values.compactMap { node -> TailnetPeer? in
            guard node.Online, node.ID != me.ID, !node.ID.isEmpty,
                  node.UserID == me.UserID, node.Tags?.isEmpty != false,
                  let ip = node.TailscaleIPs?.first(where: { RexRemote.allowed("http://\($0):7297") }) else { return nil }
            return TailnetPeer(id: node.ID, name: node.HostName, address: ip,
                               dns: String(node.DNSName.lowercased().dropLast(node.DNSName.hasSuffix(".") ? 1 : 0)),
                               owner: node.UserID)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public static func online() throws -> [Self] {
        let tool = Process(), pipe = Pipe()
        tool.executableURL = URL(fileURLWithPath: "/Applications/Tailscale.app/Contents/MacOS/Tailscale")
        tool.arguments = ["status", "--json"]
        tool.environment = ProcessInfo.processInfo.environment.merging(["TAILSCALE_BE_CLI": "1"]) { _, new in new }
        tool.standardOutput = pipe
        tool.standardError = FileHandle.nullDevice
        tool.standardInput = FileHandle.nullDevice
        try tool.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        tool.waitUntilExit()
        guard tool.terminationStatus == 0 else { throw RexError("Check that Tailscale is connected.") }
        return try inventory(data)
    }

    // Limit probes to a known service on an online, same-owner device.
    public func listening(port: UInt16) -> Bool {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard inet_pton(AF_INET, address, &addr.sin_addr) == 1 else { return false }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { return false }
        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result == 0 { return true }
        guard errno == EINPROGRESS else { return false }
        var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        guard poll(&descriptor, 1, 1500) == 1 else { return false }
        var error: Int32 = 0, size = socklen_t(MemoryLayout<Int32>.size)
        return getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) == 0 && error == 0
    }
}

public struct RexCandidate: Identifiable, Sendable {
    public let peer: TailnetPeer
    public let label: String
    public let endpoint: String
    public var id: String { peer.id }
    private var identity: RexRemote?
    public private(set) var directory = "/"

    static func candidates(_ peers: [TailnetPeer], hosts: Data) throws -> [Self] {
        let registered = try JSONDecoder().decode(RexRemote.Inventory.self, from: hosts).hosts.map(\.host)
        return peers.compactMap { peer in
            for host in registered {
                if let endpoint = host.endpoints.first(where: { endpoint in
                    guard RexRemote.allowed(endpoint), let address = URLComponents(string: endpoint)?.host else { return false }
                    return address == peer.address || address.lowercased() == peer.dns
                }) {
                    return Self(peer: peer, label: host.label, endpoint: endpoint)
                }
            }
            let builtIn = peer.name.lowercased().hasPrefix("rex-") && peer.dns.hasSuffix(".ts.net")
            let endpoint = builtIn ? "https://\(peer.dns)" : "http://\(peer.address):7297"
            return Self(peer: peer, label: builtIn ? String(peer.name.dropFirst(4)) : peer.name, endpoint: endpoint)
        }
    }

    public static func discover() async throws -> [Self] {
        let candidates = try await Task.detached {
            try Self.candidates(TailnetPeer.online(), hosts: RexClient.run(["hosts", "--json"]))
        }.value
        return await withTaskGroup(of: Self?.self) { group in
            for item in candidates {
                group.addTask {
                    var found = item
                    guard !Task.isCancelled, let url = URLComponents(string: item.endpoint),
                          let port = UInt16(exactly: url.port ?? 443), item.peer.listening(port: port),
                          let info = try? RexRemote.inspect(item.endpoint) else { return nil }
                    found.identity = info.remote
                    found.directory = info.directory
                    return found
                }
            }
            var result: [Self] = []
            for await item in group { if let item { result.append(item) } }
            return result.sorted { $0.label.localizedStandardCompare($1.label) == .orderedAscending }
        }
    }

    public func pair(directory: String) throws -> TerminalHost {
        guard directory.hasPrefix("/"), !directory.contains("\0") else { throw RexError("Enter an absolute remote folder.") }
        guard try TailnetPeer.online().contains(peer) else { throw RexError("Device changed. Refresh and try again.") }
        guard let remote = identity else { throw RexError("Refresh to verify the Rex server.") }
        try remote.validate()
        return TerminalHost(id: peer.id, name: label, peer: label, directory: directory,
                            pinned: remote, node: peer)
    }
}
#endif
