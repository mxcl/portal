#if os(macOS)
import AppKit
import CryptoKit
import Combine
import SwiftUI

/// The peer name identifies a direct host in Rex.
public struct TerminalHost: Codable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let peer: String
    public let directory: String

    let pinned: RexRemote?
    let node: TailnetPeer?

    /// Standalone hosts must never fall back to a mutable Rex label.
    public var isPaired: Bool {
        guard let node, let pinned, node.id == id, !id.isEmpty,
              RexRemote.allowed(pinned.endpoint),
              let address = URLComponents(string: pinned.endpoint)?.host else { return false }
        return address == node.address || address.lowercased() == node.dns
    }

    public init(id: String, name: String, peer: String, directory: String) {
        self.init(id: id, name: name, peer: peer, directory: directory, pinned: nil, node: nil)
    }

    init(id: String, name: String, peer: String, directory: String, pinned: RexRemote?, node: TailnetPeer?) {
        self.pinned = pinned
        self.node = node
        self.id = id
        self.name = name
        self.peer = peer
        self.directory = directory
    }
}

/// A command belongs to an exact project terminal session, even when tabs share a cwd.
public struct ProjectTerminalCommand: Identifiable, Sendable {
    public let project: String
    public let directory: URL
    public let hostID: String?
    public let command: String
    public let terminalLabel: String
    let sessionRef: SessionRef
    public var lastRunAt: Date? = nil
    public var historyIndex: Int = 0
    public var id: String {
        [project, directory.path, hostID ?? "local", String(describing: sessionRef.location),
         sessionRef.sessionID, command].joined(separator: "\0")
    }
}

/// Owns project terminals for the lifetime of the app, including while another pane is visible.
@MainActor
public final class TerminalWorkspace: ObservableObject {
    /// Reuse the project observer instead of launching a separate Git command per terminal.
    public func updateGitStatus(hostID: String, projects: [String: (String, Bool, Int, Int)]) {
        GitDirectoryStateProvider.updateProjects(host: hostID, projects: projects.mapValues {
            .init(branch: $0.0, isDirty: $0.1, insertions: $0.2, deletions: $0.3)
        })
    }

    public enum Activity { case running, unviewed }
    @Published public private(set) var projectActivities: [String: Activity] = [:]
    public enum TerminalState { case active, waiting }
    @Published public private(set) var projectTerminalStates: [String: TerminalState] = [:]
    @Published public private(set) var projectOutputAt: [String: Date] = [:]

    func recordProjectOutput(_ project: String, at date: Date = Date()) {
        // Coalesce busy streams; the sidebar needs a visible pulse, not every byte.
        if let previous = projectOutputAt[project], date.timeIntervalSince(previous) < 0.2 { return }
        projectOutputAt[project] = date
    }

    private var controllerProjects: [String: String] = [:]

    private func refreshProjectActivity(_ project: String) {
        let activities = controllers.compactMap { key, controller in
            controllerProjects[key] == project ? controller.projectActivity : nil
        }
        projectActivities[project] = activities.contains(.running) ? .running : activities.first
        let states = controllers.compactMap { key, controller in
            controllerProjects[key] == project ? controller.projectTerminalState : nil
        }
        projectTerminalStates[project] = states.contains(.active) ? .active : states.first
    }

    private var controllers: [String: TerminalViewController] = [:]
    private var activeController: TerminalViewController?
    private var windows: [NSWindow] = []
    private struct ClosedWindow {
        let session: SessionCatalog.Record?
        let directory: URL
        let hostID: String?
        let hosts: [TerminalHost]
    }
    private var closedWindows: [ClosedWindow] = []
    @Published public private(set) var canReopenClosedTab = false
    public var focusedWindow: NSWindow? { NSApp.keyWindow as? StandaloneTerminalWindow }


    @Published fileprivate var standaloneFocused = false
    @Published fileprivate var inFullScreen = false
    private var focusObserver: AnyCancellable?

