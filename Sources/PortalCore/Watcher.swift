import Foundation

/// Persistent observation retains events while Git scans and transfers run.
public final class Watcher {
    private let observer: ProjectChangeWatcher
    private let rootPath: String
    private var metadata: [String: Set<String>] = [:]

    public init(root: URL, repositories: [Repository]) throws {
        rootPath = root.resolvingSymlinksInPath().path
        // Discovery needs only the root and immediate project directories.
        // Recursing through build trees can exhaust Linux inotify limits.
        observer = try ProjectChangeWatcher(root: root, depth: 1)
        try add(repositories)
    }

    public func add(_ repositories: [Repository]) throws {
        for repository in repositories {
            if let common = repository.commonDirectory {
                try observer.add(common)
                metadata[common.resolvingSymlinksInPath().path, default: []].insert(repository.name)
            }
        }
    }

    public func wait(timeout: TimeInterval = 2) throws -> Bool {
        try changes(timeout: timeout) != .projects([])
    }

    enum Changes: Equatable {
        case catalog
        case projects(Set<String>)
    }

    func changes(timeout: TimeInterval = 2) throws -> Changes {
        guard try observer.wait(milliseconds: Int32(timeout * 1000)) else { return .projects([]) }
        return classify(observer.takePaths())
    }

    func classify(_ paths: Set<String>) -> Changes {
        var projects = Set<String>()
        for path in paths {
            if path == "/" || path == rootPath || metadata[path] != nil { return .catalog }
            var matched = false
            for (directory, owners) in metadata where path.hasPrefix(directory + "/") {
                matched = true
                let relative = path.dropFirst(directory.count + 1)
                // Neither staging nor the identity reader's lock publishes a ref.
                if relative == "index" || relative == "index.lock" || relative == "portal-identity.lock" {
                    continue
                }
                let component = relative.prefix { $0 != "/" }
                switch component {
                case "refs", "packed-refs", "reftable", "objects", "logs":
                    projects.formUnion(owners)
                default:
                    // Includes identity changes, linked worktrees and unknown Git layouts.
                    return .catalog
                }
            }
            if matched { continue }
            guard path.hasPrefix(rootPath + "/") else { return .catalog }
            let relative = path.dropFirst(rootPath.count + 1).split(separator: "/")
            if relative.count <= 1 || relative.dropFirst().first == ".git" ||
                (relative.count == 2 && relative.last == "HEAD") { return .catalog }
        }
        return .projects(projects)
    }
}
