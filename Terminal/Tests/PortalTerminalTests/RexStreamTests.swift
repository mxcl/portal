import Foundation
import Testing
@testable import PortalTerminal

struct RexStreamTests {
    @Test @MainActor func embeddedProjectControls() {
        #expect(TerminalViewController.referenceInsertionSelfTest())
        #expect(TerminalViewController.paletteCommandPrefillSelfTest())
        #expect(TerminalViewController.projectActivitySelfTest())
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["REX_PORTAL_INTEGRATION"] == "1"))
    func attachToAgentWithoutShellSetup() async throws {
        let id = "agent-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        try RexAgentSession.launch(id: id, directory: URL(fileURLWithPath: "/tmp"),
                                   executable: URL(fileURLWithPath: "/bin/sh"),
                                   environment: ["STARGATE_TEST": "agent-live"])
        let target = try RexAgentSession.resolve(id)
        defer { try? target.close() }
        #expect(try !RexBinding.list().contains { $0.sessionID == target.id })
        #expect(throws: RexError.self) { try PtySession.lookup(.local(target.id)) }
        let app = try #require(ProcessInfo.processInfo.environment["REX_PORTAL_TEST_APP"])
        let helper = URL(fileURLWithPath: app).appendingPathComponent("Contents/Helpers/portal-rex-stream")
        let session = PtySession(sessionRef: .local(id), streamHelper: helper)
        defer { session.stop() }
        let log = Log()
        session.onHistoryOutput = log.append
        session.onOutput = log.append
        try await withCheckedThrowingContinuation { (completion: CheckedContinuation<Void, Error>) in
            session.start(shellPath: "/bin/false", create: false, workingDirectory: URL(fileURLWithPath: "/")) {
                completion.resume(with: $0)
            }
        }
        try await log.wait(for: "133;C;Y29kZXg=")
        session.write("echo $STARGATE_TEST\r")
        try await log.wait(for: "agent-live")
        #expect(session.streamPID != nil)
    }

    @Test func remoteRexRoutes() throws {
        let hosts = Data(#"{"hosts":[{"host":{"label":"Work","endpoints":["ssh://work","https://work.example.ts.net"]}}]}"#.utf8)
        #expect(try RexRemote.endpoint(for: "work", hosts: hosts) == "https://work.example.ts.net")
        #expect(throws: RexError.self) { try RexRemote.endpoint(for: "missing", hosts: hosts) }
        #expect(RexRemote.allowed("http://100.64.0.1:7297"))
        for endpoint in ["ssh://work", "http://localhost:8080", "https://example.org", "http://100.128.0.1:7297",
                         "http://100.64.0.1:7297/path", "https://other@work.example.ts.net"] {
            #expect(!RexRemote.allowed(endpoint))
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["REX_REMOTE_HOSTS"] != nil))
    func remoteRexShell() async throws {
        let env = ProcessInfo.processInfo.environment
        let helper = URL(fileURLWithPath: try #require(env["REX_REMOTE_HELPER"]))
        let discovered = env["PORTAL_DISCOVERY_TEST"] == nil ? nil : try await RexCandidate.discover()
        for entry in try #require(env["REX_REMOTE_HOSTS"]).split(separator: ",") {
            let fields = entry.components(separatedBy: ":")
            try #require(fields.count == 3)
            let host: TerminalHost
            if let discovered {
                let candidate = try #require(discovered.first { $0.label.lowercased() == fields[0].lowercased() })
                host = try candidate.pair(directory: fields[1])
            } else {
                host = TerminalHost(id: UUID().uuidString, name: fields[0], peer: fields[0], directory: fields[1])
            }
            PtySession.configureHosts([host])
            defer { PtySession.configureHosts([]) }
            let ref = SessionRef(location: .remoteHost(host.id), sessionID: UUID().uuidString)
            func open(_ create: Bool, _ log: Log) async throws -> PtySession {
                let session = PtySession(sessionRef: ref, streamHelper: helper)
                session.onHistoryOutput = log.append
                session.onOutput = log.append
                try await withCheckedThrowingContinuation { (completion: CheckedContinuation<Void, Error>) in
                    session.start(shellPath: "/bin/false", create: create,
                                  workingDirectory: URL(fileURLWithPath: host.directory)) {
                        completion.resume(with: $0)
                    }
                }
                return session
            }
            defer { try? RexBinding.load(ref.sessionID).close() }
            let log = Log()
            let session = try await open(true, log)
            defer { session.stop() }
            let target = try RexBinding.load(ref.sessionID)
            let remote = try #require(target.remote)
            #expect(try !RexClient.sessionIDs().contains(target.session))
            #expect(try RexClient.sessionIDs(endpoint: remote.endpoint).contains(target.session))
            let entries = try PtySession.directoryEntries(hostID: host.id, path: "/bin", prefix: "sh", files: true)
            #expect(entries.contains { $0.name == "sh" && $0.file == true })
            #expect(try PtySession.listSessions(location: ref.location).contains { $0.sessionID == ref.sessionID })
            session.writeEnvelope(PortalCommandEnvelope.shellBootstrapScript)
            try await log.wait(for: "\u{1b}]133;R;\u{7}")
            session.writeCommand(#"saved_pid=$$; echo "REMOTE-$(uname -s)-$PWD"; false"#)
            try await log.wait(for: "REMOTE-\(fields[2])-\(host.directory)")
            try await log.wait(for: "\u{1b}]133;D;1\u{7}")
            session.resize(rows: 43, cols: 131)
            session.writeCommand("stty size")
            try await log.wait(for: "43 131")
            try await log.wait(for: "\u{1b}]133;D;0\u{7}")
            let events = Log()
            session.onConnectionChange = { events.append($0 ? "up" : "down ") }
            let pid = try #require(session.streamPID)
            #expect(kill(pid, SIGTERM) == 0)
            try await events.wait(for: "down up")
            session.writeCommand("echo RECONNECTED-$(uname -s)")
            try await log.wait(for: "RECONNECTED-\(fields[2])")
            try await log.wait(for: "\u{1b}]133;D;0\u{7}", count: 2)
            session.stop()
            let restored = Log()
            let reopened = try await open(false, restored)
            defer { reopened.stop() }
            try await restored.wait(for: "REMOTE-\(fields[2])-\(host.directory)")
            reopened.writeCommand(#"test "$saved_pid" = "$$" && echo RESUMED-$(uname -s)"#)
            try await restored.wait(for: "RESUMED-\(fields[2])")
            print("Verified direct Rex streaming, cwd, status, resize, history and shell reuse on \(host.name)")
        }
    }

    #if DEBUG
    @Test(.enabled(if: ProcessInfo.processInfo.environment["REX_PORTAL_INTEGRATION"] == "1"))
    @MainActor func colorQueriesDoNotBecomeShellInput() async throws {
        let app = try #require(ProcessInfo.processInfo.environment["REX_PORTAL_TEST_APP"])
        let helper = URL(fileURLWithPath: app).appendingPathComponent("Contents/Helpers/portal-rex-stream")
        let ref = SessionRef.local(UUID().uuidString)
        let session = PtySession(sessionRef: ref, streamHelper: helper)
        let owner = TerminalViewController.outputSessionForTesting(session, ref: ref)
        defer {
            withExtendedLifetime(owner) {}
            session.stop()
            try? RexBinding.load(ref.sessionID).close()
        }
        let log = Log()
        let render = try #require(session.onOutput)
        session.onOutput = { text in log.append(text); render(text) }
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            session.start(shellPath: "/bin/zsh", create: true, workingDirectory: URL(fileURLWithPath: "/tmp")) {
                done.resume(with: $0)
            }
        }
        session.writeEnvelope(PortalCommandEnvelope.shellBootstrapScript)
        try await log.wait(for: "\u{1b}]133;R;\u{7}")
        // The program has stopped reading when its output reaches the client.
        session.writeCommand(#"stty echo; printf '\033]11;?\007\033]10;?\033\\'; sleep 0.6; stty -echo"#)
        try await log.wait(for: "\u{1b}]133;D;0\u{7}")
        #expect(log.value().contains("\u{1b}]11;?"))
        session.writeCommand("printf 'clean-next-command\\n'")
        try await log.wait(for: "clean-next-command")
        try await log.wait(for: "\u{1b}]133;D;0\u{7}", count: 2)
        for reply in ["]11;rgb:", "]10;rgb:"] {
            let echoed = log.value().contains(reply)
            #expect(!echoed, "Unexpected color reply in shell input \(reply)")
        }
    }
    #endif

    @Test func terminalQueriesAreInvisible() {
        #expect(TerminalOutputProcessor.terminalQueriesAreInvisibleSelfTest())
    }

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
    func missingLocalShellRestoresHistory() async throws {
        let id = UUID().uuidString
        let app = ProcessInfo.processInfo.environment["REX_PORTAL_TEST_APP"] ?? ".build/Portal.app"
        let helper = URL(fileURLWithPath: app).appendingPathComponent("Contents/Helpers/portal-rex-stream")
        let missing = helper.appendingPathExtension("missing")
        func open(_ create: Bool, _ executable: URL, _ log: Log) async throws -> PtySession {
            let session = PtySession(sessionRef: .local(id), streamHelper: executable)
            session.onReady = { log.append($0 ? "FRESH" : "ATTACHED") }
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
        try await first.wait(for: "FRESH")
        session.writeEnvelope(PortalCommandEnvelope.shellBootstrapScript)
        try await first.wait(for: "\u{1b}]133;R;\u{7}")
        let command = "export OLD_FLAG=stale; echo ORIGINAL"
        session.writeCommand(command)
        try await first.wait(for: "\u{1b}]133;D;0\u{7}")
        session.updateState(title: "test", cwd: "/tmp", createdAt: Date(), commandCount: 1,
                            lastCommandAt: Date(), runningCommand: nil, commandHistory: [command])
        session.stop()
        #expect(session.streamPID == nil)
        let old = try RexBinding.load(id)
        _ = try RexClient.run(["kill", old.session])
        try RexJournal(url: old.journalURL).append("\u{1b}]133;C;c2xlZXAgMTA=\u{7}")
        let before = try Data(contentsOf: old.journalURL)
        await #expect(throws: (any Error).self) { try await open(false, missing, Log()) }
        #expect(try RexBinding.load(id).session == old.session)
        #expect(try Data(contentsOf: old.journalURL) == before)

        let second = Log()
        let recovered = try await open(false, helper, second)
        defer { recovered.stop() }
        try await second.wait(for: "FRESH")
        let new = try RexBinding.load(id)
        #expect(new.session != old.session)
        #expect(new.metadata.commandHistory == [command])
        #expect(try Data(contentsOf: new.journalURL).starts(with: before))
        #expect(second.value().contains("ORIGINAL"))
        #expect(second.value().contains("[Previous shell ended]"))
        recovered.writeEnvelope(PortalCommandEnvelope.shellBootstrapScript)
        try await second.wait(for: "\u{1b}]133;R;\u{7}", count: 2)
        recovered.writeCommand(#"test -z "$OLD_FLAG" && echo RECOVERED"#)
        try await second.wait(for: "RECOVERED")
        try await second.wait(for: "\u{1b}]133;D;0\u{7}", count: 2)
        recovered.stop()
        #expect(recovered.streamPID == nil)
        let third = Log()
        let reopened = try await open(false, helper, third)
        defer { reopened.stop() }
        try await third.wait(for: "ATTACHED")
        #expect(try RexBinding.load(id).session == new.session)
        #expect(third.value().contains("RECOVERED"))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["REX_PORTAL_INTEGRATION"] == "1"))
    func streamReconnectAndRestore() async throws {
        let id = UUID().uuidString
        let app = ProcessInfo.processInfo.environment["REX_PORTAL_TEST_APP"] ?? ".build/Portal.app"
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
