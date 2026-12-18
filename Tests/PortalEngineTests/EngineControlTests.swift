import Combine
import Foundation
import Testing
@testable import PortalCore
@testable import PortalEngine

@Test("rename and cancellation control messages retain their operation identity")
func renameControlIdentity() throws {
    let record = ProjectRename.Record(old: "before", new: "after")
    let rename = try JSONDecoder().decode(EngineRequest.self,
        from: JSONEncoder().encode(EngineRequest(command: .renameProject(record))))
    guard case .renameProject(let decoded) = rename.command else {
        Issue.record("Wrong rename command"); return
    }
    #expect(decoded == record)
    let cancel = try JSONDecoder().decode(EngineRequest.self,
        from: JSONEncoder().encode(EngineRequest(command: .cancelProjectRename(record.id))))
    guard case .cancelProjectRename(let id) = cancel.command else {
        Issue.record("Wrong cancellation command"); return
    }
    #expect(id == record.id)
}

@Test("backup inventory recovers after a restart without another project change")
@MainActor
func backupInventoryRecoversAfterRestart() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let backup = root.appendingPathComponent("backup")
    try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
    let model = EngineModel(executableURL: URL(fileURLWithPath: "/usr/bin/false"),
        configuration: AppConfiguration(root: root.path, machine: "test",
            backupDestination: BackupDestinationConfiguration(root: backup.path)),
        support: root.appendingPathComponent("support"))
    try model.loadBackupIndex()
    await model.refreshBackupItems()?.value
    try FileManager.default.removeItem(at: backup)
    await model.refreshBackupItems()?.value
    try #require(model.snapshot().backupError != nil)

    try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
    model.recordBackupProgress(BackupProgress(project: "project", phase: .current))
    #expect(model.snapshot().backupError != nil)
    let deadline = Date().addingTimeInterval(5)
    while model.snapshot().backupError != nil && Date() < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(model.snapshot().backupError == nil)
}

@Test("overlapping backup refreshes share a scan and publish its results")
@MainActor
func overlappingBackupRefreshes() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let backup = root.appendingPathComponent("backup")
    try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
    _ = try Git.run(["init", "-q", "--bare", backup.appendingPathComponent("project.git").path])
    let model = EngineModel(executableURL: URL(fileURLWithPath: "/usr/bin/false"),
        configuration: AppConfiguration(root: root.path, machine: "test",
            backupDestination: BackupDestinationConfiguration(root: backup.path)),
        support: root.appendingPathComponent("support"))
    try model.loadBackupIndex()
    let scan = try #require(model.refreshBackupItems())
    for _ in 0..<20 {
        #expect(model.refreshBackupItems() == scan)
    }
    await scan.value
    #expect(model.backupError == nil)
    #expect(model.backupItems.map(\.name) == ["project"])
    _ = try Git.run(["init", "-q", "--bare", backup.appendingPathComponent("added.git").path])
    let next = try #require(model.refreshBackupItems())
    #expect(next != scan)
    await next.value
    #expect(model.backupItems.map(\.name) == ["project"])
    let refresh = try #require(model.refreshBackupItems())
    #expect(model.refreshBackupItems(refresh: true) == refresh)
    await refresh.value
    #expect(model.backupItems.map(\.name) == ["added", "project"])
}

