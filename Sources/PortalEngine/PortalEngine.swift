#if os(macOS)
import Combine
import Darwin
import Foundation
import PortalCore

public enum EngineControlProtocol {
    public static let version = 15
    public static let showPaletteNotification = Notification.Name("dev.mxcl.portal.show-palette")
    public static let changedNotification = Notification.Name("dev.mxcl.portal.engine-changed")
    public static var socketURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Portal/Sync/engine-control.sock")
    }
}

public enum EngineCommand: Codable, Sendable {
    case snapshot
    case github(GitHubAction)
    case setRoot(root: String, machine: String)
    case pause
    case resume
    case refresh
    case addHost(peer: String, root: String, executable: String, allowNameCollisions: Bool)
    case renameProject(ProjectRename.Record)
    case cancelProjectRename(UUID)
    case renameHost(id: UUID, name: String)
    case removeHost(UUID)
    case setBackupDestination(String)
    case chooseBackupHost(UUID)
    case setSyncCheckouts(Bool)
    case setGlobalShortcutEnabled(Bool)
    case setMergedBranchCleanupEnabled(Bool)
    case setPlacement(ProjectPlacement, project: String, hostID: UUID?, branch: String?)
    case deleteBackup(String)
    case restoreBackup(BackupItem, BackupSnapshot, hostID: UUID? = nil)
    case prepareForTermination
}

public struct EngineRequest: Codable, Sendable {
    public let version: Int
    public let command: EngineCommand

    public init(version: Int = EngineControlProtocol.version, command: EngineCommand) {
        self.version = version
        self.command = command
    }
}

public struct EngineSnapshot: Codable, Equatable, Sendable {
    public let configuration: AppConfiguration
    public var github = GitHubState()
    public let globalShortcutEnabled: Bool
    public let mergedBranchCleanupEnabled: Bool
    public let status: String
    public let error: String?
    public let isChecking: Bool
    public let isRunning: Bool
    public let isPaused: Bool
    public var logs: [String]
    public let backupItems: [BackupItem]
    public var backupTransferring: [String: Bool]? = nil
    public let backupError: String?
    public let restoringBackup: String?
    public let placementInProgress: String?
    public let localProjects: [String: PeerProject]
    public let remoteProjects: [UUID: [String: PeerProject]]
    public var observedProjects: [UUID: [String: ObservedProject]] = [:]
    public var projectObservationErrors: [String: String] = [:]
    public var renameProgress: ProjectRename.Progress? = nil
}

public struct EngineReply: Codable, Sendable {
    public let snapshot: EngineSnapshot?
    public let nameCollisions: [String]
    public let error: String?
    public var cancelled: Bool? = nil

    public init(snapshot: EngineSnapshot? = nil, nameCollisions: [String] = [], error: String? = nil, cancelled: Bool? = nil) {
        self.snapshot = snapshot
        self.nameCollisions = nameCollisions
        self.error = error
        self.cancelled = cancelled
    }

    public func checked() throws -> EngineReply {
        if let error { throw EngineControlError.message(error) }
        return self
    }
}

public enum EngineControlError: Error, LocalizedError {
    case message(String)

    public var errorDescription: String? {
        switch self { case .message(let message): message }
    }
}

@MainActor
public final class EngineModel: ObservableObject {
    @Published public private(set) var configuration: AppConfiguration
    @Published public private(set) var globalShortcutEnabled: Bool
    @Published public private(set) var mergedBranchCleanupEnabled: Bool
    @Published public var github = GitHubState()
    public var githubAction: ((GitHubAction) async -> Void)?
    @Published public var globalShortcutError: String?
    @Published public private(set) var status = "Not configured"
    @Published public private(set) var error: String?
    @Published public private(set) var isChecking = false
    @Published public private(set) var isRunning = false
    @Published public private(set) var isPaused = false
    @Published public private(set) var logs: [String] = []
    @Published public private(set) var backupItems: [BackupItem] = []
    private var backupProgressError: String?
    @Published public private(set) var backupTransferring: [String: Bool] = [:]
    @Published public private(set) var backupError: String?
    @Published public private(set) var restoringBackup: String?
    @Published public private(set) var placementInProgress: String?
    @Published public private(set) var localProjects: [String: PeerProject] = [:]
    @Published public private(set) var projectStatuses: [String: String] = [:]
    @Published public private(set) var remoteProjects: [UUID: [String: PeerProject]] = [:]

