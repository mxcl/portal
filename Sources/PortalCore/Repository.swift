import Foundation

public struct RepositoryReference: Codable, Equatable, Identifiable, Sendable {
    public var id: String { fullName }
    public let fullName: String
    public let oid: String

    public init(fullName: String, oid: String) {
        self.fullName = fullName
        self.oid = oid
    }

    public func displayName(hosts: [SyncHost]) -> String {
        if fullName.hasPrefix("refs/codex/snapshots/") {
            return "Codex snapshot \(fullName.dropFirst("refs/codex/snapshots/".count).prefix(8))"
        }
        if fullName.hasPrefix("refs/backup/") {
            return "Backup \(fullName.dropFirst("refs/backup/".count))"
        }
        for host in hosts {
            for prefix in ["refs/remotes/\(Validator.remote(host.machine))/", "refs/sync/\(host.machine)/"] {
                if fullName.hasPrefix(prefix) {
                    return "\(host.name.lowercased())/\(fullName.dropFirst(prefix.count))"
                }
            }
        }
        return name
    }

    public func isPeerBranch(from machine: String) -> Bool {
        fullName.hasPrefix("refs/remotes/\(Validator.remote(machine))/")
    }

    public var name: String {
        for prefix in ["refs/heads/", "refs/remotes/", "refs/tags/", "refs/sync/"] {
            if fullName.hasPrefix(prefix) { return String(fullName.dropFirst(prefix.count)) }
        }
        return fullName
    }
}

public struct RepositoryCommit: Codable, Equatable, Identifiable, Sendable {
    public var id: String { oid }
    public let oid: String
    public let parents: [String]
    public let author: String
    public let date: Date
    public let message: String

    public init(oid: String, parents: [String], author: String, date: Date, message: String) {
        self.oid = oid
        self.parents = parents
        self.author = author
        self.date = date
        self.message = message
    }

    public var subject: String { message.split(whereSeparator: \.isNewline).first.map(String.init) ?? oid }
}

public struct RepositorySnapshot: Codable, Equatable, Sendable {
    public let commits: [RepositoryCommit]
    public let references: [RepositoryReference]
    public let head: String?
    public let branches: [String]
    public let headOID: String?
    public let workingChanges: RepositoryWorkingChanges?
    public let githubBranchStatus: GitHubBranchStatus?
    public let branchTips: RepositoryBranchTips?
    /// Detached worktree paths, keyed by their HEAD commit. Absent on older peers and backups.
    public let detachedWorktrees: [String: [String]]?

    public init(commits: [RepositoryCommit], references: [RepositoryReference], head: String?, branches: [String],
                headOID: String? = nil, workingChanges: RepositoryWorkingChanges? = nil,
                githubBranchStatus: GitHubBranchStatus? = nil, branchTips: RepositoryBranchTips? = nil, detachedWorktrees: [String: [String]]? = nil) {
        self.commits = commits
        self.references = references
        self.head = head
        self.branches = branches
        self.headOID = headOID
        self.workingChanges = workingChanges
        self.githubBranchStatus = githubBranchStatus
        self.branchTips = branchTips
        self.detachedWorktrees = detachedWorktrees
    }
}

public struct RepositoryWorkingChanges: Codable, Equatable, Sendable {
    public private(set) var staged = 0
    public private(set) var unstaged = 0
    public private(set) var untracked = 0
    public private(set) var conflicted = 0
    public private(set) var files: [RepositoryFile]?

    public var isEmpty: Bool { staged + unstaged + untracked + conflicted == 0 }

    public var summary: String {
        [(staged, "staged"), (unstaged, "unstaged"), (untracked, "untracked"), (conflicted, "conflicted")]
            .filter { $0.0 > 0 }
            .map { "\($0.0) \($0.1) file\($0.0 == 1 ? "" : "s")" }
            .joined(separator: " · ")
    }

