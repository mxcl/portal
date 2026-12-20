import Testing
import Foundation
@testable import PortalTerminal

@Test func tailnetOwnershipAndRoutes() throws {
    func node(_ id: String, _ owner: Int = 42, online: Bool = true, tags: [String] = []) -> [String:Any] {
        ["ID":id,"HostName":id,"DNSName":id + ".test.ts.net.","TailscaleIPs":["100.64.1.1"],
         "UserID":owner,"Online":online,"Tags":tags]
    }
    let peers = ["1":node("me"), "2":node("offline",online:false), "3":node("tagged",tags:["tag:web"]),
                 "4":node("other",43), "5":node("rex-mac")]
    let data = try JSONSerialization.data(withJSONObject:["BackendState":"Running","Self":node("me"),"Peer":peers])
    let online = try TailnetPeer.inventory(data)
    #expect(online.map(\.id) == ["rex-mac"])
    let unpaired = TerminalHost(id: "rex-mac", name: "Mac", peer: "Mac", directory: "/")
    #expect(!unpaired.isPaired)
    let changed = TerminalHost(id: "rex-mac", name: "Mac", peer: "Mac", directory: "/",
                               pinned: RexRemote(endpoint: "https://other.test.ts.net", hostID: UUID()),
                               node: online.first)
    #expect(!changed.isPaired)
    let hosts = Data(#"{"hosts":[{"host":{"label":"Mac","endpoints":["ssh://mac","https://rex-mac.test.ts.net"]}}]}"#.utf8)
    let candidates = try RexCandidate.candidates(online, hosts:hosts)
    #expect(candidates.map(\.endpoint) == ["https://rex-mac.test.ts.net"])
    #expect(candidates.map(\.label) == ["Mac"])
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["PORTAL_DISCOVERY_TEST"] != nil))
func liveDiscovery() async throws {
    let found = try await RexCandidate.discover()
    for label in ProcessInfo.processInfo.environment["PORTAL_DISCOVERY_TEST"]!.split(separator: ",") {
        let candidate = try #require(found.first { $0.label.lowercased() == label.lowercased() })
        let host = try candidate.pair(directory: candidate.directory)
        let saved = try JSONDecoder().decode(TerminalHost.self, from: JSONEncoder().encode(host))
        #expect(saved == host)
        #expect(saved.isPaired)
        try #require(saved.pinned).validate()
        print("Verified", label, host.directory)
    }
}