    private let executableURL: URL
    private let defaults: UserDefaults
    private let label = "dev.mxcl.git-sync"
    private let support: URL
    private var configURL: URL { support.appendingPathComponent("config-v2.json") }
    private var previousConfigURL: URL { support.appendingPathComponent("config.json") }
    private var legacyConfigURL: URL { support.appendingPathComponent("config-v1-legacy.json") }
    private var legacyAgentURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }
    private var syncProcesses: [UUID: Process] = [:]
    private var backupReceiver: BackupReceiver?
    private var localBackup: LocalBackup?
    private var backupIndex: BackupIndex?
    private var backupIndexID: UUID?
    private var backupRefreshTask: Task<Void, Never>?
    private var backupRetryTask: Task<Void, Never>?
    private var backupRetrySeconds = 1
    private var backupRefreshPending = false
    private var backupFullRefreshPending = false
    @Published private var observedProjects: [UUID: [String: ObservedProject]] = [:]
    private var projectObservations: [String: ProjectObservation] = [:]
    private var localObservations: [String: ObservedProject] = [:]
    private var tagCatchUp = GitHubTagCatchUp()
    private var tagTask: Task<Void, Never>?
    private var observingProjects = false
    private var renameOperation: ProjectRename.Operation?
    @Published private var projectObservationErrors: [String: String] = [:]

    init(executableURL: URL, configuration: AppConfiguration, support: URL, defaults: UserDefaults = .standard) {
        self.executableURL = executableURL
        self.configuration = configuration
        self.support = support
        self.defaults = defaults
        mergedBranchCleanupEnabled = defaults.bool(forKey: "merged-branch-cleanup-enabled")
        globalShortcutEnabled = defaults.object(forKey: "global-shortcut-enabled") as? Bool ?? true
    }

    public convenience init(executableURL: URL) {
        self.init(executableURL: executableURL,
                  configuration: AppConfiguration(root: "", machine: Configuration.defaultMachine),
                  support: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("Portal/Sync", isDirectory: true))
        removeLegacyAgent()
        preserveLegacyConfiguration()
        if let data = try? Data(contentsOf: configURL) {
            if let saved = try? JSONDecoder().decode(AppConfiguration.self, from: data) {
                configuration = saved
            } else if let legacy = try? JSONDecoder().decode(Configuration.self, from: data) {
                configuration.root = legacy.root
                configuration.machine = legacy.machine
            }
        }
        refreshLocalNow()
        do { try loadBackupIndex() } catch { fail(error) }
        if !configuration.hosts.isEmpty {
            isChecking = true
            status = "Checking Hosts"
            Task { await refreshHostIdentities(startAfter: true) }
        } else if isConfigured {
            do { try launchAll() } catch { fail(error) }
        } else {
            status = configuration.backupDestination == nil ? "Add a host" : "Stopped"
        }
        observingProjects = true
        updateProjectObservation()
    }

    public var isConfigured: Bool { !configuration.root.isEmpty }

    private func preserveLegacyConfiguration() {
        let manager = FileManager.default
        guard !manager.fileExists(atPath: configURL.path),
              manager.fileExists(atPath: previousConfigURL.path),
              !manager.fileExists(atPath: legacyConfigURL.path) else { return }
        try? manager.createDirectory(at: support, withIntermediateDirectories: true)
        try? manager.copyItem(at: previousConfigURL, to: legacyConfigURL)
    }

    public var menuLogs: [String] {
        countedEvents(logs).suffix(8).reversed().map { event in
            let count = event.count > 1 ? " ×\(event.count)" : ""
            let limit = 90 - count.count
            let message = event.message.count > limit ? String(event.message.prefix(limit - 1)) + "…" : event.message
            return message + count
        }
    }

    public func snapshot() -> EngineSnapshot {
        EngineSnapshot(configuration: configuration, github: github, globalShortcutEnabled: globalShortcutEnabled,
                       mergedBranchCleanupEnabled: mergedBranchCleanupEnabled,
                       status: status, error: error ?? globalShortcutError ?? projectObservationErrors.sorted(by: { $0.key < $1.key }).first?.value,
                       isChecking: isChecking, isRunning: isRunning, isPaused: isPaused,
                       logs: logs, backupItems: backupItems, backupTransferring: backupTransferring, backupError: backupProgressError ?? backupError,
                       restoringBackup: restoringBackup, placementInProgress: placementInProgress,
                       localProjects: localProjects, remoteProjects: remoteProjects, observedProjects: observedProjects,
                       projectObservationErrors: projectObservationErrors, renameProgress: renameOperation?.progress)
    }

    public func handle(_ command: EngineCommand) async -> EngineReply {
        do {
            if placementInProgress == "rename" {
                switch command {
                case .snapshot, .cancelProjectRename: break
                default:
                    throw EngineControlError.message("Wait for project rename to finish.")
                }
            }
            var collisions: [String] = []
            switch command {
            case .snapshot:
                break
            case .github(let action):
                await githubAction?(action)
            case let .setRoot(root, machine):
                guard configuration.root.isEmpty else {
                    throw EngineControlError.message("The projects folder cannot be changed.")
                }
                let candidate = Configuration(root: root, machine: machine, peer: "local", remoteRoot: root)
                try candidate.validate()
                configuration.root = root
                configuration.machine = machine
                refreshLocal()
            case .pause:
                pause()
            case .resume:
                resume()
            case .refresh:
                refreshLocal()
                await githubAction?(.refresh)
            case let .addHost(peer, root, executable, allowNameCollisions):
                collisions = try await addHost(peer: peer, root: root, executable: executable,
                                               allowNameCollisions: allowNameCollisions)
            case let .renameProject(record):
                try await renameProject(record)
            case let .cancelProjectRename(id):
                if renameOperation?.id == id { renameOperation?.cancel() }
            case let .renameHost(id, name):
                try renameHost(id: id, name: name)
            case .removeHost(let id):
                try removeHost(id)
            case .setBackupDestination(let root):
                try setBackupDestination(root)
            case .chooseBackupHost(let id):
                chooseBackupHost(id)
            case .setSyncCheckouts(let enabled):
                setSyncCheckouts(enabled)
            case .setMergedBranchCleanupEnabled(let enabled):
                defaults.set(enabled, forKey: "merged-branch-cleanup-enabled")
                mergedBranchCleanupEnabled = enabled
            case .setGlobalShortcutEnabled(let enabled):
                defaults.set(enabled, forKey: "global-shortcut-enabled")
                globalShortcutEnabled = enabled
            case let .setPlacement(placement, project, hostID, branch):
                setPlacement(placement, project: project, hostID: hostID, branch: branch)
            case .deleteBackup(let name):
                let root = try configuration.validatedBackupDestination()
                let index = backupIndex
                let remote = root == nil ? try backupControlConfiguration() : nil
                let projectsRoot = expandedRoot
                guard restoringBackup == nil, placementInProgress == nil else {
                    throw EngineControlError.message("Wait for the current project operation to finish.")
                }
                let deletedName = backupItems.first { $0.id == name }?.name
                placementInProgress = "backup-delete"
                defer { placementInProgress = nil }
                try await Task.detached(priority: .userInitiated) {
                    guard try !Repository.discover(in: projectsRoot).contains(where: { try $0.projectID() == name }) else {
                        throw EngineControlError.message("This project still has a local checkout or mirror.")
                    }
                    if let root, let index { try index.delete(name, in: root) }
                    else if let remote { try Runner.deleteBackup(name, configuration: remote) }
                    else { throw EngineControlError.message("The backup destination is unavailable.") }
                }.value
                configuration.folders.removeAll { $0.name == deletedName && !$0.availableLocally && $0.availableHosts.isEmpty }
                try save()
                await refreshBackupItems()?.value
                appendLog("Deleted backup for \(name)")
            case let .restoreBackup(item, backup, hostID):
                restoreBackup(item, snapshot: backup, hostID: hostID)
            case .prepareForTermination:
                shutdown()
            }
            return EngineReply(snapshot: snapshot(), nameCollisions: collisions)
        } catch is CancellationError {
            return EngineReply(snapshot: snapshot(), cancelled: true)
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            return EngineReply(snapshot: snapshot(), error: message)
        }
    }

    public func shutdown() {
        observingProjects = false
        backupRetryTask?.cancel()
        backupRefreshTask?.cancel()
        tagTask?.cancel()
        projectObservations.values.forEach { $0.stop() }
        projectObservations = [:]
        stopProcesses()
        status = "Stopped"
    }

    public func setRoot(_ root: String) {
        guard configuration.root.isEmpty else { return }
        configuration.root = root
        refreshLocal()
    }

    public func pause() {
        guard isConfigured else { return }
        backupRetryTask?.cancel()
        stopProcesses()
        isPaused = true
        status = "Paused"
    }

    public func resume() {
        guard isConfigured else { return }
        isPaused = false
        if backupError != nil { refreshBackupItems() }
        checkGitHubTags()
        do { try launchAll() } catch { fail(error) }
    }

    public func placement(of project: String, on hostID: UUID?) -> ProjectPlacement {
        if let hostID { return remoteProjects[hostID]?[project]?.placement ?? .unknown }
        guard let folder = configuration.folders.first(where: { $0.name == project }), folder.availableLocally else {
            return .notPresent
        }
        return localProjects[project]?.placement ?? .unknown
    }

    private func renameProject(_ request: ProjectRename.Record) async throws {
        guard placementInProgress == nil, restoringBackup == nil else {
            throw EngineControlError.message("Wait for the current project operation to finish.")
        }
        let root = expandedRoot
        let record = ProjectRename.Record(id: request.id, old: request.old, new: request.new, projectID: localProjects[request.old]?.projectID ?? remoteProjects.values.compactMap { $0[request.old]?.projectID }.first,
            previousRenames: try ProjectRename.revision(ProjectRename.records(in: root)))
        try ProjectRename.validate(record)
        let backupRoot = try configuration.validatedBackupDestination()
        let index = backupIndex
        let backup = backupRoot == nil ? try backupControlConfiguration() : nil
        let connections = configuration.hosts.map { host in
            Configuration(root: configuration.root, machine: configuration.machine,
                peer: host.peer, remoteRoot: host.root, remoteExecutable: host.executable,
                remoteMachine: host.machine)
        }
        placementInProgress = "rename"
        let operation = ProjectRename.Operation(id: record.id) { [weak self] in
            Task { @MainActor in self?.objectWillChange.send() }
        }
        renameOperation = operation
        error = nil
        defer { renameOperation = nil; placementInProgress = nil }
        // The durable root guards also cover incoming sessions and other initiating Macs.
        stopProcesses()
        do {
            try await Task.detached(priority: .userInitiated) {
                var targets: [ProjectRename.Target] = []
                if let backupRoot {
                    guard let index else { throw EngineControlError.message("Backup index is unavailable.") }
                    targets.append(.init(name: "Backup: \(backupRoot.path)") { step in
                        try index.rename(record, step: step, in: backupRoot)
                    })
                } else if let backup {
                    targets.append(.init(name: "Backup: \(backup.peer)") { step in
                        try Runner.renameBackup(record, step: step, configuration: backup)
                    })
                }
                targets.append(.init(name: root.path) { step in
                    try ProjectRename.perform(step, record: record, in: root)
                })
                for connection in connections {
                    targets.append(.init(name: "\(connection.peer):\(connection.remoteRoot)") { step in
                        try Runner.renameProject(record, step: step, configuration: connection)
                    })
                }
                try ProjectRename.coordinate(targets, operation: operation)
            }.value
            try configuration.applyRenames()
            try save()
            refreshLocal()
            if !isPaused { try launchAll() }
        } catch is CancellationError {
            if !isPaused { try launchAll() }
            throw CancellationError()
        } catch {
            if operation.progress == .checking {
                if !isPaused { try launchAll() }
                self.error = String(describing: error)
                appendLog("Rename preflight stopped: \(error)")
                throw error
            }
            isPaused = true
            status = "Rename needs attention"
            self.error = String(describing: error)
            appendLog("Rename stopped: \(error)")
            throw error
        }
    }

    public func setPlacement(_ placement: ProjectPlacement, project: String, hostID: UUID?, branch: String? = nil) {
        guard placementInProgress == nil else { return }
        let projectID = hostID.flatMap { remoteProjects[$0]?[project]?.projectID }
            ?? localProjects[project]?.projectID ?? remoteProjects.values.compactMap { $0[project]?.projectID }.first
        if placement == .notPresent {
            let otherPlacements = ([nil] + configuration.hosts.map { Optional($0.id) })
                .filter { id in
                    guard id != hostID, let projectID else { return false }
                    return (id.flatMap { remoteProjects[$0]?[project]?.projectID } ?? (id == nil ? localProjects[project]?.projectID : nil)) == projectID
                }.map { self.placement(of: project, on: $0) }
            let hasOtherCopy = otherPlacements.contains(.checkedOut) || otherPlacements.contains(.mirrored)
            let hasBackup = backupError == nil
                && backupItems.first(where: { $0.projectID == projectID && projectID != nil })?.snapshots.isEmpty == false
            guard hasOtherCopy || hasBackup else {
                error = "A current backup is required before removing the last host copy."
                return
            }
        }
        placementInProgress = hostID?.uuidString ?? "local"
        error = nil
        let root = expandedRoot
        let host = hostID.flatMap { id in configuration.hosts.first(where: { $0.id == id }) }
        let connection = host.map {
            Configuration(root: configuration.root, machine: configuration.machine,
                          peer: $0.peer, remoteRoot: $0.root, remoteExecutable: $0.executable,
                          repositories: [], remoteMachine: $0.machine)
        }
        stopHostProcess(hostID)
        Task {
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    if let connection {
                        return try Runner.setPeerPlacement(placement, repository: project,
                                                           branch: branch, projectID: projectID, configuration: connection)
                    }
                    let repository = try Repository.setPlacement(name: project, in: root, to: placement,
                                                                  branch: branch, projectID: projectID)
                    return PeerProject(name: project, placement: placement == .notPresent ? .notPresent : repository.placement, projectID: projectID,
                                       defaultBranch: placement == .notPresent ? nil : repository.defaultBranch,
                                       githubRepositories: placement == .notPresent ? nil : repository.githubRepositories,
                                       workingChanges: placement == .notPresent ? nil : (try? repository.workingChanges()),
                                       branchTips: placement == .notPresent ? nil : (try? repository.branchTips()))
                }.value
                updatePlacement(result, hostID: hostID)
                try save()
                if placement == .notPresent {
                    let index = backupIndex
                    let backup = try backupControlConfiguration()
                    let machine = configuration.machine
                    try await Task.detached(priority: .userInitiated) {
                        guard index != nil || backup != nil else { return }
                        let names: [String]
                        let sourceMachine: String
                        if let connection {
                            let inspection = try Runner.inspectPeer(connection)
                            names = inspection.projects?.compactMap(\.projectID) ?? []
                            sourceMachine = inspection.machine
                        } else {
                            names = try Repository.discover(in: root).map { try $0.projectID() }
                            sourceMachine = machine
                        }
                        if let index { try index.replaceCatalog(machine: sourceMachine, repositories: names) }
                        else if let backup {
                            try Runner.replaceBackupCatalog(machine: sourceMachine, repositories: names,
                                                            configuration: backup)
                        }
                    }.value
                    await refreshBackupItems()?.value
                }
                placementInProgress = nil
                try startHostProcess(hostID)
            } catch {
                placementInProgress = nil
                try? startHostProcess(hostID)
                fail(error)
            }
        }
    }


    public func setBackupDestination(_ root: String) throws {
        guard configuration.backupDestination == nil, configuration.backup == nil else { return }
        configuration.backupDestination = BackupDestinationConfiguration(root: root)
        try save()
        try loadBackupIndex()
        if isRunning { restartIfRunning() }
        else if isConfigured && !isPaused { try launchAll() }
    }

    public func restoreBackup(_ item: BackupItem, snapshot: BackupSnapshot, hostID: UUID? = nil) {
        guard item.projectID != nil, item.projectID == snapshot.projectID else {
            error = "The backup identity changed; refresh before restoring."
            return
        }
        guard placementInProgress == nil, restoringBackup == nil else { return }
        do {
            let host = hostID.flatMap { id in configuration.hosts.first { $0.id == id } }
            guard hostID == nil || host != nil else {
                throw SyncError.invalidConfiguration("The restore destination is no longer configured.")
            }
            let connection = host.map {
                Configuration(root: configuration.root, machine: configuration.machine,
                              peer: $0.peer, remoteRoot: $0.root, remoteExecutable: $0.executable,
                              repositories: [], remoteMachine: $0.machine)
            }
            let destinationName = host?.name ?? "this Mac"
            let backupRoot = try configuration.validatedBackupDestination()
            let index = backupIndex
            let remote = backupRoot == nil ? try backupControlConfiguration() : nil
            guard (backupRoot != nil && index != nil) || remote != nil else { return }
            let projectsRoot = expandedRoot
            let machine = host?.machine ?? configuration.machine
            error = nil
            restoringBackup = item.name
            placementInProgress = hostID?.uuidString ?? "local"
            status = "Bringing \(item.name) to \(destinationName)"
            Task {
                do {
                    let (_, restored) = try await Task.detached(priority: .userInitiated) {
                        var restored: PeerProject?
                        if let connection {
                            let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("portal-restore-\(UUID())")
                            try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false,
                                                                    attributes: [.posixPermissions: 0o700])
                            defer { try? FileManager.default.removeItem(at: temporary) }
                            let bundle = temporary.appendingPathComponent("snapshot.bundle")
                            if let backupRoot {
                                try BackupIndex.exportBundle(item.id, snapshotID: snapshot.id, from: backupRoot, to: bundle)
                            } else if let remote {
                                try Runner.exportBackup(item.id, snapshot: snapshot, configuration: remote, to: bundle)
                            }
                            restored = try Runner.restorePeerBackup(item.name, snapshot: snapshot, bundle: bundle,
                                                                    configuration: connection)
                        } else if let backupRoot {
                            try BackupIndex.restore(item.id, snapshotID: snapshot.id,
                                                    from: backupRoot, to: projectsRoot, destinationName: item.name)
                        } else if let remote {
                            try Runner.restoreBackup(item.name, snapshot: snapshot,
                                                     configuration: remote, to: projectsRoot)
                        }
                        let names = try connection.map { try Runner.inspectPeer($0).projects?.compactMap(\.projectID) ?? [] }
                            ?? Repository.discover(in: projectsRoot).map { try $0.projectID() }
                        if let index { try index.replaceCatalog(machine: machine, repositories: names) }
                        else if let remote {
                            try Runner.replaceBackupCatalog(machine: machine, repositories: names,
                                                            configuration: remote)
                        }
                        return (names, restored)
                    }.value
                    if let restored { updatePlacement(restored, hostID: hostID) }
                    else { try configuration.discoverLocal(Repository.discover(in: projectsRoot).map(\.name)) }
                    try save()
                    restartIfRunning()
                    restoringBackup = nil
                    placementInProgress = nil
                    status = isRunning ? "Standing By" : "Stopped"
                    refreshBackupItems()
                    appendLog("Brought \(item.name) to \(destinationName) from \(snapshot.machine)")
                } catch {
                    restoringBackup = nil
                    placementInProgress = nil
                    fail(error)
                }
            }
        } catch { fail(error) }
    }


    public func refreshLocal() {
        refreshBackupItems(refresh: true)
        guard !configuration.root.isEmpty else { return }
        isChecking = true
        error = nil
        Task {
            do {
                try await discoverLocalProjects(priority: .userInitiated)
                isChecking = false
                error = nil
                try save()
                restartIfRunning()
            } catch { fail(error) }
        }
    }


    public func addHost(peer: String, root: String, executable: String,
                        allowNameCollisions: Bool) async throws -> [String] {
        guard !isChecking else { throw EngineControlError.message("Portal is already checking hosts.") }
        let probe = Configuration(root: configuration.root, machine: configuration.machine,
                                  peer: peer, remoteRoot: root, remoteExecutable: executable,
                                  repositories: [])
        try probe.validate()
        isChecking = true
        status = "Checking Host"
        defer { isChecking = false }
        let inspection = try await Task.detached(priority: .userInitiated) {
            try Runner.inspectPeer(probe)
        }.value
        var candidate = configuration
        let host = SyncHost(machine: inspection.machine, peer: probe.peer,
                            root: probe.remoteRoot, executable: probe.remoteExecutable, hardware: inspection.hardware)
        let collisions = try candidate.addHost(host, repositories: inspection.repositories)
        if !collisions.isEmpty && !allowNameCollisions {
            status = "Confirmation required"
            return collisions
        }
        try apply(candidate)
        recordInspection(inspection, hostID: host.id, knownProjects: candidate.folders.map(\.name))
        status = isRunning ? "Standing By" : "Stopped"
        return []
    }

    public func renameHost(id: UUID, name: String) throws {
        try configuration.renameHost(id, name: name)
        try save()
        restartIfRunning()
    }

    public func removeHost(_ id: UUID) throws {
        if configuration.backup?.hostID == id {
            throw EngineControlError.message("This host owns the backup destination and cannot be removed.")
        }
        let soleProjects = configuration.folders.filter {
            !$0.availableLocally && $0.availableHosts == [id]
        }.map(\.name)
        if !soleProjects.isEmpty {
            throw EngineControlError.message(
                "This host is the only active location for: \(soleProjects.joined(separator: ", "))."
            )
        }
        configuration.removeHost(id)
        remoteProjects.removeValue(forKey: id)
        try save()
        restartIfRunning()
        if !isRunning {
            status = configuration.hosts.isEmpty && configuration.backupDestination == nil ? "Add a host" : "Stopped"
        }
    }

    public func chooseBackupHost(_ hostID: UUID) {
        guard configuration.backup == nil, configuration.backupDestination == nil else { return }
        configuration.backup = BackupConfiguration(hostID: hostID)
        configurationChanged()
        refreshBackupItems()
    }

    public func setSyncCheckouts(_ enabled: Bool) {
        configuration.syncCheckouts = enabled
        configurationChanged()
    }

    private func apply(_ candidate: AppConfiguration) throws {
        configuration = candidate
        error = nil
        try save()
        if !isPaused {
            stopProcesses()
            try launchAll()
        }
    }

    private func configurationChanged() {
        do {
            try save()
            if isRunning { restartIfRunning() }
            else if isConfigured && !isPaused { try launchAll() }
        } catch { fail(error) }
    }

    private func save() throws {
        try configuration.applyRenames()
        guard FileManager.default.fileExists(atPath: expandedRoot.path) else {
            throw SyncError.invalidConfiguration("Source folder does not exist: \(configuration.root)")
        }
        _ = try configuration.backupHost()
        _ = try configuration.validatedBackupDestination()
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(configuration).write(to: configURL, options: .atomic)
        updateProjectObservation()
    }

    private func restartIfRunning() {
        guard isRunning else { return }
        stopProcesses()
        do { try launchAll() } catch { fail(error) }
    }

    private func updatePlacement(_ project: PeerProject, hostID: UUID?) {
        if let hostID {
            remoteProjects[hostID, default: [:]][project.name] = project
        } else {
            localProjects[project.name] = project
        }
        if !configuration.folders.contains(where: { $0.name == project.name }) {
            configuration.folders.append(SyncFolder(name: project.name))
        }
        guard let index = configuration.folders.firstIndex(where: { $0.name == project.name }) else { return }
        let present = project.placement == .checkedOut || project.placement == .mirrored
        if let hostID {
            if present {
                configuration.folders[index].hosts.insert(hostID)
                configuration.folders[index].availableHosts.insert(hostID)
            } else {
                configuration.folders[index].hosts.remove(hostID)
                configuration.folders[index].availableHosts.remove(hostID)
            }
        } else {
            configuration.folders[index].isLocal = present
            configuration.folders[index].availableLocally = present
        }
        configuration.folders.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func stopHostProcess(_ hostID: UUID?) {
        guard let hostID else { stopProcesses(); return }
        guard let process = syncProcesses.removeValue(forKey: hostID) else { return }
        process.terminationHandler = nil
        if process.isRunning { process.terminate(); process.waitUntilExit() }
    }

    private func startHostProcess(_ hostID: UUID?) throws {
        guard !isPaused else { return }
        guard let hostID else { try launchAll(); return }
        guard let host = configuration.hosts.first(where: { $0.id == hostID }) else { return }
        let repositories = configuration.repositories(for: host.id)
        guard !repositories.isEmpty else { return }
        let helper = executableURL
        let connection = Configuration(root: configuration.root, machine: configuration.machine,
                                       peer: host.peer, remoteRoot: host.root,
                                       remoteExecutable: host.executable, repositories: repositories,
                                       remoteMachine: host.machine, remoteDisplayName: host.name,
                                       syncCheckouts: configuration.syncCheckouts)
        try connection.validate()
        try launch(connection, id: host.id, name: host.name, helper: helper)
        isRunning = true
        status = "Standing By"
    }

    private func launchAll() throws {
        try configuration.applyRenames()
        guard syncProcesses.isEmpty, backupReceiver == nil, localBackup == nil else { return }
        let helper = executableURL
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        do {
            if let destination = try configuration.validatedBackupDestination(),
               let destinationConfiguration = configuration.backupDestination {
                try Runner.prepareBackup(at: destination)
                let index = try backupIndex(for: destinationConfiguration.id)
                _ = try index.items(in: destination)
                let catalogChanged = { [weak self] in
                    _ = Task { @MainActor [weak self] in self?.refreshBackupItems() }
                }
                let receiver = try BackupReceiver(
                    root: destination, machine: configuration.machine,
                    stateURL: support.appendingPathComponent(
                        "backup-receiver-\(destinationConfiguration.id.uuidString).json"
                    ),
                    index: index, onCatalog: catalogChanged,
                    logger: { [weak self] message in
                        Task { @MainActor [weak self] in self?.appendLog("Backup receiver: \(message)") }
                    },
                    onStopped: { [weak self] id in
                        Task { @MainActor [weak self] in
                            guard let self, self.backupReceiver?.id == id else { return }
                            self.backupReceiver = nil
                            self.isRunning = !self.syncProcesses.isEmpty || self.localBackup != nil
                            if !self.isRunning { self.status = "Stopped" }
                        }
                    }
                )
                receiver.start()
                backupReceiver = receiver
                appendLog("Accepting backups into \(destination.path)")

                let backup = LocalBackup(
                    source: expandedRoot, destination: destination, machine: configuration.machine,
                    stateURL: support.appendingPathComponent(
                        "backup-source-\(destinationConfiguration.id.uuidString).json"
                    ),
                    index: index, onCatalog: catalogChanged,
                    progress: { [weak self] event in
                        Task { @MainActor [weak self] in self?.recordBackupProgress(event) }
                    },
                    logger: { [weak self] message in
                        Task { @MainActor [weak self] in self?.appendLog("Local backup: \(message)") }
                    },
                    onStopped: { [weak self] id in
                        Task { @MainActor [weak self] in
                            guard let self, self.localBackup?.id == id else { return }
                            self.localBackup = nil
                            self.backupTransferring.removeAll()
                            self.isRunning = !self.syncProcesses.isEmpty || self.backupReceiver != nil
                            if !self.isRunning { self.status = "Stopped" }
                        }
                    }
                )
                backup.start()
                localBackup = backup
                appendLog("Backing up this Mac into \(destination.path)")
            }
            for host in configuration.hosts {
                let repositories = configuration.repositories(for: host.id)
                guard !repositories.isEmpty else { continue }
                let connection = Configuration(root: configuration.root, machine: configuration.machine,
                                               peer: host.peer, remoteRoot: host.root,
                                               remoteExecutable: host.executable, repositories: repositories,
                                               remoteMachine: host.machine, remoteDisplayName: host.name,
                                               syncCheckouts: configuration.syncCheckouts, appliedRenames: configuration.appliedRenames)
                try connection.validate()
                try launch(connection, id: host.id, name: host.name, helper: helper)
            }
            if let backup = configuration.backup, let host = try configuration.backupHost() {
                let connection = Configuration(
                    root: configuration.root, machine: configuration.machine,
                    peer: host.peer, remoteRoot: "", remoteExecutable: host.executable,
                    remoteMachine: host.machine, remoteDisplayName: host.name,
                    remoteReceiveOnly: true
                )
                try connection.validate()
                try launch(connection, id: backup.id, name: "Backup on \(host.name)", helper: helper)
            }
        } catch {
            stopProcesses()
            throw error
        }
        isRunning = !syncProcesses.isEmpty || backupReceiver != nil || localBackup != nil
        error = nil
        status = isRunning ? "Standing By" : "No folders selected"
    }

    private func launch(_ configuration: Configuration, id: UUID, name: String, helper: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let connectionURL = support.appendingPathComponent("connection-\(id.uuidString).json")
        let stateURL = support.appendingPathComponent("state-\(id.uuidString).json")
        try encoder.encode(configuration).write(to: connectionURL, options: .atomic)

        let process = Process(), output = Pipe()
        process.executableURL = helper
        process.arguments = ["run", "--config", connectionURL.path, "--state", stateURL.path]
        let progress = configuration.remoteReceiveOnly == true ? Pipe() : nil
        if let progress {
            process.arguments! += ["--backup-progress-version", String(BackupProgress.version)]
            process.standardOutput = progress
        } else { process.standardOutput = FileHandle.nullDevice }
        process.standardError = output
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            Task { @MainActor [weak self] in self?.appendLogs(data, host: name) }
        }
        process.terminationHandler = { [weak self] process in
            Task { @MainActor in
                guard let self, self.syncProcesses[id] === process else { return }
                output.fileHandleForReading.readabilityHandler = nil
                self.syncProcesses.removeValue(forKey: id)
                if self.configuration.backup?.id == id {
                    self.backupTransferring.removeAll()
                    self.backupProgressError = "Backup helper stopped"
                }
                self.isRunning = !self.syncProcesses.isEmpty || self.backupReceiver != nil || self.localBackup != nil
                if process.terminationStatus != 0 {
                    self.appendLog("\(name): portald exited with status \(process.terminationStatus)")
                }
                if !self.isRunning { self.status = "Stopped" }
            }
        }
        try process.run()
        syncProcesses[id] = process
        if let progress {
            try? progress.fileHandleForWriting.close()
            DispatchQueue.global(qos: .utility).async { [weak self] in
                do {
                    while true {
                        let event = try BackupControlConnection.receive(BackupProgress.self,
                            from: progress.fileHandleForReading).checked()
                        DispatchQueue.main.async { [weak self] in
                            guard let self, self.syncProcesses[id] === process else { return }
                            self.recordBackupProgress(event)
                        }
                    }
                } catch {
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.syncProcesses[id] === process else { return }
                        self.recordBackupProgress(BackupProgress(phase: .failed, failure: String(describing: error)))
                    }
                }
            }
        }
        appendLog("Started \(name)")
    }

    private var logBuffers: [String: Data] = [:]

    func appendLogs(_ data: Data, host: String) {
        logBuffers[host, default: Data()].append(data)
        guard let boundary = logBuffers[host]?.lastIndex(of: 10) else { return }
        let complete = logBuffers[host]!.prefix(through: boundary)
        logBuffers[host] = Data(logBuffers[host]!.dropFirst(boundary + 1))
        String(decoding: complete, as: UTF8.self)
            .split(whereSeparator: \.isNewline)
            .map { $0.hasPrefix("[portald] ") ? $0.dropFirst("[portald] ".count) : $0[...] }
            .forEach { line in
                appendLog(line.contains(" → ") || line.contains(" ← ") ? String(line) : "\(host): \(line)")
            }
    }

    func recordBackupProgress(_ event: BackupProgress) {
        if event.phase == .failed {
            guard !backupTransferring.isEmpty || backupProgressError != event.failure else { return }
            backupProgressError = event.failure
            backupTransferring.removeAll()
        } else if let project = event.project {
            let transferring = event.phase == .transferring
            guard backupTransferring[project] != transferring || backupProgressError != nil else { return }
            backupProgressError = nil
            backupTransferring[project] = transferring
        }
    }

    private func appendLog(_ line: String) {
        logs.append(line)
        if logs.count > 100 { logs.removeFirst(logs.count - 100) }
    }

    private func stopProcesses() {
        backupProgressError = nil
        backupTransferring.removeAll()
        logBuffers.removeAll()
        localBackup?.stop()
        localBackup = nil
        backupReceiver?.stop()
        backupReceiver = nil
        let processes = Array(syncProcesses.values)
        syncProcesses.removeAll()
        for process in processes {
            process.terminationHandler = nil
            if process.isRunning { process.terminate(); process.waitUntilExit() }
        }
        isRunning = false
    }

    private func fail(_ error: Error) {
        isChecking = false
        restoringBackup = nil
        self.error = String(describing: error)
        status = isRunning ? "Standing By" : "Stopped"
        appendLog("Error: \(error)")
    }

    private func refreshLocalNow() {
        guard !configuration.root.isEmpty else { return }
        let root = URL(fileURLWithPath: NSString(string: configuration.root).expandingTildeInPath)
        if let repositories = try? Repository.discover(in: root) {
            try? configuration.discoverLocal(repositories.map(\.name))
            localProjects = Dictionary(uniqueKeysWithValues: repositories.map {
                ($0.name, PeerProject(name: $0.name, placement: .unknown, projectID: try? $0.projectID()))
            })
        }
    }

    public func refreshProjectStatuses() async {
        guard isConfigured else { return }
        do {
            try await discoverLocalProjects(priority: .utility)
        } catch {
            projectStatuses = localProjects.mapValues { _ in "Status unavailable" }
        }
    }

    private func discoverLocalProjects(priority: TaskPriority) async throws {
        let root = expandedRoot
        let (projects, statuses) = try await Task.detached(priority: priority) {
            let repositories = try Repository.discover(in: root)
            let projects = try repositories.map {
                PeerProject(name: $0.name, placement: $0.placement, projectID: try $0.projectID(), defaultBranch: $0.defaultBranch, githubRepositories: $0.githubRepositories,
                            workingChanges: try? $0.workingChanges(), branchTips: try? $0.branchTips())
            }
            let statuses = Dictionary(uniqueKeysWithValues: repositories.map {
                ($0.name, (try? $0.shortStatus()) ?? "Status unavailable")
            })
            return (projects, statuses)
        }.value
        try Task.checkCancellation()
        var updated = configuration
        try updated.discoverLocal(projects.map(\.name))
        if configuration != updated { configuration = updated }
        let local = Dictionary(uniqueKeysWithValues: projects.map { ($0.name, $0) })
        if localProjects != local { localProjects = local }
        if projectStatuses != statuses { projectStatuses = statuses }
    }

    private func refreshHostIdentities(startAfter: Bool) async {
        for host in configuration.hosts {
            let probe = Configuration(root: configuration.root, machine: configuration.machine,
                                      peer: host.peer, remoteRoot: host.root,
                                      remoteExecutable: host.executable, repositories: [])
            if let inspection = try? await Task.detached(priority: .userInitiated, operation: {
                try Runner.inspectPeer(probe)
            }).value {
                try? configuration.updateHostIdentity(host.id, machine: inspection.machine)
                recordInspection(inspection, hostID: host.id,
                                 knownProjects: configuration.folders.map(\.name))
            }
        }
        try? await discoverLocalProjects(priority: .utility)
        isChecking = false
        try? save()
        if startAfter {
            do { try launchAll() } catch { fail(error) }
        } else {
            status = configuration.hosts.isEmpty && configuration.backupDestination == nil ? "Add a host" : "Stopped"
        }
    }

    private func updateProjectObservation() {
        guard observingProjects, isConfigured else { return }
        let keys = Set(["local"] + configuration.hosts.map { $0.id.uuidString })
        for key in Array(projectObservations.keys) where !keys.contains(key) {
            projectObservations.removeValue(forKey: key)?.stop()
            projectObservationErrors[key] = nil
            if let id = UUID(uuidString: key) { observedProjects[id] = nil }
        }
        let root = expandedRoot.path
        let executable = executableURL
        observeProjects(key: "local", identity: [root, executable.path], makeProcess: {
            let process = Process()
            process.executableURL = executable
            process.arguments = ["watch-projects", "--root", root, "--watch-version", String(ProjectChange.currentVersion)]
            return process
        }, hostID: nil)
        for host in configuration.hosts {
            let probe = Configuration(root: configuration.root, machine: configuration.machine,
                peer: host.peer, remoteRoot: host.root, remoteExecutable: host.executable, repositories: [])
            observeProjects(key: host.id.uuidString, identity: [host.peer, host.root, host.executable],
                makeProcess: { try Runner.projectWatchProcess(probe) }, hostID: host.id)
        }
    }

    private func observeProjects(key: String, identity: [String], makeProcess: @escaping () throws -> Process, hostID: UUID?) {
        guard projectObservations[key]?.identity != identity else { return }
        projectObservations.removeValue(forKey: key)?.stop()
        projectObservations[key] = ProjectObservation(identity: identity, makeProcess: makeProcess,
            changed: { [weak self] change in
                if self?.projectObservationErrors[key] != nil { self?.projectObservationErrors[key] = nil }
                try await self?.projectsChanged(change, hostID: hostID)
            },
            failed: { [weak self] message in
                if self?.projectObservationErrors[key] != message { self?.projectObservationErrors[key] = message }
            })
    }

    private func projectsChanged(_ change: ProjectChange, hostID: UUID?) async throws {
        guard placementInProgress != "rename" else { return }
        let renames = try ProjectRename.records(in: expandedRoot)
        guard try ProjectRename.revision(renames) == change.namingRevision else {
            throw SyncError.invalidConfiguration("Project naming history differs; reconcile rename journals before observing this host.")
        }
        let original = configuration
        try configuration.applyRenames()
        let projects = change.projects.values.map(\.project).sorted { $0.name < $1.name }
        if let hostID {
            guard let host = configuration.hosts.first(where: { $0.id == hostID }) else { return }
            let inspection = PeerInspection(version: SyncProtocol.version, machine: host.machine,
                repositories: projects.map(\.name), projects: projects, namingRevision: change.namingRevision)
            recordInspection(inspection, hostID: hostID, knownProjects: configuration.folders.map(\.name))
            if observedProjects[hostID] != change.projects { observedProjects[hostID] = change.projects }
        } else {
            var updated = configuration
            try updated.discoverLocal(projects.map(\.name))
            if configuration != updated { configuration = updated }
            localObservations = change.projects
            let local = change.projects.mapValues(\.project)
            let statuses = change.projects.mapValues(\.status)
            if localProjects != local { localProjects = local }
            if projectStatuses != statuses { projectStatuses = statuses }
        }
        if configuration != original {
            try save()
            restartIfRunning()
        }
        if hostID == nil { checkGitHubTags() }
        refreshBackupItems()
    }

    private func checkGitHubTags() {
        guard observingProjects, !isPaused, tagTask == nil, !localObservations.isEmpty else { return }
        let requests = tagCatchUp.requests(local: localObservations)
        guard !requests.isEmpty else { return }
        tagTask = Task {
            defer {
                tagTask = nil
                // A snapshot may have arrived during a fetch.
                checkGitHubTags()
            }
            for target in requests {
                let repository = Repository(name: target.name, url: expandedRoot.appendingPathComponent(target.name))
                for attempt in 0...1 {
                    guard !isPaused, !Task.isCancelled else {
                        tagCatchUp = GitHubTagCatchUp()
                        return
                    }
                    let peers = configuration.hosts.map(\.machine) + [configuration.machine]
                    do {
                        try await Task.detached(priority: .utility) {
                            try repository.catchUpGitHubTags(repository: target.repository, projectID: target.id,
                                                           peerMachines: peers)
                        }.value
                        break
                    } catch {
                        if attempt == 0 { try? await Task.sleep(for: .seconds(10)) }
                        else { appendLog("GitHub tag catch-up failed for \(target.name). Check origin access and tag conflicts.") }
                    }
                }
            }
        }
    }

    private func recordInspection(_ inspection: PeerInspection, hostID: UUID,
                                  knownProjects: [String]) {
        guard let revision = try? ProjectRename.revision(ProjectRename.records(in: expandedRoot)),
              inspection.namingRevision == revision else { return }
        var configuration = self.configuration
        if let hardware = inspection.hardware,
           let index = configuration.hosts.firstIndex(where: { $0.id == hostID }) {
            configuration.hosts[index].hardware = hardware
        }
        let reported = inspection.projects ?? inspection.repositories.map {
            PeerProject(name: $0, placement: .unknown)
        }
        var states = Dictionary(uniqueKeysWithValues: reported.map { ($0.name, $0) })
        for name in knownProjects where states[name] == nil {
            states[name] = PeerProject(name: name, placement: .notPresent)
        }
        if remoteProjects[hostID] != states { remoteProjects[hostID] = states }
        let present = Set(inspection.repositories)
        for index in configuration.folders.indices {
            if present.contains(configuration.folders[index].name) {
                configuration.folders[index].hosts.insert(hostID)
                configuration.folders[index].availableHosts.insert(hostID)
            } else {
                configuration.folders[index].hosts.remove(hostID)
                configuration.folders[index].availableHosts.remove(hostID)
            }
        }
        for project in reported where !configuration.folders.contains(where: { $0.name == project.name }) {
            configuration.folders.append(SyncFolder(name: project.name, hosts: [hostID], availableHosts: [hostID]))
        }
        configuration.folders.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        if self.configuration != configuration { self.configuration = configuration }
    }

    private var expandedRoot: URL {
        URL(fileURLWithPath: NSString(string: configuration.root).expandingTildeInPath).standardizedFileURL
    }

    func loadBackupIndex() throws {
        guard let destination = configuration.backupDestination else {
            backupIndex = nil
            backupIndexID = nil
            refreshBackupItems()
            return
        }
        _ = try backupIndex(for: destination.id)
        refreshBackupItems()
    }

    private func backupIndex(for id: UUID) throws -> BackupIndex {
        if backupIndexID == id, let backupIndex { return backupIndex }
        let index = try BackupIndex(url: support.appendingPathComponent("backup-index-\(id.uuidString).json"))
        backupIndex = index
        backupIndexID = id
        return index
    }

    @discardableResult
    func refreshBackupItems(refresh: Bool = false) -> Task<Void, Never>? {
        backupFullRefreshPending = backupFullRefreshPending || refresh
        if let backupRefreshTask {
            backupRefreshPending = true
            return backupRefreshTask
        }
        backupRetryTask?.cancel()
        backupRetryTask = nil
        backupRefreshTask = Task { [self] in
            defer { backupRefreshTask = nil }
            repeat {
                backupRefreshPending = false
                let refresh = backupFullRefreshPending
                backupFullRefreshPending = false
                let index = backupIndex
                let root = try? configuration.validatedBackupDestination()
                let remote = root == nil ? try? backupControlConfiguration() : nil
                do {
                    let items = try await Task.detached(priority: .utility) {
                        if let index, let root { return try index.items(in: root, refresh: refresh) }
                        if let remote { return try Runner.backupItems(remote, refresh: refresh) }
                        return []
                    }.value
                    // Publish slow scans even when another refresh arrived while reading.
                    backupItems = items
                    backupError = nil
                    backupRetrySeconds = 1
                } catch {
                    backupError = String(describing: error)
                }
            } while backupRefreshPending && !Task.isCancelled

            // The backup receiver can still be starting when the first inventory
            // request arrives. Replication reconnects independently of this scan.
            guard backupError != nil, !Task.isCancelled, !isPaused else { return }
            let delay = backupRetrySeconds
            backupRetrySeconds = min(delay * 2, 60)
            backupRetryTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, let self, !self.isPaused else { return }
                self.backupRetryTask = nil
                self.refreshBackupItems()
            }
        }
        return backupRefreshTask
    }

    /// Called only for authenticated relay merge work. False leaves the relay work pending.
    func cleanMergedBranch(_ merge: MergedBranch) async throws -> Bool {
        guard mergedBranchCleanupEnabled, isConfigured, !isPaused else { return false }
        let root = expandedRoot, machine = configuration.machine
        let local = configuration.backupDestination != nil
        let remote = local ? nil : try backupControlConfiguration()
        let repositories = try await Task.detached(priority: .utility) {
            try Repository.discover(in: root)
        }.value
        var finished = true
        for repository in repositories {
            try Task.checkCancellation()
            guard mergedBranchCleanupEnabled, !isPaused else { return false }
            let eligibility = try await Task.detached(priority: .utility) {
                try repository.mergedBranchEligibility(merge)
            }.value
            if eligibility == .skipped { continue }
            if eligibility == .deferred { finished = false; continue }
            guard local || remote != nil else { finished = false; continue }
            let backup = try await Task.detached(priority: .utility) {
                try repository.mergedBranchBackup(merge, machine: machine)
            }.value
            let receipt = try await Task.detached(priority: .utility) {
                if let remote { return try Runner.retainMergedBranch(backup, configuration: remote) }
                return try Runner.retainMergedBranchLocally(backup)
            }.value
            try Task.checkCancellation()
            guard mergedBranchCleanupEnabled, !isPaused else { return false }
            guard expandedRoot == root, configuration.machine == machine else { return false }
            let result = try await Task.detached(priority: .utility) {
                try repository.deleteMergedBranch(backup, receipt: receipt)
            }.value
            if result == .deferred { finished = false }
            if result == .eligible { appendLog("Backed up and deleted merged branch \(repository.name)/\(merge.branch)") }
        }
        return finished
    }

    private func backupControlConfiguration() throws -> Configuration? {
        guard let host = try configuration.backupHost() else { return nil }
        return Configuration(root: configuration.root, machine: configuration.machine,
                             peer: host.peer, remoteRoot: "", remoteExecutable: host.executable,
                             remoteMachine: host.machine, remoteDisplayName: host.name, remoteReceiveOnly: true)
    }

    private func removeLegacyAgent() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = ["bootout", "gui/\(getuid())/\(label)"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
        process.waitUntilExit()
        try? FileManager.default.removeItem(at: legacyAgentURL)
    }

