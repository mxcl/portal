#if os(macOS)
import Foundation
import Testing
@testable import PortalCore
@testable import PortalEngine

@Test("GitHub refresh remains idle without a trigger and coalesces bursts with bounded retries")
func githubRefreshScheduling() {
    var schedule = GitHubRefreshSchedule()
    #expect(schedule.take() == nil)
    schedule.request(catchUp: true)
    schedule.request(catchUp: false)
    #expect(schedule.take() == true)
    #expect(schedule.take() == nil)
    for _ in 0..<3 {
        #expect(schedule.retry() == true)
        #expect(schedule.take() == false)
    }
    #expect(schedule.retry() == false)
    #expect(schedule.take() == nil)
    schedule.request(catchUp: false)
    #expect(schedule.take() == false)
    schedule.preserveCatchUp()
    #expect(schedule.retry() == true)
    #expect(schedule.take() == true)
}

@Test("GitHub responses preserve independent counts and restrict notification navigation")
func githubResponseDecoding() throws {
    let data = Data(#"{"counts":{"owner/repo":{"stars":12,"issues":3,"pullRequests":7}},"notifications":[{"id":"1:now","repository":"owner/repo","title":"Review","body":"body","url":"https://github.com/owner/repo/pull/1","alert":true},{"id":"bad","repository":"owner/repo","title":"Bad","body":"body","url":"file:///tmp/private","alert":true}],"authorizedRepositories":["owner/repo"],"fetches":[],"retryAfter":60,"errors":[],"installationURL":"https://github.com/apps/gitinuum/installations/new"}"#.utf8)
    let response = try JSONDecoder().decode(GitHubResponse.self, from: data)
    #expect(response.counts["owner/repo"]?.summary == "12 stars, 7 open pull requests, 3 open issues")
    #expect(response.notifications[0].safeURL != nil)
    #expect(response.notifications[1].safeURL == nil)
    #expect(response.retryAfter == 60)
    #expect(response.merges == nil)
    #expect(response.hasUnreadNotifications == nil) // Older relays do not report unread state.
    var payload = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    for unread in [true, false] {
        payload["hasUnreadNotifications"] = unread
        let updated = try JSONDecoder().decode(GitHubResponse.self, from: JSONSerialization.data(withJSONObject: payload))
        #expect(updated.hasUnreadNotifications == unread)
        var state = GitHubState()
        state.hasUnreadNotifications = updated.hasUnreadNotifications
        let restored = try JSONDecoder().decode(GitHubState.self, from: JSONEncoder().encode(state))
        #expect(restored.hasUnreadNotifications == unread)
    }
    #expect(try JSONDecoder().decode(GitHubState.self, from: JSONEncoder().encode(GitHubState())).hasUnreadNotifications == nil)
    #expect(EngineControlProtocol.version == 15)
}
@Test("GitHub sign-in control requests require no relay configuration")
func githubConnectAction() throws {
    let data = try JSONEncoder().encode(GitHubAction.connect)
    let decoded = try JSONDecoder().decode(GitHubAction.self, from: data)
    guard case .connect = decoded else {
        Issue.record("Expected a GitHub connect action")
        return
    }
    #expect(String(decoding: data, as: UTF8.self) == #"{"connect":{}}"#)
    let opened = try JSONDecoder().decode(GitHubAction.self,
        from: JSONEncoder().encode(GitHubAction.notificationOpened(id: "42:now")))
    guard case .notificationOpened(let id) = opened else {
        Issue.record("Expected a notification-opened action across the engine connection")
        return
    }
    #expect(id == "42:now")
}

@Test("Merged cleanup defers without backup and while paused; changed tips are terminal")
@MainActor
func mergedCleanupWithoutBackup() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let project = root.appendingPathComponent("project")
    _ = try Git.run(["init", "-b", "main", project.path])
    _ = try Git.run(["-C", project.path, "-c", "user.name=Test", "-c", "user.email=test@example.com",
                     "commit", "--allow-empty", "-m", "initial"])
    _ = try Git.run(["-C", project.path, "branch", "topic"])
    _ = try Git.run(["-C", project.path, "remote", "add", "origin", "https://github.com/owner/repo.git"])
    let oid = try Git.text(["-C", project.path, "rev-parse", "topic"])
    let data = Data("""
        {"id":"\(UUID())","repository":"owner/repo","sourceRepository":"owner/repo","branch":"topic",
        "oid":"\(oid)","baseBranch":"main","defaultBranch":"main","pullRequest":7,"mergedAt":"2026-09-27T12:00:00Z"}
        """.utf8)
    let merge = try JSONDecoder().decode(MergedBranch.self, from: data)
    let suite = "MergedCleanupTests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let model = EngineModel(executableURL: URL(fileURLWithPath: "/usr/bin/false"),
                            configuration: AppConfiguration(root: root.path, machine: "Mac"),
                            support: root.appendingPathComponent("support"), defaults: defaults)
    #expect(try await model.cleanMergedBranch(merge) == false)
    #expect(try Git.text(["-C", project.path, "rev-parse", "topic"]) == oid)
    _ = try Git.run(["-C", project.path, "branch", "-D", "topic"])
    #expect(try await model.cleanMergedBranch(merge) == false) // Disabled work is not acknowledged.
    _ = await model.handle(.setMergedBranchCleanupEnabled(true))
    #expect(try await model.cleanMergedBranch(merge) == true)
    _ = await model.handle(.setMergedBranchCleanupEnabled(false))
    #expect(try await model.cleanMergedBranch(merge) == false)
    _ = await model.handle(.setMergedBranchCleanupEnabled(true))
    model.pause()
    #expect(try await model.cleanMergedBranch(merge) == false)
}
@Test("GitHub inbox hides read history and consolidates unread updates by thread")
func githubUnreadNotifications() throws {
    var state = GitHubState()
    let rows: [(String, Bool?)] = [
        ("42:2026-09-28T12:00:00Z", true),
        ("43:2026-09-28T11:00:00Z", false), // Read, even though still in history (not done).
        ("42:2026-09-28T10:00:00Z", true),
        ("44:2026-09-28T09:00:00Z", true),
        ("45:2026-09-28T08:00:00Z", nil) // Legacy cache with unknown read state.
    ]
    state.notifications = try rows.map { id, unread in
        var json: [String: Any] = ["id": id, "repository": "owner/repo", "title": "Same title",
            "body": "Update", "url": "https://github.com/owner/repo/issues/\(id.prefix { $0 != ":" })", "alert": true]
        if let unread { json["unread"] = unread }
        return try JSONDecoder().decode(GitHubNotification.self, from: JSONSerialization.data(withJSONObject: json))
    }
    #expect(state.unreadNotifications.map(\.id) == [rows[0].0, rows[3].0])
    let restored = try JSONDecoder().decode(GitHubState.self, from: JSONEncoder().encode(state))
    #expect(restored.unreadNotifications == state.unreadNotifications)
    for index in state.notifications.indices { state.notifications[index].unread = false }
    #expect(state.unreadNotifications.isEmpty)
}
@Test("Opening a notification clears its menu entry and dot before inbox reconciliation")
func githubNotificationOpenedImmediately() throws {
    var state = GitHubState()
    let note = GitHubNotification(id: "42:2026-09-29T12:00:00Z", repository: "owner/repo",
        title: "Update", body: "", url: URL(string: "https://github.com/owner/repo/issues/1")!,
        alert: true, unread: true)
    state.notifications = [note]
    state.hasUnreadNotifications = true
    state.notificationOpened(id: note.id)
    #expect(state.unreadNotifications.isEmpty)
    #expect(!state.showsUnreadNotifications)
    #expect(state.hasUnreadNotifications == true) // Keep reconciling with GitHub.

    // A restart and a throttled or already-in-flight response must not undo the click.
    state = try JSONDecoder().decode(GitHubState.self, from: JSONEncoder().encode(state))
    state.notifications = [note]
    #expect(state.unreadNotifications.isEmpty)
    #expect(!state.showsUnreadNotifications)

    let newer = GitHubNotification(id: "42:2026-09-29T13:00:00Z", repository: note.repository,
        title: note.title, body: note.body, url: note.url, alert: true, unread: true)
    state.notifications = [newer, note]
    #expect(state.unreadNotifications.map(\.id) == [newer.id])
    #expect(state.showsUnreadNotifications)
    state.notificationOpened(id: note.id) // An older banner cannot dismiss a newer update.
    #expect(state.showsUnreadNotifications)
    state.notificationOpened(id: newer.id)
    #expect(state.unreadNotifications.isEmpty)
    #expect(!state.showsUnreadNotifications)

    // Once GitHub confirms read, a deliberate mark-unread is visible again.
    var read = note
    read.unread = false
    state.notifications = [read]
    state.notifications = [note]
    #expect(state.showsUnreadNotifications)

    let other = GitHubNotification(id: "43:2026-09-29T12:00:00Z", repository: note.repository,
        title: "Another thread", body: note.body, url: note.url, alert: true, unread: true)
    state.notifications = [other, note]
    state.notificationOpened(id: other.id)
    #expect(state.unreadNotifications.map(\.id) == [note.id])
    #expect(state.showsUnreadNotifications)

    var legacy = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(state)) as? [String: Any])
    legacy.removeValue(forKey: "openedNotificationIDs")
    let restored = try JSONDecoder().decode(GitHubState.self, from: JSONSerialization.data(withJSONObject: legacy))
    #expect(restored.showsUnreadNotifications)
}