@Test("archive completion publishes absence and refreshes the backup inventory while paused")
@MainActor
func archiveRefreshesInventory() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let source = root.appendingPathComponent("source")
    let backup = root.appendingPathComponent("backup")
    let support = root.appendingPathComponent("support")
    for directory in [source, backup, support] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    defer { try? FileManager.default.removeItem(at: root) }
    let project = source.appendingPathComponent("project")
    _ = try Git.run(["init", "-q", "-b", "main", project.path])
    _ = try Git.run(["-C", project.path, "-c", "user.name=Test", "-c", "user.email=test@example.com",
                     "commit", "-q", "--allow-empty", "-m", "Initial commit"])
    try OneShot.sync(sourceRoot: source, destinationRoot: backup, machine: "test",
                     stateURL: root.appendingPathComponent("state.json"), bareDestination: true)
    let destination = BackupDestinationConfiguration(root: backup.path)
    let indexURL = support.appendingPathComponent("backup-index-\(destination.id.uuidString).json")
    let projectID = try Repository(name: "project", url: project).projectID()
    try BackupIndex(url: indexURL).replaceCatalog(machine: "test", repositories: [projectID])
    let model = EngineModel(executableURL: URL(fileURLWithPath: "/usr/bin/false"),
                            configuration: AppConfiguration(root: source.path, machine: "test",
                                folders: [SyncFolder(name: "project", isLocal: true, availableLocally: true)],
                                backupDestination: destination), support: support)
    model.pause()
    try model.loadBackupIndex()
    var deadline = Date().addingTimeInterval(5)
    while model.backupItems.isEmpty && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
    try #require(model.backupItems.first?.status == .mirrored)
    await model.refreshProjectStatuses()
    #expect(model.snapshot().localProjects["project"]?.projectID == projectID)
    // Retry after the folder was removed, but before its absence reached the backup.
    try FileManager.default.removeItem(at: project)
    model.setPlacement(.notPresent, project: "project", hostID: nil)
    deadline = Date().addingTimeInterval(5)
    while model.placementInProgress != nil && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
    #expect(model.error == nil)
    #expect(model.backupItems.first?.status == .archived)
    #expect(try BackupIndex(url: indexURL).items(in: backup).first?.status == .archived)
    #expect(model.placement(of: "project", on: nil) == .notPresent)

    let offline = root.appendingPathComponent("offline-backup")
    try FileManager.default.moveItem(at: backup, to: offline)
    try model.loadBackupIndex()
    deadline = Date().addingTimeInterval(5)
    while model.backupError == nil && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
    #expect(model.backupError != nil)
    #expect(model.backupItems.first?.status == .archived)
    model.setPlacement(.notPresent, project: "project", hostID: nil)
    #expect(model.error == "A current backup is required before removing the last host copy.")
    #expect(model.placementInProgress == nil)
    try FileManager.default.moveItem(at: offline, to: backup)
    try model.loadBackupIndex()
    deadline = Date().addingTimeInterval(5)
    while model.backupError != nil && Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
    #expect(model.backupError == nil)
    #expect(model.backupItems.first?.status == .archived)
    let deletion = await model.handle(.deleteBackup(projectID))
    #expect(deletion.error == nil)
    #expect(deletion.snapshot?.backupItems.isEmpty == true)
    #expect(model.placementInProgress == nil)
    #expect(!model.configuration.folders.contains { $0.name == "project" })
    #expect(!FileManager.default.fileExists(atPath: backup.appendingPathComponent(projectID + ".git").path))
}

@Test("placement failures remain visible after restarting local sync")
@MainActor
func placementFailureSurvivesRestart() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let project = root.appendingPathComponent("project")
    _ = try Git.run(["init", "-q", "-b", "main", project.path])
    _ = try Git.run(["-C", project.path, "-c", "user.name=Test", "-c", "user.email=test@example.com",
                     "commit", "-q", "--allow-empty", "-m", "Initial commit"])
    try Data("untracked\n".utf8).write(to: project.appendingPathComponent("README 2.md"))
    let model = EngineModel(executableURL: URL(fileURLWithPath: "/usr/bin/false"),
                            configuration: AppConfiguration(root: root.path, machine: "test"),
                            support: root.appendingPathComponent("support"))

    // Mirroring uses the same clean-checkout guard and recovery path as Archive.
    model.setPlacement(.mirrored, project: "project", hostID: nil)
    let deadline = Date().addingTimeInterval(5)
    while model.placementInProgress != nil && Date() < deadline {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(model.placementInProgress == nil)
    #expect(model.snapshot().error == "The checkout must be on a branch and completely clean.")
    #expect(FileManager.default.fileExists(atPath: project.appendingPathComponent("README 2.md").path))
}

@Test("event log counts only adjacent repeated events")
func eventLogCountsAdjacentRepeats() {
    #expect(countedEvents(["Fetch", "Fetch", "Idle", "Fetch"]) == [
        CountedEvent(message: "Fetch", count: 2),
        CountedEvent(message: "Idle"),
        CountedEvent(message: "Fetch"),
    ])
}

@Test("engine control requests round trip")
func engineControlRequestRoundTrip() throws {
    let request = EngineRequest(command: .addHost(
        peer: "atlas", root: "/srv/projects", executable: "git-sync",
        allowNameCollisions: false
    ))
    let decoded = try JSONDecoder().decode(
        EngineRequest.self,
        from: JSONEncoder().encode(request)
    )
    #expect(decoded.version == EngineControlProtocol.version)
    guard case let .addHost(peer, root, executable, allowNameCollisions) = decoded.command else {
        Issue.record("decoded the wrong command")
        return
    }
    #expect(peer == "atlas")
    #expect(root == "/srv/projects")
    #expect(executable == "git-sync")
    #expect(!allowNameCollisions)
}