    public init() {
        focusObserver = NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)
            .merge(with: NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification))
            .merge(with: NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification))
            .merge(with: NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification))
            .sink { [weak self] notification in
                guard let self, let window = notification.object as? NSWindow else { return }
                // NSApp.keyWindow can still be nil or point to the previous tab here.
                switch notification.name {
                case NSWindow.didBecomeKeyNotification:
                    standaloneFocused = window is StandaloneTerminalWindow
                    if let controller = activeController, controller.isViewLoaded, controller.view.window === window {
                        controller.windowDidBecomeActive()
                    }
                case NSWindow.didResignKeyNotification:
                    standaloneFocused = false
                    return
                default:
                    guard window.isKeyWindow else { return }
                }
                inFullScreen = window.styleMask.contains(.fullScreen)
            }
    }

    struct SavedWindow: Codable {
        var tabs: [SavedTab]
        var selectedIndex: Int
        var frame: String
    }

    struct SavedTab: Codable {
        var session: SessionCatalog.Record?
        var directory: URL
        var hostID: String?
    }

    private var closingSnapshot: [SavedWindow]?

    fileprivate func closeWindowGroup(_ window: NSWindow) {
        // AppKit dismantles the tab group before the app delegate saves on quit.
        let group = window.tabGroup?.windows ?? [window]
        if group.count == windows.count {
            closingSnapshot = windowSnapshot()
        }
        for tab in group where tab !== window { tab.close() }
        window.close()
    }

    // The standalone app owns this snapshot; embedded terminals keep their own catalog.
    public func saveWindows(defaults: UserDefaults = .standard) {
        let saved = closingSnapshot ?? windowSnapshot()
        do {
            defaults.set(try JSONEncoder().encode(saved), forKey: "rexTerminalWindows")
        } catch {
            NSLog("Failed to save terminal windows: \(error)")
        }
    }

    private func windowSnapshot() -> [SavedWindow] {
        var seen = Set<ObjectIdentifier>()
        return windows.compactMap { window -> SavedWindow? in
            guard !seen.contains(ObjectIdentifier(window)) else { return nil }
            let group = (window.tabGroup?.windows ?? [window]).filter { candidate in
                windows.contains { $0 === candidate }
            }
            group.forEach { seen.insert(ObjectIdentifier($0)) }
            let tabs = group.compactMap { window -> SavedTab? in
                guard let controller = window.contentViewController as? TerminalViewController else { return nil }
                return SavedTab(session: controller.windowSessionRecord, directory: controller.windowDirectory,
                                hostID: controller.windowHostID)
            }
            return SavedWindow(tabs: tabs,
                selectedIndex: group.firstIndex { $0 === window.tabGroup?.selectedWindow } ?? 0,
                frame: NSStringFromRect(window.frame))
        }
    }

    @discardableResult
    public func restoreWindows(hosts: [TerminalHost], defaults: UserDefaults = .standard) -> Bool {
        guard let data = defaults.data(forKey: "rexTerminalWindows") else { return false }
        do {
            let saved = try JSONDecoder().decode([SavedWindow].self, from: data)
            var restored = false
            for group in saved {
                var parent: NSWindow?
                var selected: NSWindow?
                for (index, tab) in group.tabs.enumerated() {
                    openWindow(directory: tab.directory, hosts: hosts, hostID: tab.hostID,
                               restoredSession: tab.session, tabbedWith: parent)
                    guard let window = windows.last else { continue }
                    if parent == nil {
                        parent = window
                        window.setFrame(NSRectFromString(group.frame), display: true)
                    }
                    parent = window
                    if index == group.selectedIndex { selected = window }
                    restored = true
                }
                selected?.makeKeyAndOrderFront(nil)
            }
            return restored
        } catch {
            NSLog("Failed to restore terminal windows: \(error)")
            return false
        }
    }

    public func closeAllWindows() {
        // These tabs will be restored together. Keep them out of Reopen Closed Tab.
        for window in windows {
            (window as? StandaloneTerminalWindow)?.onClose = nil
            window.close()
        }
        windows.removeAll()
    }

    public func activateExistingWindow() -> Bool {
        guard let window = NSApp.orderedWindows.first(where: { candidate in
            windows.contains { $0 === candidate }
        }) ?? windows.last else { return false }
        let selected = window.tabGroup?.selectedWindow ?? window
        if selected.isMiniaturized { selected.deminiaturize(nil) }
        selected.makeKeyAndOrderFront(nil)
        return true
    }

    public func newWindow(directory: URL = FileManager.default.homeDirectoryForCurrentUser, command: String? = nil, hosts: [TerminalHost] = [], hostID: String? = nil, skipsSessionPicker: Bool = false) {
        openWindow(directory: directory, command: command, hosts: hosts, hostID: hostID, skipsSessionPicker: skipsSessionPicker)
    }

    private var standaloneHosts: [TerminalHost]?

    public func updateStandaloneHosts(_ hosts: [TerminalHost]) {
        standaloneHosts = hosts
        PtySession.configureHosts(hosts)
    }

    public func newTab() {
        guard let parent = focusedWindow else { return }
        newTab(in: parent)
    }

    func newTab(in parent: NSWindow) {
        guard let controller = parent.contentViewController as? TerminalViewController else { return }
        openWindow(directory: FileManager.default.homeDirectoryForCurrentUser, hosts: standaloneHosts ?? controller.windowHosts,
                   hostID: nil, tabbedWith: parent)
    }

    public func reopenClosedTab() { reopenClosedTab(in: focusedWindow) }

    func reopenClosedTab(in parent: NSWindow?) {
        guard let closed = closedWindows.popLast() else { return }
        canReopenClosedTab = !closedWindows.isEmpty
        openWindow(directory: closed.directory, hosts: standaloneHosts ?? closed.hosts, hostID: closed.hostID,
                   restoredSession: closed.session, tabbedWith: parent)
    }

    private func openWindow(directory: URL, command: String? = nil, hosts: [TerminalHost], hostID: String?,
                            skipsSessionPicker: Bool = false, restoredSession: SessionCatalog.Record? = nil, tabbedWith parent: NSWindow? = nil) {
        PtySession.configureHosts(hosts)
        let controller = TerminalViewController(restoresPersistedWindow: false, initialDirectory: directory,
            initialHostID: hostID, standalone: true, skipsSessionPicker: skipsSessionPicker, launchCommand: command, sessionHosts: hosts,
            restoredSession: restoredSession)
        controller.otherOpenSessionRefs = { [weak self] in
            Set(self?.windows.compactMap {
                ($0.contentViewController as? TerminalViewController)?.activeSessionRef
            } ?? [])
        }
        let window = StandaloneTerminalWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 760),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.delegate = window
        window.workspace = self
        window.onClose = { [weak self, weak controller, weak window] in
            guard let self, let controller else { return }
            closedWindows.append(ClosedWindow(session: controller.windowSessionRecord,
                directory: controller.windowDirectory, hostID: controller.windowHostID, hosts: controller.windowHosts))
            canReopenClosedTab = true
            windows.removeAll { $0 === window }
        }
        window.title = "Terminal"
        window.backgroundColor = .clear
        window.isOpaque = false
        window.isRestorable = false
        window.isReleasedWhenClosed = false
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.toolbar = NSToolbar(identifier: "dev.mxcl.portal.terminal.titlebar")
        window.toolbarStyle = .unifiedCompact
        window.titlebarSeparatorStyle = .none
        // New Window must remain separate even when the system prefers tabs.
        // Explicit New Tab below opts into AppKit's native tab group.
        window.tabbingIdentifier = "dev.mxcl.portal.terminal"
        window.tabbingMode = .disallowed
        window.contentViewController = controller
        window.contentMinSize = NSSize(width: 760, height: 480)
        // Installing the controller sizes the window to its initially unsized view.
        // Apply the launch size after attachment, before centering or native tabbing.
        window.setContentSize(NSSize(width: 1120, height: 760))
        let closeButton = window.standardWindowButton(.closeButton)
        closeButton?.target = window
        closeButton?.action = #selector(StandaloneTerminalWindow.closeWindowGroup)
        closingSnapshot = nil
        windows.append(window)
        if let parent {
            parent.tabbingMode = .preferred
            window.tabbingMode = .preferred
            parent.addTabbedWindow(window, ordered: .above)
        } else {
            window.center()
        }
        window.makeKeyAndOrderFront(nil)
        window.tabbingMode = .automatic
        NSApp.activate(ignoringOtherApps: true)
    }

    public func commandHistory(project: String, directory: URL, hosts: [TerminalHost], host: TerminalHost? = nil) -> [ProjectTerminalCommand] {
        let controller = controller(project: project, directory: directory, hosts: hosts, host: host, activates: false)
        return controller.paletteHistory.flatMap { record in
            var seen = Set<String>()
            return (record.commandHistory ?? []).enumerated().reversed().compactMap { index, command -> ProjectTerminalCommand? in
                guard !command.isEmpty, seen.insert(command).inserted else { return nil }
                return ProjectTerminalCommand(project: project, directory: directory, hostID: host?.id,
                    command: command, terminalLabel: "\(record.resolvedRef.hostName ?? "This Mac") · \(record.title)",
                    sessionRef: record.resolvedRef,
                    lastRunAt: record.commandRunDates?[command] ?? (index == (record.commandHistory?.count ?? 0) - 1 ? record.lastCommandAt : nil),
                    historyIndex: index)
            }
        }
    }

    public func prepareCommand(_ command: ProjectTerminalCommand, hosts: [TerminalHost]) async -> Bool {
        let host = command.hostID.flatMap { id in hosts.first { $0.id == id } }
        guard command.hostID == nil || host != nil else { return false }
        let controller = controller(project: command.project, directory: command.directory, hosts: hosts, host: host, activates: false)
        _ = controller.view
        // A restored session must finish reconnecting/replaying before deciding whether it is idle.
        let deadline = Date().addingTimeInterval(5)
        while controller.paletteCommandIsConnecting(command.sessionRef), Date() < deadline {
            do { try await Task.sleep(for: .milliseconds(20)) } catch { return false }
        }
        guard !Task.isCancelled else { return false }
        return controller.prefillPaletteCommand(command.command, sessionRef: command.sessionRef)
    }

    public func insertReference(_ reference: String, project: String, directory: URL, hosts: [TerminalHost], host: TerminalHost? = nil) -> Bool {
        let controller = controller(project: project, directory: directory, hosts: hosts, host: host, activates: false)
        _ = controller.view
        return controller.insertReference(reference)
    }

    public func focusPreparedCommand(_ command: ProjectTerminalCommand) {
        let path = (command.hostID ?? "local") + ":" + command.directory.standardizedFileURL.path
        controllers[path]?.windowDidAttach()
    }

    public func view(project: String, directory: URL, hosts: [TerminalHost], host: TerminalHost? = nil) -> some View {
        GeometryReader { geometry in
            EmbeddedTerminal(workspace: self, project: project, directory: directory, hosts: hosts, host: host,
                             toolbarInset: geometry.safeAreaInsets.top)
                .background(.background)
                .ignoresSafeArea(.container, edges: .top)
        }
        .id((host?.id ?? "local") + directory.path)
    }

    fileprivate func controller(project: String, directory: URL, hosts: [TerminalHost], host: TerminalHost?, activates: Bool = true) -> TerminalViewController {
        PtySession.configureHosts(hosts)
        let path = (host?.id ?? "local") + ":" + directory.standardizedFileURL.path
        if let controller = controllers[path] {
            if activates { activeController = controller }
            return controller
        }
        let key = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
        let controller = TerminalViewController(windowID: key, restoresPersistedWindow: false,
                                                initialDirectory: directory, initialHostID: host?.id, sessionHosts: hosts)
        controllerProjects[path] = project
        controller.onActivityChange = { [weak self] in self?.refreshProjectActivity(project) }
        controller.onOutputActivity = { [weak self] in self?.recordProjectOutput(project) }
        controllers[path] = controller
        if activates { activeController = controller }
        return controller
    }

    static func findTarget(startingAt responder: NSResponder?) -> TerminalViewController? {
        var current = responder
        while let candidate = current, !(candidate is NSWindow) {
            if let terminal = candidate as? TerminalViewController { return terminal }
            current = candidate.nextResponder
        }
        return nil
    }

    func forgetSavedHistory(for ref: SessionRef) {
        closedWindows.removeAll { $0.session?.resolvedRef == ref }
        canReopenClosedTab = !closedWindows.isEmpty
        saveWindows()
    }

    fileprivate func perform(_ action: Selector) {
        guard let controller = (NSApp.keyWindow?.contentViewController as? TerminalViewController) ?? activeController else { return }
        NSApp.sendAction(action, to: controller, from: nil)
    }
}

