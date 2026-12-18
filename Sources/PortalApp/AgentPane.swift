#if os(macOS)
import SwiftUI
import PortalEngine
import PortalTerminal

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

    @State private var selection: String?

    private var jobs: [AgentJob] {
        (model.github.agents?.jobs ?? []).filter { model.agentRepositories.contains($0.repository) }
    }

    private var job: AgentJob? {
        jobs.first { $0.id == selection } ?? jobs.first { $0.machine != nil } ?? jobs.first
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("Agent", systemImage: "sparkles").font(.headline)
                Spacer()
                if let job {
                    Menu {
                        ForEach(jobs) { item in
                            Button {
                                selection = item.id
                            } label: {
                                Text("\(item.id) · \(item.result ?? item.machine ?? "Queued")").lineLimit(1)
                            }
                        }
                    } label: {
                        Text("\(job.kind == "issue" ? "Issue" : "PR") #\(job.number) · \(job.machine ?? "Queued")")
                    }
                    .fixedSize()
                    .help("Switch agent sessions")
                }
                SettingsLink { Image(systemName: "gearshape") }
                    .buttonStyle(.borderless)
                    .help("Agent priority in GitHub settings")
            }
            .padding(.horizontal, 14)
            .frame(height: 48)
            Divider()

            if model.agentRepositories.isEmpty {
                ContentUnavailableView("No GitHub repository", systemImage: "sparkles")
            } else if !model.github.connected {
                ContentUnavailableView {
                    Label("Agent mode", systemImage: "sparkles")
                } description: {
                    Text("Connect GitHub to review incoming issues and pull requests.")
                } actions: {
                    Button("Connect GitHub…") { model.githubAction(.connect) }
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(model.agentRepositories, id: \.self) { repo in
                        Toggle(repo, isOn: Binding(
                            get: { model.github.agents?.enabled.contains(repo) == true },
                            set: { enabled in
                                if enabled { pending = repo }
                                else { model.githubAction(.agentMode(repo, false)) }
                            }))
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .disabled(model.github.agents == nil)
                            .help("Review new issues and pull requests with Codex")
                    }
                    if let error = model.github.agentError {
                        Text(error).foregroundStyle(.red).textSelection(.enabled)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                Divider()

                if let job, let state = model.github.agents {
                    if let machine = job.machine {
                        let host = model.configuration.hosts.first { $0.machine == machine }
                        if machine == model.configuration.machine || host != nil {
                            AgentTerminal(sessionID: state.sessionID(for: job),
                                          hostID: machine == model.configuration.machine ? nil : host?.id.uuidString,
                                          hosts: model.terminalHosts)
                                .id(state.sessionID(for: job) + machine)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else {
                            ContentUnavailableView("Session on \(machine)", systemImage: "desktopcomputer",
                                description: Text("Add this Mac in Hosts to attach over SSH."))
                        }
                    } else {
                        ProgressView("Waiting for an available Mac")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    Divider()
                    HStack(alignment: .firstTextBaseline) {
                        if let url = URL(string: "https://github.com/\(job.repository)/\(job.kind == "issue" ? "issues" : "pull")/\(job.number)") {
                            Link(job.id, destination: url)
                        }
                        Text(job.result ?? (job.machine == nil ? "Queued" : "Running…"))
                            .lineLimit(3).textSelection(.enabled).help(job.result ?? "")
                        Spacer(minLength: 0)
                    }
                    .font(.caption)
                    .padding(12)
                } else {
                    ContentUnavailableView("No agent sessions yet", systemImage: "terminal",
                        description: Text("Enable a repository to start Codex when someone opens an issue or pull request."))
                }
            }
        }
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

struct RepositoryStatsPane: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("GitHub", systemImage: "chart.bar").font(.headline)
                Spacer()
                Button("Refresh", systemImage: "arrow.clockwise") { model.githubAction(.refresh) }
                    .labelStyle(.iconOnly).buttonStyle(.borderless)
                    .disabled(!model.github.connected)
                    .help("Refresh GitHub data")
            }
            .padding(.horizontal, 14)
            .frame(height: 48)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if model.agentRepositories.isEmpty {
                        Text("No GitHub remote").foregroundStyle(.secondary)
                    }
                    ForEach(model.agentRepositories, id: \.self) { repo in
                        if let url = URL(string: "https://github.com/" + repo) {
                            Link(repo, destination: url)
                                .font(.headline).textSelection(.enabled)
                            if let counts = model.github.counts[repo] {
                                statistic("Stars", "star", counts.stars, url.appendingPathComponent("stargazers"))
                                statistic("Open issues", "circle.dotted", counts.issues, url.appendingPathComponent("issues"))
                                statistic("Open PRs", "arrow.triangle.pull", counts.pullRequests, url.appendingPathComponent("pulls"))
                            } else if model.github.connected {
                                Text("Statistics unavailable").foregroundStyle(.secondary)
                                Button("Repository Access…") { model.githubAction(.installations) }
                                    .disabled(model.github.installationURL == nil)
                            } else {
                                Text("Connect GitHub for repository statistics.").foregroundStyle(.secondary)
                            }
                            Divider()
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
            }
        }
        .background(.background.secondary)
    }

    private func statistic(_ title: String, _ symbol: String, _ count: Int, _ url: URL) -> some View {
        Link(destination: url) {
            HStack {
                Image(systemName: symbol).frame(width: 16).foregroundStyle(.secondary)
                Text(title)
                Spacer()
                Text(count, format: .number).monospacedDigit().fontWeight(.semibold)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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