@Test("Fresh GitHub work bypasses an outstanding retry")
func githubFreshWorkBypassesRetry() {
    var schedule = GitHubRefreshSchedule()
    schedule.request(catchUp: false)
    #expect(schedule.take() == false)
    schedule.request(catchUp: true)
    let delayed = schedule.retry()
    #expect(!delayed)
    #expect(schedule.take() == true)
}

@Test("A live hint interrupts inbox backoff without cancelling the drain")
@MainActor
func githubLiveHintInterruptsBackoff() async {
    let wait = GitHubRetryWait()
    let start = ContinuousClock.now
    let interrupt = Task {
        try? await Task.sleep(for: .milliseconds(20))
        wait.interrupt()
    }
    await wait.wait(seconds: 60)
    await interrupt.value
    #expect(start.duration(to: .now) < .seconds(2))
    #expect(!Task.isCancelled)
}

@Test("Hub visibility survives the helper control protocol")
func githubHubVisibilityRoundTrip() throws {
    for visible in [true, false] {
        let request = EngineRequest(command: .github(.hubVisibility(visible)))
        let decoded = try JSONDecoder().decode(EngineRequest.self, from: JSONEncoder().encode(request))
        guard case .github(.hubVisibility(let value)) = decoded.command else {
            Issue.record("Missing Hub visibility"); return
        }
        #expect(value == visible)
    }
}