final class StandaloneTerminalWindow: NSWindow, NSWindowDelegate {
    weak var workspace: TerminalWorkspace?
    var onClose: (() -> Void)?
    private weak var nativeTabAccessory: NSTitlebarAccessoryViewController?
    private let tabSpacer = NSTitlebarAccessoryViewController()

    // This window has no app-supplied accessories: incoming accessories belong to
    // AppKit's native tab bar. Change its supported placement and size before attachment.
    override func addTitlebarAccessoryViewController(_ accessory: NSTitlebarAccessoryViewController) {
        accessory.layoutAttribute = .right
        nativeTabAccessory = accessory
        if !titlebarAccessoryViewControllers.contains(tabSpacer) {
            tabSpacer.layoutAttribute = .right
            tabSpacer.view = NSView(frame: NSRect(x: 0, y: 0, width: 1, height: 28))
            super.addTitlebarAccessoryViewController(tabSpacer)
        }
        sizeNativeTabs()
        super.addTitlebarAccessoryViewController(accessory)
        if !accessory.view.subviews.contains(where: { $0 is TerminalTabMaterialView }) {
            let material = TerminalTabMaterialView(frame: accessory.view.bounds.insetBy(dx: 8, dy: 4))
            material.autoresizingMask = [.width, .height]
            material.material = .hudWindow
            material.blendingMode = .withinWindow
            material.state = .active
            material.wantsLayer = true
            material.layer?.cornerRadius = material.frame.height / 2
            material.layer?.masksToBounds = true
            accessory.view.addSubview(material, positioned: .below, relativeTo: nil)
        }
    }

