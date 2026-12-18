#if os(macOS)
import SwiftUI

/// The daemon owns the session. This view is just one local or SSH client.
public struct AgentTerminal: NSViewControllerRepresentable {
    let sessionID: String
    let hostID: String?
    let hosts: [TerminalHost]

    public init(sessionID: String, hostID: String?, hosts: [TerminalHost]) {
        self.sessionID = sessionID
        self.hostID = hostID
        self.hosts = hosts
    }

    public func makeNSViewController(context: Context) -> NSViewController {
        PtySession.configureSSHHosts(hosts)
        let ref = SessionRef(location: hostID.map(SessionLocation.sshHost) ?? .local, sessionID: sessionID)
        let record = SessionCatalog.Record(sessionRef: ref, sessionID: sessionID, title: "Codex", cwd: "/",
            windowID: nil, createdAt: nil, commandCount: 1, runningCommand: "codex", commandHistory: ["codex"])
        return TerminalViewController(windowID: sessionID, restoresPersistedWindow: false,
                                      sessionHosts: hosts, restoredSession: record)
    }

    public func updateNSViewController(_ controller: NSViewController, context: Context) {
        PtySession.configureSSHHosts(hosts)
    }

    public func sizeThatFits(_ proposal: ProposedViewSize, nsViewController: NSViewController, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, let height = proposal.height, height.isFinite else { return nil }
        return CGSize(width: width, height: height)
    }
}
#endif