@Test("Hub visibility renews without reconnecting and expires after a lost client")
@MainActor
func githubVisibilityLeaseExpires() async throws {
    var transitions: [Bool] = []
    let lease = GitHubVisibilityLease(duration: .milliseconds(60)) { transitions.append($0) }
    lease.update(true)
    lease.update(true)
    #expect(transitions == [true])
    try await Task.sleep(for: .milliseconds(100))
    #expect(!lease.isVisible)
    #expect(transitions == [true, false])
    lease.update(true)
    lease.update(false)
    #expect(!lease.isVisible)
    try await Task.sleep(for: .milliseconds(100))
    #expect(transitions == [true, false, true, false])
}
#endif

#if os(macOS)
@Test("Inbound-only tag catch-up checks GitHub once for each new gap")
func githubPeerTagCatchUp() throws {
    var catchUp = GitHubTagCatchUp()
    func requests(_ refs: [String]) -> [GitHubTagCatchUp.Target] {
        let project = PeerProject(name: "checkout", placement: .checkedOut, projectID: "id",
                                  githubRepositories: ["test/project"])
        let snapshot = RepositorySnapshot(commits: [], references: refs.map { RepositoryReference(fullName: $0, oid: "abc") },
                                          head: nil, branches: [])
        let observation = ObservedProject(project: project, snapshot: snapshot, status: "", revision: UUID())
        return catchUp.requests(local: [project.name: observation])
    }
    let known = ["refs/sync/Laptop/expired/time/token/tags/v0", "refs/sync/Laptop/tags/v1", "refs/tags/v1"]
    #expect(requests(known).isEmpty)
    let privateTag = known + ["refs/sync/Laptop/tags/private/local"]
    #expect(requests(privateTag).map(\.repository) == ["test/project"])
    #expect(requests(privateTag).isEmpty)
    let next = privateTag + ["refs/sync/Laptop/tags/release/v2"]
    #expect(requests(next).count == 1)
    #expect(requests(next + ["refs/tags/release/v2"]).isEmpty)
}
#endif
