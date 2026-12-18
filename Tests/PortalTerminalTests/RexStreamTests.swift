import Foundation
import Testing
@testable import PortalTerminal

struct RexStreamTests {
    @Test func unknownBuildIsUnsupported() {
        #expect(!RexServer(rex_version: "1.0.1", api_revision: 31, commit: "different").supported)
        #expect(!RexServer(rex_version: "2", api_revision: 32, commit: "future").supported)
    }

    @Test func utf8AcrossPipeReads() {
        let text = "a🔥Ø東京\u{1b}]133;D;0\u{7}"
        let bytes = Data(text.utf8)
        for split in 0...bytes.count {
            var decoder = StreamTextDecoder()
            let first = decoder.consume(bytes.prefix(split))
            let last = decoder.consume(bytes.suffix(from: split))
            #expect(first + last == text)
        }
    }

    @Test func vimErasesArrowIndicatorOnSharedGrid() async {
        let processor = TerminalOutputProcessor()
        let log = Log()
        processor.onEvent = { event in
            if case .snapshot(let snapshot) = event, snapshot.isAlternateScreenActive {
                log.append(snapshot.plainText + "|")
            }
        }
        processor.resize(rows: 44, cols: 137)
        // Actual Vim showcmd paint/erase at the bottom of Rex.app's larger grid.
        let vt = "\u{1b}]133;G;59;189\u{7}\u{1b}]133;C;dmk=\u{7}\u{1b}[?1049h" +
            "\u{1b}[1;59rfirst\u{1b}[59;179H~@k\u{1b}[1;1H\u{7}\u{1b}[59;179H   \u{1b}[1;1H"
        await withCheckedContinuation { completion in
            processor.replayShellOutput(vt) { completion.resume() }
        }
        let last = log.value().split(separator: "|").last
        #expect(last?.hasPrefix("first") == true)
        #expect(last?.contains("@k") == false)
        #expect(last?.components(separatedBy: "\n").count == 59)
    }