private final class LocalBackup: @unchecked Sendable {
    let id = UUID()
    private let source: URL
    private let destination: URL
    private let machine: String
    private let stateURL: URL
    private let index: BackupIndex
    private let onCatalog: () -> Void
    private let progress: (BackupProgress) -> Void
    private let logger: (String) -> Void
    private let onStopped: (UUID) -> Void
    private let queue = DispatchQueue(label: "portal.local-backup")
    private let lock = NSLock()
    private var stopped = false

    init(source: URL, destination: URL, machine: String, stateURL: URL,
         index: BackupIndex, onCatalog: @escaping () -> Void,
         progress: @escaping (BackupProgress) -> Void,
         logger: @escaping (String) -> Void, onStopped: @escaping (UUID) -> Void) {
        self.source = source
        self.destination = destination
        self.machine = machine
        self.stateURL = stateURL
        self.index = index
        self.onCatalog = onCatalog
        self.progress = progress
        self.logger = logger
        self.onStopped = onStopped
    }

    func start() {
        queue.async { [self] in run() }
    }

    func stop() {
        lock.lock(); stopped = true; lock.unlock()
    }

    private func run() {
        defer { onStopped(id) }
        while !isStopped {
            do {
                let watcher = try Watcher(root: source, repositories: [])
                var full = true
                while !isStopped {
                    do {
                        let sourceAccess = try ProjectAccess(root: source)
                        let destinationAccess = try ProjectAccess(root: destination)
                        try watcher.add(Repository.discover(in: source))
                        let repositories = try OneShot.sync(
                            sourceRoot: source, destinationRoot: destination,
                            machine: machine, stateURL: stateURL, full: full, bareDestination: true,
                            repositoryObserver: { [index, destination] name in index.invalidate(name, in: destination) },
                            backupProgress: progress
                        )
                        full = false
                        try index.replaceCatalog(machine: machine, repositories: repositories)
                        withExtendedLifetime((sourceAccess, destinationAccess)) {}
                    }
                    onCatalog()
                    guard !isStopped else { return }
                    logger("this Mac is up to date")
                    while !isStopped, try !watcher.wait() {}
                }
            } catch {
                if !isStopped {
                    progress(BackupProgress(phase: .failed, failure: String(describing: error)))
                    logger("retrying after: \(error)")
                }
                for _ in 0..<5 where !isStopped { Thread.sleep(forTimeInterval: 1) }
            }
        }
    }

