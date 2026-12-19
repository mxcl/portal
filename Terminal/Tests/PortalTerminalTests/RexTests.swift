import Foundation
import Testing
@testable import PortalTerminal

@Suite struct RexTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["REX_PORTAL_INTEGRATION"] == "1"))
    func realRex() throws {
        let id = UUID().uuidString
        let target = try RexClient.create(id: id, directory: URL(fileURLWithPath: "/tmp"), shell: "/bin/zsh")
        defer { try? target.close() }
        let server = try RexClient.run(["whoami", "--json"])
        let serverPID = try #require((JSONSerialization.jsonObject(with: server) as? [String: Any])?["pid"] as? Int)
        let info = try RexClient.run(["block", "call", "-b", target.block, "process"])
        let child = try #require((JSONSerialization.jsonObject(with: info) as? [String: Any])?["child"] as? [String: Any])
        let shellPID = try #require(child["pid"] as? Int)
        var process = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        #expect(proc_pidinfo(Int32(shellPID), PROC_PIDTBSDINFO, 0, &process, size) == size)
        #expect(Int(process.pbi_ppid) == serverPID)
        #expect(try RexBinding.list().contains { $0.sessionID == id })
        #expect(throws: RexError.self) {
            try PtySession.killDetachedSession(sessionRef: SessionRef(location: .remoteHost("other"), sessionID: id))
        }
        #expect(try RexClient.sessionIDs().contains(target.session))
        try target.close()
        #expect(throws: RexError.self) { try RexBinding.load(id) }
        #expect(try !RexClient.sessionIDs().contains(target.session))
    }
}
