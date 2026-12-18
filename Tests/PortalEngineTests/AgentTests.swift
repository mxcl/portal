#if os(macOS)
import Foundation
import Testing
@testable import PortalEngine

@Test("Agent edits must target exactly one existing range")
func agentEdits() throws {
    let edit = AgentEdit(path: "file", before: "old", after: "new")
    #expect(try edit.applying(to: "one old value") == "one new value")
    #expect(throws: AgentFailure.self) { try edit.applying(to: "old old") }
    #expect(throws: AgentFailure.self) { try edit.applying(to: "other") }
}

@Test("Agent requires successful checks and commit statuses")
func agentChecks() {
    #expect(!AgentWorker.green([]))
    #expect(!AgentWorker.green([["conclusion":"SUCCESS"],["state":"PENDING"]]))
    #expect(!AgentWorker.green([["conclusion":"SKIPPED"]]))
    #expect(AgentWorker.green([["conclusion":"SUCCESS"],["state":"SUCCESS"]]))
}

@Test("Agent snapshots keep job identity, ownership and routing across helper IPC")
func agentSnapshot() throws {
    let data = Data("""
    {"enabled":["o/r"],"priority":["Mac"],"user":1,
    "claim":{"repository":"o/r","kind":"issue","number":3,"repoID":2},
    "jobs":[{"repository":"o/r","kind":"issue","number":3,"machine":"Mac","created":1700000000}]}
    """.utf8)
    var state = GitHubState()
    state.agents = try JSONDecoder().decode(AgentState.self, from: data)
    #expect(state.agents?.claim?.repoID == 2)
    #expect(state.agents?.jobs.first?.id == "o/r#3")
    #expect(try JSONDecoder().decode(GitHubState.self, from: JSONEncoder().encode(state)) == state)
    #expect((try? JSONSerialization.jsonObject(with: Data(AgentWorker.schema.utf8))) != nil)
}
@Test("Agent session identity is stable across Macs and scoped to the account and opening")
func agentIdentity() {
    let id = AgentState.sessionID(user: 1, repository: "a/b", number: 3)
    #expect(id.hasPrefix("agent-"))
    #expect(id == AgentState.sessionID(user: 1, repository: "a/b", number: 3))
    #expect(id != AgentState.sessionID(user: 2, repository: "a/b", number: 3))
    #expect(id != AgentState.sessionID(user: 1, repository: "a/b", number: 4))
    #expect(id != AgentState.sessionID(user: 1, repository: "b/a", number: 3))
    let menu = URL(fileURLWithPath: "/Applications/Stargate.app/Contents/Library/LoginItems/Portal Menu Helper.app")
    #expect(AgentConsole.bridgeURL(menu: menu).path == "/Applications/Stargate.app/Contents/Helpers/portal-session-bridge")
}
#endif