    override func removeTitlebarAccessoryViewController(at index: Int) {
        let removingTabs = titlebarAccessoryViewControllers[index] === nativeTabAccessory
        super.removeTitlebarAccessoryViewController(at: index)
        if removingTabs {
            nativeTabAccessory = nil
            if let spacerIndex = titlebarAccessoryViewControllers.firstIndex(of: tabSpacer) {
                super.removeTitlebarAccessoryViewController(at: spacerIndex)
            }
        }
    }

    override var title: String {
        didSet {
            for case let window as StandaloneTerminalWindow in tabGroup?.windows ?? [self] {
                window.sizeNativeTabs()
            }
        }
    }

    override func becomeMain() {
        super.becomeMain()
        sizeNativeTabs()
    }

    func windowDidResize(_ notification: Notification) { sizeNativeTabs() }

    private func sizeNativeTabs() {
        guard let accessory = nativeTabAccessory else { return }
        let windows = tabGroup?.windows ?? [self]
        let titleWidth = windows.map {
            ($0.title as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13)]).width
        }.max() ?? 0
        // AppKit divides this strip among the tabs and handles overflow itself.
        // Equal margins leave room for the traffic lights even in a narrow window.
        let width = min(max(0, frame.width - 200), CGFloat(windows.count) * min(200, max(140, titleWidth + 44)))
        accessory.view.setFrameSize(NSSize(width: width, height: accessory.view.frame.height))
        tabSpacer.view.setFrameSize(NSSize(width: max(0, (frame.width - width) / 2), height: tabSpacer.view.frame.height))
    }


    // A Settings-only SwiftUI scene does not reliably dispatch its menu shortcut
    // for an AppKit-owned window. Keep this in the window's key-equivalent path;
    // implementing newWindowForTab would also restore AppKit's unwanted + button.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown,
           event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "t" where workspace != nil:
                workspace?.newTab(in: self)
                return true
            case "w":
                close()
                return true
            default:
                break
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    @objc func closeWindowGroup() {
        workspace?.closeWindowGroup(self)
    }

    func windowWillClose(_ notification: Notification) {
        onClose?()
        (contentViewController as? TerminalViewController)?.stopAllSessions()
    }

    func windowDidBecomeKey(_ notification: Notification) {
        (contentViewController as? TerminalViewController)?.windowDidBecomeActive()
    }
}