    init(porcelain: Data) {
        files = []
        var records = porcelain.split(separator: 0).makeIterator()
        while let record = records.next() {
            let status = String(decoding: record.prefix(2), as: UTF8.self)
            guard record.count >= 4, status.count == 2, let x = status.first, let y = status.last else { continue }
            if status.contains("R") || status.contains("C") {
                _ = records.next() // -z renames/copies include a second pathname.
            }
            guard status != "!!" else { continue }
            files?.append(RepositoryFile(path: String(decoding: record.dropFirst(3), as: UTF8.self), status: status))
            if status == "??" { untracked += 1 }
            else if status.contains("U") || status == "AA" || status == "DD" { conflicted += 1 }
            else if status != "!!" {
                if x != " " { staged += 1 }
                if y != " " { unstaged += 1 }
            }
        }
    }

    mutating func addLineCounts(_ numstat: Data) {
        guard var files else { return }
        let indices = Dictionary(uniqueKeysWithValues: files.enumerated().map { ($0.element.path, $0.offset) })
        var records = numstat.split(separator: 0).makeIterator()
        while let record = records.next() {
            let fields = record.split(separator: 9, maxSplits: 2, omittingEmptySubsequences: false)
            guard fields.count == 3 else { continue }
            var path = fields[2]
            if path.isEmpty {
                _ = records.next() // Rename/copy source.
                guard let destination = records.next() else { break }
                path = destination
            }
            guard let index = indices[String(decoding: path, as: UTF8.self)],
                  let additions = Int(String(decoding: fields[0], as: UTF8.self)),
                  let deletions = Int(String(decoding: fields[1], as: UTF8.self)) else { continue }
            files[index].additions = (files[index].additions ?? 0) + additions
            files[index].deletions = (files[index].deletions ?? 0) + deletions
        }
        self.files = files
    }
}

public struct RepositoryReadme: Codable, Equatable, Sendable {
    public let markdown: String
    public let source: String

    public init(markdown: String, source: String) {
        self.markdown = markdown
        self.source = source
    }
}

public struct RepositoryContent: Codable, Equatable, Sendable {
    public let snapshot: RepositorySnapshot
    public let readme: RepositoryReadme?
    public let githubURL: URL?

    public init(snapshot: RepositorySnapshot, readme: RepositoryReadme?, githubURL: URL?) {
        self.snapshot = snapshot
        self.readme = readme
        self.githubURL = githubURL
    }
}

public struct Repository: Equatable {
    public let name: String
    public let url: URL

    public init(name: String, url: URL) {
        self.name = name
        self.url = url
    }

    public static func discover(in root: URL, including names: Set<String>? = nil) throws -> [Repository] {
        let access = try ProjectAccess(root: root)
        defer { withExtendedLifetime(access) {} }
        guard !access.records.contains(where: { !$0.complete }) else {
            throw SyncError.invalidConfiguration("A project rename requires completion or manual recovery: \(ProjectRename.journal(in: root).path)")
        }
        let children = try FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )
        // Git can also discover an enclosing repository from a plain directory.
        // Resolve that case once for all children without their own Git markers.
        lazy var enclosingRepository = Git.succeeds(["-C", root.path, "rev-parse", "--git-dir"])
        return try children.compactMap { child in
            let name = child.lastPathComponent.precomposedStringWithCanonicalMapping
            guard !ProjectRename.isRetiredOrSuspended(name, records: access.records),
                  names?.contains(name) ?? true,
                  (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                  FileManager.default.fileExists(atPath: child.appendingPathComponent(".git").path) ||
                      FileManager.default.fileExists(atPath: child.appendingPathComponent("HEAD").path) ||
                      enclosingRepository,
                  (try? Validator.project(name)) != nil,
                  let gitDirectory = try? Git.text(["-C", child.path, "rev-parse", "--path-format=absolute", "--git-dir"]) else { return nil }
            let repository = Repository(name: name, url: child)
            _ = try repository.readOrCreateProjectID(in: URL(fileURLWithPath: gitDirectory, isDirectory: true))
            return repository
        }.sorted { $0.name < $1.name }
    }