    private var isStopped: Bool {
        lock.lock(); defer { lock.unlock() }
        return stopped
    }
}

private final class BackupReceiver: @unchecked Sendable {
    let id = UUID()
    private let root: URL
    private let machine: String
    private let stateURL: URL
    private let index: BackupIndex
    private let onCatalog: () -> Void
    private let logger: (String) -> Void
    private let onStopped: (UUID) -> Void
    private let listener: LocalBackupListener
    private let controlListener: LocalBackupListener
    private let queue = DispatchQueue(label: "portal.backup-receiver")
    private let controlQueue = DispatchQueue(label: "portal.backup-control")
    private let lock = NSLock()
    private var activeConnection: FileHandle?
    private var stopped = false

    init(root: URL, machine: String, stateURL: URL,
         index: BackupIndex, onCatalog: @escaping () -> Void,
         logger: @escaping (String) -> Void, onStopped: @escaping (UUID) -> Void) throws {
        self.root = root
        self.machine = machine
        self.stateURL = stateURL
        self.index = index
        self.onCatalog = onCatalog
        self.logger = logger
        self.onStopped = onStopped
        listener = try LocalBackupListener()
        controlListener = try LocalBackupListener(url: LocalBackupTransport.controlSocketURL)
    }

    func start() {
        queue.async { [self] in run() }
        controlQueue.async { [self] in runControl() }
    }