private final class TerminalTabMaterialView: NSVisualEffectView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private struct EmbeddedTerminal: NSViewControllerRepresentable {
    let workspace: TerminalWorkspace
    let project: String
    let directory: URL
    let hosts: [TerminalHost]
    let host: TerminalHost?
    let toolbarInset: CGFloat

    func makeNSViewController(context: Context) -> NSViewController {
        let controller = workspace.controller(project: project, directory: directory, hosts: hosts, host: host)
        controller.toolbarInset = toolbarInset
        return controller
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsViewController: NSViewController, context: Context) -> CGSize? {
        // The transcript scrolls inside the pane. Its intrinsic size does not determine the pane size.
        guard let width = proposal.width, width.isFinite,
              let height = proposal.height, height.isFinite else { return nil }
        return CGSize(width: width, height: height)
    }

    func updateNSViewController(_ controller: NSViewController, context: Context) {
        PtySession.configureHosts(hosts)
        (controller as? TerminalViewController)?.toolbarInset = toolbarInset
    }
}

public struct TerminalCommands: Commands {
    @ObservedObject private var workspace: TerminalWorkspace
    let enabled: Bool
    let hosts: [TerminalHost]
    let nextProjectTerminal: (() -> Void)?
    let newWindow: () -> Void
    let newRemoteWindow: (TerminalHost) -> Void
    let managesTabs: Bool

