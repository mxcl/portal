import Foundation
import Testing
@testable import PortalTerminal

struct RexStreamTests {
    @Test func unknownBuildUsesPolling() {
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
        func wait(for substring: String) async throws {
            for _ in 0..<120 {
                if value().contains(substring) { return }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw RexError("Missing output \(substring.debugDescription)")
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["REX_PORTAL_INTEGRATION"] == "1"))
    func streamThenFallbackThenRestore() async throws {
        let id = UUID().uuidString
        let helper = URL(fileURLWithPath: "TerminalHelpers/target/release/portal-rex-stream")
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
        session.writeEnvelope(PortalCommandEnvelope.shellScript(for: #"printf 'FIRST\rFINAL\n'; false"#))
        try await first.wait(for: "\u{1b}]133;D;1\u{7}")
        #expect(first.value().contains("FIRST\rFINAL"))
        let stats = session.diagnostics()
        #expect(stats.streamedBytes > 0)
        #expect(stats.snapshots == 0)
        let target = try RexBinding.load(id)
        #expect(target.backend == "stream")
        let capture = try RexClient.run(["capture", "-b", target.block, "--trim"])
        #expect(!String(decoding: capture, as: UTF8.self).contains("~RP"))
        session.stop()
        _ = session.diagnostics()

        // Simulate a broken data helper while the control connection is healthy.
        let fallback = Log()
        let polling = try await open(false, missing, fallback)
        defer { polling.stop() }
        #expect(try RexBinding.load(id).backend == "poll")
        polling.writeCommand("echo FALLBACK_OK")
        try await fallback.wait(for: "\u{1b}]133;D;0\u{7}")
        #expect(fallback.value().contains("FALLBACK_OK"))
        #expect(polling.diagnostics().snapshots > 0)
        polling.stop()
        _ = polling.diagnostics()

        let restored = Log()
        let reopened = try await open(false, helper, restored)
        defer { reopened.stop() }
        #expect(try RexBinding.load(id).block == target.block)
        #expect(restored.value().components(separatedBy: "FIRST\rFINAL").count == 2)
        #expect(restored.value().components(separatedBy: "FALLBACK_OK").count == 2)
        reopened.writeCommand("echo STREAM_AGAIN; sleep 0.6; (exit 42)")
        try await restored.wait(for: "STREAM_AGAIN")
        #expect(reopened.diagnostics().snapshots == 0)
        reopened.stop()
        _ = reopened.diagnostics()
        try await Task.sleep(for: .seconds(1))
        let cold = Log()
        let final = try await open(false, helper, cold)
        defer { final.stop() }
        try await cold.wait(for: "\u{1b}]133;D;42\u{7}")
        #expect(cold.value().contains("Output may be missing"))
        #expect(final.diagnostics().snapshots == 0)
        final.stop()
        _ = final.diagnostics()
    }
}
