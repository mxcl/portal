#if os(macOS)
import SwiftUI
import PortalEngine

extension AppModel {
    var agentRepositories: [String] {
        guard let name = selectedProjectName else { return [] }
        let remote = remoteProjects.values.flatMap { $0[name]?.githubRepositories ?? [] }
        return Set((localProjects[name]?.githubRepositories ?? []) + remote).sorted()
    }
}

struct AgentPane: View {
    @ObservedObject var model: AppModel
    @State private var pending: String?

    var body: some View {
        Form {
            Section {
                if !model.github.connected {
                    Button("Connect GitHub…") { model.githubAction(.connect) }
                }
                ForEach(model.agentRepositories, id: \.self) { repo in
                    Toggle(repo, isOn: Binding(
                        get: { model.github.agents?.enabled.contains(repo) == true },
                        set: { enabled in
                            if enabled { pending = repo }
                            else { model.githubAction(.agentMode(repo, false)) }
                        }))
                        .disabled(!model.github.connected || model.github.agents == nil)
                }
                if let error = model.github.agentError ?? model.github.error {
                    Text(error).foregroundStyle(.red).textSelection(.enabled)
                }
                SettingsLink { Text("Agent priority in GitHub settings…") }
            } header: {
                Label("Agent mode", systemImage: "sparkles")
            } footer: {
                Text("Codex reviews new issues and pull requests on a connected Mac with this checkout. Each Mac needs signed-in codex and gh tools.")
            }

            Section("Activity") {
                let jobs = (model.github.agents?.jobs ?? []).filter { model.agentRepositories.contains($0.repository) }
                if jobs.isEmpty {
                    Text("No agent activity yet").foregroundStyle(.secondary)
                }
                ForEach(jobs) { job in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            let path = job.kind == "issue" ? "issues" : "pull"
                            if let url = URL(string: "https://github.com/\(job.repository)/\(path)/\(job.number)") {
                                Link("\(job.kind == "issue" ? "Issue" : "PR") #\(job.number)", destination: url)
                            }
                            if let machine = job.machine { Text(machine) }
                            Spacer()
                            Text(Date(timeIntervalSince1970: job.created), style: .relative)
                                .foregroundStyle(.secondary).font(.caption)
                        }
                        Text(job.result ?? (job.machine == nil ? "Waiting for an available Mac" : "Running…"))
                            .textSelection(.enabled)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .alert("Enable Agent mode for \(pending ?? "")?", isPresented: Binding(
            get: { pending != nil }, set: { if !$0 { pending = nil } }
        ), presenting: pending) { repo in
            Button("Enable Agent Mode") { model.githubAction(.agentMode(repo, true)) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("New reports, diffs and selected source files will go to Codex. Connected Macs can post comments, request changes, open fixes and merge pull requests with passing checks using your GitHub account.")
        }
    }
}

struct AgentPriority: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Section("Agent priority") {
            let names = model.github.agents?.priority ?? []
            ForEach(names.indices, id: \.self) { index in
                HStack {
                    Text("\(index + 1). \(names[index])")
                    Spacer()
                    Button("Move up", systemImage: "chevron.up") { move(names, index, -1) }
                        .disabled(index == 0)
                    Button("Move down", systemImage: "chevron.down") { move(names, index, 1) }
                        .disabled(index == names.count - 1)
                }.labelStyle(.iconOnly)
            }
            Text("Connect GitHub on each Mac to add it here. The first available Mac with the project runs Codex.")
                .foregroundStyle(.secondary).font(.caption)
        }
    }

    private func move(_ names: [String], _ index: Int, _ offset: Int) {
        var order = names
        order.swapAt(index, index + offset)
        model.githubAction(.agentPriority(order))
    }
}
#endif
