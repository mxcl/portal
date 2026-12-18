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

    @Test func foreignMarkersCannotFinishCommandsOrInjectTypeahead() {
        let id = UUID()
        let raw = "hi\u{1b}]133;I;YWJj\u{7}\u{1b}]133;D;0\u{1b}\\ok\u{1b}]133;broken" +
            "\u{1b}]133;\(id.uuidString);D;42\u{7}"
        var filter = LivePortalMarkers(id: id)
        let result = raw.map { filter.consume(String($0)) }.joined()
        #expect(result == "hiok\u{1b}]133;D;42\u{7}")
    }

    @Test func taggedEnvelopeFitsCanonicalInput() {
        let script = PortalCommandEnvelope.shellScript(for: String(repeating: "🔥'", count: 4096),
            statusURL: URL(fileURLWithPath: "/tmp/" + String(repeating: "s", count: 256)), markerID: UUID())
        #expect(script.split(separator: "\n").allSatisfy { $0.utf8.count < 1024 })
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
