#if os(macOS)
import AppKit
import AppUpdater

extension TerminalDelegate {
    func startUpdateChecks() {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        updater.allowPrereleases = version?.contains("-") == true
        UserDefaults.standard.register(defaults: ["automaticallyCheckForUpdates": true])
        Task {
            while !Task.isCancelled {
                checkForUpdates(automatic: true)
                try? await Task.sleep(for: .seconds(3600))
            }
        }
    }

    func checkForUpdates(automatic: Bool = false) {
        guard ready, updateStatus == nil else { return }
        let defaults = UserDefaults.standard
        if automatic {
            guard defaults.bool(forKey: "automaticallyCheckForUpdates") else { return }
            if let last = defaults.object(forKey: "lastUpdateCheck") as? Date,
               Date.now.timeIntervalSince(last) < 86400 { return }
        }
        updateStatus = "Checking for Updates…"
        Task {
            defer { updateStatus = nil }
            var installing = false
            do {
                let update = try await updater.check()
                defaults.set(Date.now, forKey: "lastUpdateCheck")
                let alert = NSAlert()
                guard let update else {
                    if !automatic {
                        alert.messageText = "Portal is up to date"
                        alert.runModal()
                    }
                    return
                }
                alert.messageText = "Portal \(update.version) is available"
                alert.informativeText = "Portal will save your windows and reopen them after installing the update."
                // Return may already be on its way to the terminal during a background check.
                let install = alert.addButton(withTitle: "Install and Relaunch")
                if automatic { install.keyEquivalent = "" }
                alert.addButton(withTitle: "Later").keyEquivalent = "\u{1b}"
                guard alert.runModal() == .alertFirstButtonReturn else {
                    await update.discard()
                    return
                }
                installing = true
                updateStatus = "Installing Update…"
                try await installUpdate(update)
            } catch {
                if installing || !automatic { NSAlert(error: error).runModal() }
                else { NSLog("Portal update check failed: %@", error.localizedDescription) }
            }
        }
    }

    private func installUpdate(_ update: Update) async throws {
        let progress = NSAlert()
        progress.messageText = "Updating Portal…"
        progress.informativeText = "Portal will reopen when the update is complete."
        progress.addButton(withTitle: "OK").isHidden = true
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.sizeToFit()
        spinner.startAnimation(nil)
        progress.accessoryView = spinner
        progress.layout()
        progress.window.center()
        progress.window.makeKeyAndOrderFront(nil)
        defer { progress.window.orderOut(nil) }
        let prepared = try await update.prepareInstallation()
        try await replaceApp { try await prepared.installAndRelaunch() }
    }
}
#endif
