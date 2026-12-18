#if os(macOS)
import AppKit
import SwiftUI
import PortalTerminal

@main
struct PortalTerminalApp: App {
    @NSApplicationDelegateAdaptor(TerminalDelegate.self) private var delegate
    var body: some Scene {
        Settings { Text("Rex Portal uses local terminal sessions.").padding() }
        .commands {
            TerminalCommands(workspace: delegate.workspace, enabled: true,
                managesTabs: true, newWindow: { delegate.newWindow() })
        }
    }
}

@MainActor
final class TerminalDelegate: NSObject, NSApplicationDelegate, ObservableObject {
    let workspace = TerminalWorkspace()
    private var openedWindow = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        DispatchQueue.main.async { if !self.openedWindow { self.newWindow(restoringWindows: true) } }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !workspace.activateExistingWindow() {
            newWindow(restoringWindows: !openedWindow)
        }
        return false
    }

    func newWindow(directory: URL = FileManager.default.homeDirectoryForCurrentUser, command: String? = nil, restoringWindows: Bool = false, skipsSessionPicker: Bool = false) {
        openedWindow = true
        if restoringWindows, workspace.restoreWindows(hosts: []) { return }
        workspace.newWindow(directory: directory, command: command, hosts: [], skipsSessionPicker: skipsSessionPicker)
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            guard url.isFileURL else { continue }
            var directory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) else { continue }
            let command = directory.boolValue ? nil : "'" + url.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
            newWindow(directory: directory.boolValue ? url : url.deletingLastPathComponent(), command: command, skipsSessionPicker: true)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        workspace.saveWindows()
        return .terminateNow
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
#else
@main enum PortalTerminalApp { static func main() {} }
#endif
