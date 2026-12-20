#if os(macOS)
import SwiftUI
import PortalTerminal

struct HostSettings: View {
    @ObservedObject var delegate: TerminalDelegate
    @State private var candidates: [RexCandidate] = []
    @State private var folders: [String: String] = [:]
    @State private var busy = false
    @State private var error: String?
    @State private var revision = 0

    private var available: [RexCandidate] {
        candidates.filter { item in !delegate.hosts.contains { $0.id == item.id } }
    }

    var body: some View {
        Form {
            if !delegate.hosts.isEmpty {
                Section("Paired hosts") {
                    ForEach(delegate.hosts, id: \.id) { host in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(host.name)
                                Text(host.directory).foregroundStyle(.secondary).font(.caption)
                            }
                            Spacer()
                            Button("Open") { delegate.openRemote(host) }
                            Button("Forget") {
                                do { try delegate.saveHosts(delegate.hosts.filter { $0.id != host.id }) }
                                catch { self.error = error.localizedDescription }
                            }.disabled(busy)
                        }
                    }
                }
            }
            Section {
                HStack {
                    Text("Rex servers on your Tailscale network")
                    Spacer()
                    if busy { ProgressView().controlSize(.small) }
                    Button("Refresh") { revision += 1 }.disabled(busy)
                }
                if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
                else if !busy && available.isEmpty {
                    Text("No other compatible servers found. Check that Rex and Tailscale are running on both devices.")
                        .foregroundStyle(.secondary)
                }
                ForEach(available) { candidate in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(candidate.label).bold()
                            Spacer()
                            Button("Pair") { pair(candidate) }.disabled(busy)
                        }
                        Text(candidate.endpoint).font(.caption).foregroundStyle(.secondary)
                        TextField("Starting folder", text: Binding(
                            get: { folders[candidate.id] ?? candidate.directory },
                            set: { folders[candidate.id] = $0 }))
                    }
                }
            } footer: {
                Text("Pairing saves this device and Rex server on this Mac. Open a shell from File → New Terminal Session.")
            }
        }
        .formStyle(.grouped)
        .task(id: revision) {
            busy = true
            error = nil
            defer { busy = false }
            do { candidates = try await RexCandidate.discover() }
            catch { candidates = []; self.error = error.localizedDescription }
        }
    }

    private func pair(_ candidate: RexCandidate) {
        let folder = folders[candidate.id] ?? candidate.directory
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                let host = try await Task.detached { try candidate.pair(directory: folder) }.value
                try delegate.saveHosts(delegate.hosts.filter { $0.id != host.id } + [host])
            } catch { self.error = error.localizedDescription }
        }
    }
}
#endif