@Test("global shortcut defaults on and persists toggles independently of repository setup")
@MainActor
func globalShortcutPreference() async throws {
    let suite = "PortalTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let model = EngineModel(executableURL: URL(fileURLWithPath: "/usr/bin/false"),
                            configuration: AppConfiguration(root: "", machine: "test"),
                            support: support, defaults: defaults)
    #expect(model.snapshot().globalShortcutEnabled)
    for enabled in [false, true, false] {
        let request = try JSONDecoder().decode(EngineRequest.self, from: JSONEncoder().encode(
            EngineRequest(command: .setGlobalShortcutEnabled(enabled))))
        let reply = await model.handle(request.command)
        #expect(reply.error == nil)
        let decoded = try JSONDecoder().decode(EngineReply.self, from: JSONEncoder().encode(reply))
        #expect(decoded.snapshot?.globalShortcutEnabled == enabled)
        let restarted = EngineModel(executableURL: URL(fileURLWithPath: "/usr/bin/false"),
                                    configuration: AppConfiguration(root: "", machine: "test"),
                                    support: support, defaults: defaults)
        #expect(restarted.globalShortcutEnabled == enabled)
    }
    #expect(!FileManager.default.fileExists(atPath: support.path))
}

@Test("merged branch cleanup defaults off and persists toggles independently of repository setup")
@MainActor
func mergedBranchCleanupPreference() async throws {
    let suite = "PortalTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let model = EngineModel(executableURL: URL(fileURLWithPath: "/usr/bin/false"),
                            configuration: AppConfiguration(root: "", machine: "test"),
                            support: support, defaults: defaults)
    #expect(!model.snapshot().mergedBranchCleanupEnabled)
    for enabled in [true, false] {
        let request = try JSONDecoder().decode(EngineRequest.self, from: JSONEncoder().encode(
            EngineRequest(command: .setMergedBranchCleanupEnabled(enabled))))
        let reply = await model.handle(request.command)
        #expect(reply.error == nil)
        let decoded = try JSONDecoder().decode(EngineReply.self, from: JSONEncoder().encode(reply))
        #expect(decoded.snapshot?.mergedBranchCleanupEnabled == enabled)
        let restarted = EngineModel(executableURL: URL(fileURLWithPath: "/usr/bin/false"),
                                    configuration: AppConfiguration(root: "", machine: "test"),
                                    support: support, defaults: defaults)
        #expect(restarted.mergedBranchCleanupEnabled == enabled)
    }
    #expect(!FileManager.default.fileExists(atPath: support.path))
}

@Test("structured backup progress updates snapshots independently of diagnostic logs")
@MainActor
func daemonBackupProgress() throws {
    let model = EngineModel(executableURL: URL(fileURLWithPath: "/usr/bin/false"),
        configuration: AppConfiguration(root: "", machine: "test"),
        support: FileManager.default.temporaryDirectory)
    let pipe = Pipe()
    for phase in [BackupProgress.Phase.transferring, .current] {
        try BackupControlConnection.send(BackupProgress(project: "project", phase: phase), to: pipe.fileHandleForWriting)
        let event = try BackupControlConnection.receive(BackupProgress.self, from: pipe.fileHandleForReading).checked()
        model.recordBackupProgress(event)
        var publishedDuplicate = false
        let observation = model.objectWillChange.sink { publishedDuplicate = true }
        model.recordBackupProgress(event)
        observation.cancel()
        #expect(!publishedDuplicate)
        model.appendLogs(Data("[portald] arbitrary diagnostic text\n".utf8), host: "Backup on Mac")
        #expect(model.snapshot().backupTransferring?["project"] == (phase == .transferring))
    }
    model.recordBackupProgress(BackupProgress(phase: .failed, failure: "Disconnected"))
    #expect(model.snapshot().backupTransferring == [:])
    #expect(model.snapshot().backupError == "Disconnected")
    var incompatible = BackupProgress(project: "project", phase: .current)
    incompatible.version = 0
    #expect(throws: SyncError.self) { try incompatible.checked() }
}

@Test("rename preflight collision leaves sync enabled and journals untouched")
@MainActor
func renamePreflightDoesNotPauseSync() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    _ = try Repository.ensure(name: "before", in: root)
    _ = try Repository.ensure(name: "after", in: root)
    let model = EngineModel(executableURL: URL(fileURLWithPath: "/usr/bin/false"),
        configuration: AppConfiguration(root: root.path, machine: "test"),
        support: root.appendingPathComponent("support"))
    await model.refreshProjectStatuses()
    model.resume()
    defer { model.pause() }
    let wasRunning = model.isRunning
    let reply = await model.handle(.renameProject(.init(old: "before", new: "after")))
    #expect(reply.error?.contains("preflight failed") == true)
    #expect(!model.isPaused)
    #expect(model.isRunning == wasRunning)
    #expect(try ProjectRename.records(in: root).isEmpty)
}