    public static func ensure(name: String, in root: URL, bare: Bool = false, projectID: String? = nil) throws -> Repository {
        let name = name.precomposedStringWithCanonicalMapping
        try Validator.project(name)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let access = try ProjectAccess(root: root, names: [name])
        defer { withExtendedLifetime(access) {} }
        if let projectID { try Validator.projectID(projectID) }
        if !bare, let projectID {
            if let existing = try discover(in: root).first(where: { try $0.projectID() == projectID }) { return existing }
        }
        let url = root.appendingPathComponent((bare ? projectID ?? name : name) + (bare ? ".git" : ""), isDirectory: true)
        let existed = Git.succeeds(["-C", url.path, "rev-parse", "--git-dir"])
        if !existed {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            _ = try Git.run(["init", "--quiet"] + (bare ? ["--bare"] : []) + [url.path])
            if !bare { _ = try Git.run(["-C", url.path, "config", "--local", "portal.mirrored", "true"]) }
        }
        let repository = Repository(name: name, url: url)
        if let projectID {
            if existed {
                guard try repository.projectID() == projectID else {
                    throw SyncError.invalidConfiguration("Different projects share the name \(name)")
                }
            } else { _ = try repository.projectID(adopting: projectID) }
            if bare && !existed { _ = try Git.run(["-C", url.path, "config", "--local", "portal.projectName", name]) }
        }
        return repository
    }

    private var isMarkedMirror: Bool {
        ["portal.mirrored", "git-sync.mirrored"].contains {
            (try? Git.text(["-C", url.path, "config", "--bool", $0])) == "true"
        }
    }

    public var commonDirectory: URL? {
        guard let path = try? Git.text(["-C", url.path, "rev-parse", "--path-format=absolute", "--git-common-dir"]) else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
    }

    public func shortStatus() throws -> String {
        if try Git.text(["-C", url.path, "rev-parse", "--is-bare-repository"]) == "true"
            || isMarkedMirror {
            return "Mirrored"
        }
        let branch = try (try? Git.text(["-C", url.path, "symbolic-ref", "--quiet", "--short", "HEAD"]))
            ?? "Detached \(try Git.text(["-C", url.path, "rev-parse", "--short", "HEAD"]))"
        let changes = try Git.text(["--no-optional-locks", "-C", url.path, "status",
                                    "--porcelain=v1", "--untracked-files=all"])
            .split(separator: "\n").count
        return "\(branch) · \(changes == 0 ? "clean" : "\(changes) changed")"
    }

    public var placement: ProjectPlacement {
        if (try? Git.text(["-C", url.path, "rev-parse", "--is-bare-repository"])) == "true" { return .mirrored }
        let markedMirror = isMarkedMirror
        return !markedMirror && Git.succeeds(["-C", url.path, "rev-parse", "--verify", "HEAD"])
            ? .checkedOut : .mirrored
    }

    public var defaultBranch: String? {
        if let remoteHead = try? Git.text(["-C", url.path, "symbolic-ref", "--quiet", "refs/remotes/origin/HEAD"]),
           !remoteHead.isEmpty { return remoteHead.split(separator: "/").last.map(String.init) }
        for branch in ["main", "master"] where Git.succeeds(["-C", url.path, "rev-parse", "--verify", "refs/heads/\(branch)"]) {
            return branch
        }
        for branch in ["main", "master"] {
            let refs = (try? Git.text([
                "-C", url.path, "for-each-ref", "--format=%(refname)", "refs/remotes"
            ]).split(whereSeparator: \.isNewline).map(String.init)) ?? []
            if refs.contains(where: { $0.hasSuffix("/\(branch)") }) { return branch }
        }
        return nil
    }

    public var githubURL: URL? {
        guard let origin = try? Git.text(["-C", url.path, "remote", "get-url", "origin"]) else { return nil }
        return Self.githubURL(forOrigin: origin)
    }

