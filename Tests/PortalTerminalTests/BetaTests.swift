import Foundation
import Testing
@testable import PortalTerminal
@testable import PortalTerminalApp

struct BetaTests {
    @Test @MainActor func finderOnlyOpensDirectories() {
        #expect(TerminalDelegate.acceptsFolder(FileManager.default.temporaryDirectory))
        #expect(!TerminalDelegate.acceptsFolder(URL(fileURLWithPath: "/bin/sh")))
        #expect(!TerminalDelegate.acceptsFolder(URL(string: "https://example.org/")!))
    }

    @Test func completionArgumentsStayLiteral() {
        let line = ShellCommandRunner.quotedCommand(["echo", "a'b", "$(pwd); echo", ""])
        #expect(line == #"'echo' 'a'\''b' '$(pwd); echo' ''"#)
    }

    @Test func eraseRemovesRecallAndDatesWithoutDiscardingShell() {
        let lifecycle = CommandLifecycle(cwd: "/tmp", commandCount: 1,
                                         lastCommandAt: .now, commandHistory: ["old"])
        lifecycle.apply(.shellReady(cwd: nil))
        lifecycle.apply(.previousHistory(draft: "draft"))
        lifecycle.apply(.eraseSessionHistory)
        #expect(lifecycle.state.commandHistory.isEmpty)
        #expect(lifecycle.state.commandRunDates.isEmpty)
        #expect(lifecycle.state.commandHistoryDraft.isEmpty)
        #expect(lifecycle.state.commandCount == 1)
        #expect(lifecycle.state.isShellReady)
    }

    @Test func dependencyFailures() {
        #expect(throws: RexError.self) { try RexStartup.verifyCLI(at: "/nonexistent/Rex.app/rex") }
        #expect(throws: RexError.self) { try RexStartup.verifyCLI(at: "/bin/sh") }
        #expect(throws: RexError.self) {
            try RexServer(rex_version: "1.0.1", api_revision: 31, commit: "other").validate()
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["REX_PORTAL_INTEGRATION"] == "1"))
    func installedRex() throws { try RexStartup.check() }
}