    func stop() {
        lock.lock()
        guard !stopped else { lock.unlock(); return }
        stopped = true
        let connection = activeConnection
        lock.unlock()
        listener.close()
        controlListener.close()
        try? connection?.close()
    }

    private func run() {
        defer { stop(); onStopped(id) }
        while !isStopped {
            do {
                let connection = try listener.accept()
                let mode = try LocalBackupTransport.mode(from: connection)
                if mode == LocalBackupTransport.check {
                    try? connection.close()
                    continue
                }
                guard mode == LocalBackupTransport.session else {
                    try? connection.close()
                    throw SyncError.invalidProtocol("Unknown local backup request")
                }
                lock.lock(); activeConnection = connection; lock.unlock()
                do {
                    try Runner.serve(root: root, machine: machine, stateURL: stateURL,
                                     receiveOnly: true,
                                     catalogObserver: { [index, onCatalog] machine, repositories in
                                         try index.replaceCatalog(machine: machine, repositories: repositories)
                                         onCatalog()
                                     },
                                     repositoryObserver: { [index, root, onCatalog] name in
                                         index.invalidate(name, in: root)
                                         onCatalog()
                                     },
                                     input: connection, output: connection,
                                     logger: logger)
                } catch {
                    if !isStopped { logger("session ended: \(error)") }
                }
                try? connection.close()
                lock.lock(); activeConnection = nil; lock.unlock()
                if !isStopped { try Runner.prepareBackup(at: root) }
            } catch {
                if !isStopped { logger("stopped: \(error)") }
                return
            }
        }
    }

    private var isStopped: Bool {
        lock.lock(); defer { lock.unlock() }
        return stopped
    }

    private func runControl() {
        while !isStopped {
            do {
                let connection = try controlListener.accept()
                defer { try? connection.close() }
                let mode = try LocalBackupTransport.mode(from: connection)
                guard mode == LocalBackupTransport.session else {
                    throw SyncError.invalidProtocol("Unknown local backup control request")
                }
                try BackupControlService.serve(connection, root: root, index: index, onChange: onCatalog)
            } catch {
                if !isStopped { logger("control request ended: \(error)") }
            }
        }
    }
}
}

struct CountedEvent: Equatable {
    let message: String
    var count = 1
}

func countedEvents(_ events: [String]) -> [CountedEvent] {
    events.reduce(into: []) { result, message in
        if result.last?.message == message {
            result[result.count - 1].count += 1
        } else {
            result.append(CountedEvent(message: message))
        }
    }
}
#endif
