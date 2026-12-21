#if os(macOS)
import AppKit
import SwiftUI
import AppUpdater
import PortalTerminal

@main
struct PortalTerminalApp: App {
    @NSApplicationDelegateAdaptor(TerminalDelegate.self) private var delegate
    @AppStorage("allowCompletionScripts") private var allowScripts = false
    @AppStorage("automaticallyCheckForUpdates") private var automaticUpdates = true
    init() {
        // Support diagnostics on an unpacked build without opening a shell,
        // restoring windows, or dumping transcript data.
        if CommandLine.arguments.dropFirst().first == "--check" {
            do {
                try RexStartup.check()
                print("Portal \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?") • compatible local Rex server")
                exit(EXIT_SUCCESS)
            } catch {
                FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
                exit(EXIT_FAILURE)
            }
        }
    }

    var body: some Scene {
        Settings {
            TabView {
                generalSettings.tabItem { Label("General", systemImage: "gearshape") }
                HostSettings(delegate: delegate).tabItem { Label("Hosts", systemImage: "desktopcomputer") }
            }.frame(width: 530, height: 500)
        }
        .commands { PortalCommands(delegate: delegate) }
    }

    private var generalSettings: some View {
            Form {
                Section("Updates") {
                    Toggle("Automatically check for updates", isOn: $automaticUpdates)
                }
                Section("Completions") {
                    Toggle("Allow Fig completion scripts", isOn: $allowScripts)
                    Text("Scripts can run commands in your working directory while you type. Enable only for trusted projects.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Section("Local history") {
                    Text("Portal saves commands and terminal output on this Mac. Use the Edit menu to erase session history or clear shared command suggestions.")
                    Button("Show History Folder") {
                        NSWorkspace.shared.open(FileManager.default.homeDirectoryForCurrentUser
                            .appendingPathComponent("Library/Application Support/RexPortal"))
                    }
                }
            }.formStyle(.grouped)
    }
}

private struct PortalCommands: Commands {
    @ObservedObject var delegate: TerminalDelegate

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button(delegate.updateStatus ?? "Check for Updates…") {
                delegate.checkForUpdates()
            }.disabled(!delegate.ready || delegate.updateStatus != nil)
        }
        // Close Tab owns ⌘W. AppKit's default Close All alternate can leave
        // a blank row when its matching Close item loses that shortcut.
        CommandGroup(replacing: .saveItem) {
            Button("Close Window") { NSApp.keyWindow?.performClose(nil) }
                .keyboardShortcut("w", modifiers: [.command, .shift])
            Button("Close All") {
                for window in NSApp.windows where window.canBecomeMain && (window.isVisible || window.isMiniaturized) {
                    window.performClose(nil)
                }
            }
            .keyboardShortcut("w", modifiers: [.command, .option])
        }
        TerminalCommands(workspace: delegate.workspace, enabled: delegate.ready, hosts: delegate.hosts,
            managesTabs: true, newWindow: { delegate.newWindow() }, newRemoteWindow: delegate.openRemote)
    }
}

@MainActor
final class TerminalDelegate: NSObject, NSApplicationDelegate, ObservableObject {
    let workspace = TerminalWorkspace()
    let updater = AppUpdater(owner: "mxcl", repo: "portal")
    @Published var updateStatus: String?
    private var replacingApp = false
    private var openedWindow = false
    @Published private(set) var hosts = loadHosts()

    private static func loadHosts() -> [TerminalHost] {
        guard let data = UserDefaults.standard.data(forKey: "pairedRexHosts"),
              let saved = try? JSONDecoder().decode([TerminalHost].self, from: data),
              Set(saved.map(\.id)).count == saved.count else { return [] }
        return saved.filter(\.isPaired)
    }

    func saveHosts(_ updated: [TerminalHost]) throws {
        UserDefaults.standard.set(try JSONEncoder().encode(updated), forKey: "pairedRexHosts")
        workspace.updateStandaloneHosts(updated)
        hosts = updated
    }