    static func githubURL(forOrigin origin: String) -> URL? {
        let origin = origin.trimmingCharacters(in: .whitespacesAndNewlines)
        let path: String
        if let components = URLComponents(string: origin), let host = components.host {
            guard host.lowercased() == "github.com" || host.lowercased() == "www.github.com" else { return nil }
            path = components.path
        } else {
            let parts = origin.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2,
                  parts[0].split(separator: "@").last?.lowercased() == "github.com" else { return nil }
            path = String(parts[1])
        }

        var components = path.split(separator: "/").map(String.init)
        guard components.count == 2 else { return nil }
        if components[1].lowercased().hasSuffix(".git") { components[1].removeLast(4) }
        guard components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }

        var url = URLComponents()
        url.scheme = "https"
        url.host = "github.com"
        url.path = "/\(components[0])/\(components[1])"
        return url.url
    }

    public static func setPlacement(name: String, in root: URL, to requested: ProjectPlacement,
                                    branch: String? = nil, projectID: String? = nil) throws -> Repository {
        let access = try ProjectAccess(root: root, names: [name])
        defer { withExtendedLifetime(access) {} }
        try Validator.project(name)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw SyncError.invalidConfiguration("Projects folder does not exist: \(root.path)")
        }
        let repositoryURL = root.appendingPathComponent(name, isDirectory: true)
        let exists = Git.succeeds(["-C", repositoryURL.path, "rev-parse", "--git-dir"])

        if exists, let projectID, try Repository(name: name, url: repositoryURL).projectID() != projectID {
            throw SyncError.invalidConfiguration("Placement project identity differs")
        }
        switch requested {
        case .mirrored:
            let repository = exists ? Repository(name: name, url: repositoryURL) : try ensure(name: name, in: root, projectID: projectID)
            if repository.placement == .checkedOut { try repository.removeCheckout() }
            return Repository(name: name, url: repositoryURL)
        case .checkedOut:
            let repository = exists ? Repository(name: name, url: repositoryURL) : try ensure(name: name, in: root, projectID: projectID)
            if repository.placement != .checkedOut { try repository.createCheckout(branch: branch) }
            return repository
        case .notPresent:
            guard exists else { return Repository(name: name, url: repositoryURL) }
            let repository = Repository(name: name, url: repositoryURL)
            if repository.placement == .checkedOut, repository.cleanCheckoutRef() == nil {
                throw SyncError.invalidConfiguration("The checkout must be on a branch and completely clean.")
            }
            try repository.moveToTrash()
            return repository
        case .unknown:
            throw SyncError.invalidConfiguration("Unknown is not a project placement.")
        }
    }

    private func createCheckout(branch requestedBranch: String?) throws {
        let branch = requestedBranch ?? defaultBranch
        guard let branch, Git.checkRef("refs/heads/\(branch)") else {
            throw SyncError.invalidConfiguration("Choose a branch to check out.")
        }
        if Git.succeeds(["-C", url.path, "rev-parse", "--verify", "refs/heads/\(branch)"]) {
            _ = try Git.run(["-C", url.path, "checkout", "--quiet", branch])
        } else {
            let refs = try Git.text([
                "-C", url.path, "for-each-ref", "--format=%(refname)", "refs/remotes"
            ]).split(whereSeparator: \.isNewline).map(String.init).sorted()
            guard let source = refs.first(where: { $0.hasSuffix("/\(branch)") }) else {
                throw SyncError.invalidConfiguration("Branch \(branch) is not available yet.")
            }
            _ = try Git.run(["-C", url.path, "checkout", "--quiet", "-b", branch, source])
        }
        for key in ["portal.mirrored", "git-sync.mirrored"] {
            _ = try Git.run(["-C", url.path, "config", "--local", "--unset-all", key], allowFailure: true)
        }
    }

    private func removeCheckout() throws {
        guard cleanCheckoutRef() != nil else {
            throw SyncError.invalidConfiguration("The checkout must be on a branch and completely clean.")
        }
        #if os(macOS)
        let manager = FileManager.default
        var trashed: NSURL?
        try manager.trashItem(at: url, resultingItemURL: &trashed)
        guard let trashed = trashed as URL? else {
            throw SyncError.invalidConfiguration("The checkout could not be moved to Trash.")
        }
        try manager.createDirectory(at: url, withIntermediateDirectories: true)
        try manager.moveItem(at: trashed.appendingPathComponent(".git"), to: url.appendingPathComponent(".git"))
        _ = try Git.run(["-C", url.path, "config", "--local", "portal.mirrored", "true"])
        #else
        throw SyncError.invalidConfiguration("Removing repositories requires a host with recoverable Trash.")
        #endif
    }

    private func moveToTrash() throws {
        #if os(macOS)
        try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        #else
        throw SyncError.invalidConfiguration("Removing repositories requires a host with recoverable Trash.")
        #endif
    }

    public func snapshot(limit: Int = 250, showAuxiliaryHistory: Bool = false) throws -> RepositorySnapshot {
        let references = try referenceSnapshot(includeAuxiliary: showAuxiliaryHistory)
        let head = try? Git.text(["-C", url.path, "symbolic-ref", "--quiet", "--short", "HEAD"])
        // Auxiliary history includes detached HEADs, Codex snapshots, and backup refs.
        let revisions = showAuxiliaryHistory ? ["--all"]
            : ["--exclude=refs/codex/snapshots/*", "--exclude=refs/backup/*", "--glob=refs/*"]
        let history = try snapshot(limit: limit, references: references, revisions: revisions, head: head)
        let headOID = try? Git.text(["-C", url.path, "rev-parse", "--verify", "HEAD"])
        let mirrored = try Git.text(["-C", url.path, "rev-parse", "--is-bare-repository"]) == "true"
            || isMarkedMirror
        let changes = try workingChanges()
        return RepositorySnapshot(commits: history.commits, references: references, head: head,
                                  branches: history.branches, headOID: headOID, workingChanges: changes,
                                  githubBranchStatus: mirrored ? nil : (try? githubBranchStatus(head: head, headOID: headOID)),
                                  branchTips: try? branchTips(),
                                  detachedWorktrees: showAuxiliaryHistory ? try detachedWorktreePaths() : nil)
    }

    public func workingChanges() throws -> RepositoryWorkingChanges? {
        if try Git.text(["-C", url.path, "rev-parse", "--is-bare-repository"]) == "true"
            || isMarkedMirror { return nil }
        var changes = try RepositoryWorkingChanges(porcelain: Git.run([
            "--no-optional-locks", "-C", url.path, "status", "--porcelain=v1", "-z", "--untracked-files=all",
        ]))
        if !changes.isEmpty {
            // Counts are optional: a disappearing file must not hide the repository's history.
            if let numstat = try? workingLineCounts(files: changes.files ?? []) {
                changes.addLineCounts(numstat)
            }
        }
        return changes
    }

    private func workingLineCounts(files: [RepositoryFile]) throws -> Data {
        let args = ["--no-optional-locks", "-C", url.path, "diff", "--no-ext-diff", "--no-textconv",
                    "--numstat", "-z"]
        var numstat = try Git.run(args + ["--cached", "--"])
        numstat.append(try Git.run(args + ["--base", "--"]))
        // ponytail: one Git call per untracked file; load counts on demand if large trees slow refresh.
        for file in files where file.isUntracked {
            numstat.append(try Git.run(args + ["--no-index", "--", "/dev/null", file.path], successStatuses: [0, 1]))
        }
        return numstat
    }

    public func content(limit: Int = 250, showAuxiliaryHistory: Bool = false) throws -> RepositoryContent {
        RepositoryContent(snapshot: try snapshot(limit: limit, showAuxiliaryHistory: showAuxiliaryHistory),
                          readme: readme(), githubURL: githubURL)
    }

    private func detachedWorktreePaths() throws -> [String: [String]] {
        let output = try Git.text(["-C", url.path, "worktree", "list", "--porcelain", "-z"])
        var paths: [String: [String]] = [:]
        var path: String?
        var oid: String?
        for field in output.split(separator: "\0", omittingEmptySubsequences: false) {
            if field.hasPrefix("worktree ") {
                path = String(field.dropFirst("worktree ".count))
                oid = nil
            } else if field.hasPrefix("HEAD ") {
                oid = String(field.dropFirst("HEAD ".count))
            } else if field == "detached", let path, let oid {
                paths[oid, default: []].append(path)
            }
        }
        return paths
    }

    func snapshot(limit: Int, references: [RepositoryReference], revisions: [String],
                  head: String?) throws -> RepositorySnapshot {
        guard limit > 0, !revisions.isEmpty else {
            let branches = references.filter { $0.fullName.hasPrefix("refs/heads/") }.map(\.name).sorted()
            return RepositorySnapshot(commits: [], references: references, head: head, branches: branches)
        }
        let data = try Git.run([
            "-C", url.path, "log", "--topo-order", "--date-order", "-n", String(max(1, limit)),
            "--format=%H%x00%P%x00%an%x00%aI%x00%B%x00%x1e",
        ] + revisions)
        let formatter = ISO8601DateFormatter()
        let commits = data.split(separator: 0x1e).compactMap { record -> RepositoryCommit? in
            let fields = record.split(separator: 0, maxSplits: 5, omittingEmptySubsequences: false)
            guard fields.count >= 5 else { return nil }
            let oid = String(decoding: fields[0], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !oid.isEmpty else { return nil }
            let parents = String(decoding: fields[1], as: UTF8.self).split(separator: " ").map(String.init)
            let author = String(decoding: fields[2], as: UTF8.self)
            let date = formatter.date(from: String(decoding: fields[3], as: UTF8.self)) ?? .distantPast
            let message = String(decoding: fields[4], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return RepositoryCommit(oid: oid, parents: parents, author: author, date: date, message: message)
        }
        let branches = references.filter { $0.fullName.hasPrefix("refs/heads/") }.map(\.name).sorted()
        return RepositorySnapshot(commits: commits, references: references, head: head, branches: branches)
    }

    public func diff(at oid: String) throws -> String {
        try Validator.oid(oid)
        return try Git.text([
            "-C", url.path, "show", "--format=", "--no-color", "--no-ext-diff",
            "--diff-merges=first-parent", "--find-renames", oid, "--",
        ])
    }

    public func readme(at requestedRef: String? = nil) -> RepositoryReadme? {
        let checkedOut = requestedRef == nil && placement == .checkedOut
        let ref = requestedRef ?? (checkedOut ? "HEAD" : defaultReadmeRef())
        guard let ref else { return nil }
        for name in ["README.md", "README", "README.markdown", "README.txt"] {
            if let data = try? Git.run(["-C", url.path, "show", "\(ref):\(name)"]) {
                let markdown = String(decoding: data, as: UTF8.self)
                return RepositoryReadme(markdown: markdown, source: checkedOut ? "Checked out HEAD" : ref)
            }
        }
        return nil
    }

    func referenceSnapshot(includeAuxiliary: Bool = false) throws -> [RepositoryReference] {
        let data = try Git.run([
            "-C", url.path, "for-each-ref", "--format=%(refname)%00%(objectname)%00%(*objectname)",
            "refs/heads", "refs/remotes", "refs/tags", "refs/sync",
        ] + (includeAuxiliary ? ["refs/codex/snapshots", "refs/backup"] : []))
        return data.split(separator: 10).compactMap { line in
            let fields = line.split(separator: 0, maxSplits: 2, omittingEmptySubsequences: false)
            guard fields.count >= 2 else { return nil }
            return RepositoryReference(
                fullName: String(decoding: fields[0], as: UTF8.self),
                oid: fields.count == 3 && !fields[2].isEmpty
                    ? String(decoding: fields[2], as: UTF8.self)
                    : String(decoding: fields[1], as: UTF8.self)
            )
        }
    }

    private func defaultReadmeRef() -> String? {
        if let remoteHead = try? Git.text(["-C", url.path, "symbolic-ref", "--quiet", "refs/remotes/origin/HEAD"]),
           !remoteHead.isEmpty { return remoteHead }
        for ref in ["refs/heads/main", "refs/heads/master"]
            where Git.succeeds(["-C", url.path, "rev-parse", "--verify", ref]) { return ref }
        let refs = (try? Git.text([
            "-C", url.path, "for-each-ref", "--format=%(refname)", "refs/remotes"
        ]).split(whereSeparator: \.isNewline).map(String.init)) ?? []
        return refs.first(where: { $0.hasSuffix("/main") }) ?? refs.first(where: { $0.hasSuffix("/master") })
    }

    public func sourceRefs() throws -> [String: String] {
        let data = try Git.run([
            "-C", url.path, "for-each-ref", "--format=%(refname)%00%(objectname)",
            "refs/heads", "refs/tags", "refs/stash",
        ])
        return parseRefs(data).filter { ref, _ in
            ref == "refs/stash" || ref.hasPrefix("refs/heads/") || ref.hasPrefix("refs/tags/")
        }
    }

    func cleanCheckoutRef() -> String? {
        guard let ref = try? Git.text(["-C", url.path, "symbolic-ref", "--quiet", "HEAD"]),
              ref.hasPrefix("refs/heads/"),
              (try? Git.text(["--no-optional-locks", "-C", url.path, "status", "--porcelain", "--untracked-files=normal"]))?.isEmpty == true else {
            return nil
        }
        return ref
    }

    public func knownOIDs() throws -> [String] {
        let data = try Git.run(["-C", url.path, "for-each-ref", "--format=%(objectname)"])
        return String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).map(String.init)
    }

    public func configureRemote(_ peer: PeerRepositoryLocation, repositoryName: String? = nil) throws {
        try peer.validate()
        let remote = peer.remoteName
        let key = "remote.\(remote)"
        _ = try Git.run(["-C", url.path, "config", "--local", "--replace-all",
                         "\(key).url", peer.url(for: repositoryName ?? name)])
        _ = try Git.run(["-C", url.path, "config", "--local", "--replace-all",
                         "\(key).fetch", "+refs/heads/*:refs/remotes/\(Validator.remote(peer.machine))/*"])
        _ = try Git.run(["-C", url.path, "config", "--local", "--add",
                         "\(key).fetch", "+refs/tags/*:refs/sync/\(peer.machine)/tags/*"])
        _ = try Git.run(["-C", url.path, "config", "--local", "\(key).tagOpt", "--no-tags"])
        _ = try Git.run(["-C", url.path, "config", "--local", "\(key).prune", "true"])
    }

    public func pack(oid: String, excluding candidates: [String]) throws -> Data {
        try Validator.oid(oid)
        let expressions = Set(candidates).map { "\($0)^{object}" }
        let existing: [String]
        if expressions.isEmpty {
            existing = []
        } else {
            let input = expressions.joined(separator: "\n") + "\n"
            let output = try Git.run(
                ["-C", url.path, "cat-file", "--batch-check=%(objectname)"],
                input: Data(input.utf8)
            )
            existing = String(decoding: output, as: UTF8.self).split(whereSeparator: \.isNewline)
                .compactMap {
                    let oid = String($0)
                    return (try? Validator.oid(oid)) == nil ? nil : oid
                }
        }
        let revisions = ([oid] + existing.map { "^\($0)" }).joined(separator: "\n") + "\n"
        return try Git.run(
            ["-C", url.path, "pack-objects", "--stdout", "--revs", "--thin"],
            input: Data(revisions.utf8)
        )
    }

    public func install(pack: Data, target oid: String) throws {
        try Validator.oid(oid)
        _ = try Git.run(["-C", url.path, "index-pack", "--stdin", "--fix-thin"], input: pack)
        guard Git.succeeds(["-C", url.path, "cat-file", "-e", "\(oid)^{object}"]) else {
            throw SyncError.invalidProtocol("Installed pack does not contain target object")
        }
    }

    private func parseRefs(_ data: Data) -> [String: String] {
        var result: [String: String] = [:]
        for line in data.split(separator: 10) {
            let fields = line.split(separator: 0, maxSplits: 1)
            if fields.count == 2 { result[String(decoding: fields[0], as: UTF8.self)] = String(decoding: fields[1], as: UTF8.self) }
        }
        return result
    }
}
