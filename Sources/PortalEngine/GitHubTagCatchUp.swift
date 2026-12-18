#if os(macOS)
import Foundation
import PortalCore

/// A tag observed on a peer may be private. Only use its name to detect a gap,
/// never in a Git command. A successful check covers unchanged gaps for this session.
struct GitHubTagCatchUp {
    struct Target: Hashable {
        let name: String
        let id: String
        let repository: String
    }

    private var checked: [Target: Set<String>] = [:]

    mutating func requests(local: [String: ObservedProject]) -> [Target] {
        var missing: [Target: Set<String>] = [:]
        for (name, checkout) in local where checkout.project.placement == .checkedOut {
            guard let id = checkout.project.projectID, let repositories = checkout.project.githubRepositories,
                  !repositories.isEmpty else { continue }
            // Inbound-only Macs have no configured outbound host or remote inventory.
            // The local snapshot already includes the received peer namespaces.
            let references = checkout.snapshot.references
            let localTags = Set(references.lazy.map(\.fullName).filter { $0.hasPrefix("refs/tags/") })
            let gap = Set(references.compactMap { ref -> String? in
                guard ref.fullName.hasPrefix("refs/sync/") else { return nil }
                let parts = ref.fullName.split(separator: "/", maxSplits: 4)
                guard parts.count == 5, parts[3] == "tags" else { return nil }
                let tag = "refs/tags/" + parts[4]
                return localTags.contains(tag) ? nil : tag
            })
            guard !gap.isEmpty else { continue }
            for repository in repositories {
                missing[Target(name: name, id: id, repository: repository)] = gap
            }
        }
        defer { checked = missing }
        return missing.compactMap { target, gap in
            gap.isSubset(of: checked[target] ?? []) ? nil : target
        }
    }
}

#endif