    public init(workspace: TerminalWorkspace, enabled: Bool, hosts: [TerminalHost] = [],
                managesTabs: Bool = false, newWindow: @escaping () -> Void,
                newRemoteWindow: @escaping (TerminalHost) -> Void = { _ in },
                nextProjectTerminal: (() -> Void)? = nil) {
        self.workspace = workspace
        self.enabled = enabled
        self.hosts = hosts
        self.managesTabs = managesTabs
        self.newWindow = newWindow
        self.newRemoteWindow = newRemoteWindow
        self.nextProjectTerminal = nextProjectTerminal
    }

    private func performFind(_ action: Selector, fallback: NSTextFinder.Action) {
        if let terminal = TerminalWorkspace.findTarget(startingAt: NSApp.keyWindow?.firstResponder) {
            NSApp.sendAction(action, to: terminal, from: nil)
        } else {
            let item = NSMenuItem()
            item.tag = fallback.rawValue
            NSApp.sendAction(#selector(NSTextView.performTextFinderAction(_:)), to: nil, from: item)
        }
    }

    public var body: some Commands {
        CommandGroup(after: .newItem) {
            if managesTabs {
                Button("New Terminal Window", action: newWindow).keyboardShortcut("n")
                if !hosts.isEmpty { Menu("New Terminal Session") {
                    ForEach(hosts, id: \.id) { host in
                        Button(host.name) { newRemoteWindow(host) }
                    }
                } }
                Button("New Tab") { workspace.newTab() }
                    .keyboardShortcut("t").disabled(!workspace.standaloneFocused)
                Button("Reopen Closed Tab") { workspace.reopenClosedTab() }
                    .keyboardShortcut("t", modifiers: [.command, .shift])
                    .disabled(!enabled || !workspace.canReopenClosedTab)
                Button("Close Tab") { workspace.focusedWindow?.close() }
                    .keyboardShortcut("w").disabled(!workspace.standaloneFocused)
                Button("Move Tab to New Window") { workspace.focusedWindow?.moveTabToNewWindow(nil) }
                    .disabled(!workspace.standaloneFocused)
            }
        }
        CommandGroup(after: .toolbar) {
            if managesTabs {
                Button("Show Previous Tab") { workspace.focusedWindow?.selectPreviousTab(nil) }
                    .keyboardShortcut("[", modifiers: [.command, .shift]).disabled(!workspace.standaloneFocused)
                Button("Show Next Tab") { workspace.focusedWindow?.selectNextTab(nil) }
                    .keyboardShortcut("]", modifiers: [.command, .shift]).disabled(!workspace.standaloneFocused)
                Button("Show All Tabs") { workspace.focusedWindow?.toggleTabOverview(nil) }
                    .disabled(!workspace.standaloneFocused)
                Divider()
                Button(workspace.inFullScreen ? "Exit Full Screen" : "Enter Full Screen") { workspace.focusedWindow?.toggleFullScreen(nil) }
                    .keyboardShortcut("f", modifiers: [.control, .command])
                    .disabled(!workspace.standaloneFocused)
            }
            if let nextProjectTerminal {
                Button("Next Project Terminal", action: nextProjectTerminal)
                    .keyboardShortcut("t", modifiers: [.command, .option, .shift])

            }
        }
        CommandGroup(after: .pasteboard) {
            Button("Find…") {
                performFind(#selector(TerminalViewController.findInHistory(_:)), fallback: .showFindInterface)
            }
            .keyboardShortcut("f")
            Button("Find Next") {
                performFind(#selector(TerminalViewController.findNextInHistory(_:)), fallback: .nextMatch)
            }
            .keyboardShortcut("g")
            Button("Find Previous") {
                performFind(#selector(TerminalViewController.findPreviousInHistory(_:)), fallback: .previousMatch)
            }
            .keyboardShortcut("g", modifiers: [.command, .shift])
            Button("Clear Terminal") { workspace.perform(#selector(TerminalViewController.clearActiveTab(_:))) }
                .keyboardShortcut("k").disabled(!enabled)
            Divider()
            Button("Erase Session History…") {
                workspace.perform(#selector(TerminalViewController.eraseSessionHistory(_:)))
            }.disabled(!enabled)
            Button("Clear Shared Command Suggestions…") { workspace.perform(#selector(TerminalViewController.clearCommandHistory(_:))) }
                .disabled(!enabled)
        }
    }
}

#endif