    @Test func journalBoundsAndClear() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let journal = RexJournal(url: url, limit: 512)
        let start = "\u{1b}]133;C;YWJj\u{7}"
        try journal.append(start + String(repeating: "X", count: 2048))
        let trimmed = try journal.read()
        #expect(trimmed.hasPrefix(start))
        #expect(trimmed.utf8.count < 768)
        try journal.clear()
        #expect(try journal.read() == trimmed)
        try journal.append("\u{1b}]133;D;1\u{7}")
        try journal.clear()
        #expect(try journal.read().isEmpty)
    }

    private final class Log {
        private let lock = NSLock()
        private var text = ""
        func append(_ chunk: String) { lock.withLock { text += chunk } }
        func value() -> String { lock.withLock { text } }
        func wait(for substring: String, count: Int = 1) async throws {
            for _ in 0..<120 {
                if value().components(separatedBy: substring).count > count { return }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw RexError("Missing output \(substring.debugDescription)")
        }
    }

    private func verifySharedVim(_ target: RexBinding, _ session: PtySession, _ log: Log) async throws {
        let other = try RexClient(target)
        defer { withExtendedLifetime(other) {} }
        _ = try other.request("resize", ["rows": 59, "columns": 189])
        _ = try other.request("own", ["block": target.block])
        session.resize(rows: 44, cols: 137)
        try await log.wait(for: "\u{1b}]133;G;59;189\u{7}")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try (1...180).map { "line-\($0)" }.joined(separator: "\n").write(to: file, atomically: true, encoding: .utf8)
        session.writeCommand("/usr/bin/vi -n -i NONE -u NONE '\(file.path)'")
        try await log.wait(for: "\u{1b}]133;G;44;137\u{7}")
        try await log.wait(for: "\u{1b}[?1049h")
        let size = try other.request("size")
        #expect(size["columns"] as? Int == 137)
        #expect(size["rows"] as? Int == 44)
        session.write("\u{1b}OB\u{1b}OA\u{6}")
        try await log.wait(for: "line-50")
        session.write(":q!\r")
        try await log.wait(for: "\u{1b}[?1049l")
        try await log.wait(for: "\u{1b}]133;D;0\u{7}")
        #expect(session.streamPID != nil)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["REX_PORTAL_INTEGRATION"] == "1"))
    func streamReconnectAndRestore() async throws {
        let id = UUID().uuidString
        let app = ProcessInfo.processInfo.environment["REX_PORTAL_TEST_APP"] ?? ".build/Rex Portal.app"
        let helper = URL(fileURLWithPath: app).appendingPathComponent("Contents/Helpers/portal-rex-stream")
        let missing = helper.appendingPathExtension("missing")
        func open(_ create: Bool, _ executable: URL, _ log: Log) async throws -> PtySession {
            let session = PtySession(sessionRef: .local(id), streamHelper: executable)
            session.onHistoryOutput = log.append
            session.onOutput = log.append
            try await withCheckedThrowingContinuation { (completion: CheckedContinuation<Void, Error>) in
                session.start(shellPath: "/bin/zsh", create: create,
                              workingDirectory: URL(fileURLWithPath: "/tmp")) {
                    completion.resume(with: $0)
                }
            }
            return session
        }
        defer { try? RexBinding.load(id).close() }
        let first = Log()
        let session = try await open(true, helper, first)
        defer { session.stop() }
        session.writeEnvelope(PortalCommandEnvelope.shellBootstrapScript)
        try await first.wait(for: "\u{1b}]133;R;\u{7}")
        session.writeEnvelope("PROMPT=''; RPROMPT=''; PS2=''; unsetopt prompt_cr prompt_sp; printf '\\033]133;R;%s\\a' \"$(pwd | base64)\"\n")
        try await first.wait(for: "\u{1b}]133;R;L")
        session.writeCommand(#"saved_pid=$$; printf 'FIRST\rFINAL\n'; false"#)
        try await first.wait(for: "\u{1b}]133;D;1\u{7}")
        #expect(first.value().contains("FIRST\rFINAL"))
        let originalPID = try #require(session.streamPID)
        let target = try RexBinding.load(id)
        let capture = try RexClient.run(["capture", "-b", target.block, "--trim"])
        let visible = String(decoding: capture, as: UTF8.self)
        #expect(!visible.contains("~RP"))
        #expect(!visible.contains("__portal_cmd="))
        try await verifySharedVim(target, session, first)
        // Terminate only this fixture's data helper. The same shell should
        // resume streaming without a new bootstrap or duplicate command.
        let connections = Log()
        session.onConnectionChange = { connections.append($0 ? "connected" : "lost ") }
        #expect(kill(originalPID, SIGTERM) == 0)
        try await connections.wait(for: "lost connected")
        #expect(try #require(session.streamPID) != originalPID)
        session.writeCommand("echo STREAM_RECONNECTED")
        try await first.wait(for: "STREAM_RECONNECTED")
        try await first.wait(for: "\u{1b}]133;D;0\u{7}", count: 2)
        session.updateState(title: "test", cwd: "/tmp", createdAt: Date(), commandCount: 3,
                            lastCommandAt: Date(), runningCommand: nil, commandHistory: ["echo STREAM_RECONNECTED"])
        session.stop()
        #expect(session.streamPID == nil)

        // A failed cold attachment must leave the binding and journal intact.
        let before = try Data(contentsOf: target.journalURL)
        await #expect(throws: (any Error).self) { try await open(false, missing, Log()) }
        #expect(try Data(contentsOf: target.journalURL) == before)
        #expect(try RexBinding.load(id).metadata.commandHistory == ["echo STREAM_RECONNECTED"])
        #expect(try target.blocks().contains(target.block))

        let restored = Log()
        let reopened = try await open(false, helper, restored)
        defer { reopened.stop() }
        #expect(try RexBinding.load(id).block == target.block)
        #expect(restored.value().components(separatedBy: "FIRST\rFINAL").count == 2)
        #expect(restored.value().components(separatedBy: "STREAM_RECONNECTED").count == 2)
        reopened.writeCommand(#"test "$saved_pid" = "$$" && echo STREAM_AGAIN; sleep 0.6; (exit 42)"#)
        try await restored.wait(for: "STREAM_AGAIN")
        #expect(reopened.streamPID != nil)
        reopened.stop()
        #expect(reopened.streamPID == nil)
        try await Task.sleep(for: .seconds(1))
        let cold = Log()
        let final = try await open(false, helper, cold)
        defer { final.stop() }
        try await cold.wait(for: "\u{1b}]133;D;42\u{7}")
        #expect(cold.value().contains("Output may be missing"))
        #expect(final.streamPID != nil)
        try final.eraseSessionHistory()
        #expect(try RexBinding.load(id).metadata.commandHistory.isEmpty)
        #expect(try RexJournal(url: target.journalURL).read().isEmpty)
        final.writeCommand("echo AFTER_ERASE")
        try await cold.wait(for: "AFTER_ERASE")
        final.stop()
        #expect(final.streamPID == nil)
    }
}