    func openRemote(_ host: TerminalHost) {
        guard ready, hosts.contains(host) else { return }
        openedWindow = true
        workspace.newWindow(directory: URL(fileURLWithPath: host.directory), hosts: hosts,
                            hostID: host.id, skipsSessionPicker: true)
    }

    @Published private(set) var ready = Bundle.main.bundleIdentifier != "dev.mxcl.portal.terminal"
    private var pendingFolders: [URL] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        // AppUpdater briefly launches the replacement to validate it. The probe
        // must not reconnect sessions or change the saved workspace.
        if NSRunningApplication(processIdentifier: getppid())?.bundleIdentifier == "dev.mxcl.portal.terminal" { return }
        Task {
            while !ready {
                do {
                    try await Task.detached { try RexStartup.check() }.value
                    Self.importBetaDefaults()
                    ready = true
                } catch {
                    let alert = NSAlert()
                    alert.messageText = "Portal couldn’t connect to Rex"
                    alert.informativeText = error.localizedDescription + "\n\nYour saved windows will be preserved."
                    alert.addButton(withTitle: "Retry")
                    alert.addButton(withTitle: "Rex Website")
                    alert.addButton(withTitle: "Quit")
                    switch alert.runModal() {
                    case .alertFirstButtonReturn: continue
                    case .alertSecondButtonReturn:
                        NSWorkspace.shared.open(URL(string: "https://www.superlogical.com/rex")!)
                    default: NSApp.terminate(nil); return
                    }
                }
            }
            workspace.updateStandaloneHosts(hosts)
            for directory in pendingFolders { newWindow(directory: directory, skipsSessionPicker: true) }
            pendingFolders.removeAll()
            if !openedWindow { newWindow(restoringWindows: true) }
            if Bundle.main.bundleIdentifier == "dev.mxcl.portal.terminal" { startUpdateChecks() }
        }
    }

    // The former standalone terminal shares our bundle ID, but its windows
    // belong to another daemon. Import only Rex-backed beta preferences.
    static func importBetaDefaults(into defaults: UserDefaults = .standard) {
        guard !defaults.bool(forKey: "importedRexPortalDefaults") else { return }
        let beta = defaults.persistentDomain(forName: "dev.mxcl.rex-portal.terminal") ?? [:]
        for key in ["rexTerminalWindows", "allowCompletionScripts"] where defaults.object(forKey: key) == nil {
            if let value = beta[key] { defaults.set(value, forKey: key) }
        }
        defaults.set(true, forKey: "importedRexPortalDefaults")
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !workspace.activateExistingWindow() {
            newWindow(restoringWindows: !openedWindow)
        }
        return false
    }

    func newWindow(directory: URL = FileManager.default.homeDirectoryForCurrentUser, restoringWindows: Bool = false, skipsSessionPicker: Bool = false) {
        guard ready else { return }
        openedWindow = true
        if restoringWindows, workspace.restoreWindows(hosts: hosts) { return }
        workspace.newWindow(directory: directory, hosts: hosts, skipsSessionPicker: skipsSessionPicker)
    }

    static func acceptsFolder(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) && directory.boolValue
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where Self.acceptsFolder(url) {
            if ready { newWindow(directory: url, skipsSessionPicker: true) }
            else { pendingFolders.append(url) }
        }
    }

    func replaceApp(install: () async throws -> Void) async throws {
        replacingApp = true
        ready = false
        workspace.saveWindows()
        workspace.closeAllWindows()
        defer { replacingApp = false }
        do {
            try await install()
            // AppUpdater schedules termination after returning. Leave ready false
            // so applicationShouldTerminate doesn't overwrite the snapshot.
        } catch {
            ready = true
            newWindow(restoringWindows: true)
            throw error
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if replacingApp { return .terminateCancel }
        if ready && openedWindow { workspace.saveWindows() }
        return .terminateNow
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { !replacingApp }
}
#else
@main enum PortalTerminalApp { static func main() {} }
#endif
