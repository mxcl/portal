#if os(macOS)
import Foundation
import Darwin

extension PtySession {
    var supportsBinaryInput: Bool { true }

    func write(_ string: String, suppressEcho: Bool = false) {
        write(Data(string.utf8), suppressEcho: suppressEcho)
    }

    func write(_ data: Data) {
        write(data, suppressEcho: false)
    }
}

final class PtySession {
    var onOutput: ((String) -> Void)?
    var onHistoryOutput: ((String) -> Void)?
    var onGeometry: ((UInt16, UInt16) -> Void)?
    var onExit: ((Int32) -> Void)?
    var onReady: ((Bool) -> Void)?
    var onPresence: ((Int) -> Void)?
    var onInterruptReconciled: (() -> Void)?

    private let sessionRef: SessionRef
    private let queue = DispatchQueue(label: "dev.mxcl.rex-portal.session-client")
    private static let ignoreSIGPIPEOnce: Void = {
        _ = Darwin.signal(SIGPIPE, SIG_IGN)
    }()

    private let helper: URL?

    convenience init(sessionID: String) {
        self.init(sessionRef: .local(sessionID))
    }

    init(sessionRef: SessionRef, streamHelper: URL? = nil) {
        _ = Self.ignoreSIGPIPEOnce
        self.sessionRef = sessionRef
        self.helper = streamHelper ?? (Bundle.main.bundleIdentifier == "dev.mxcl.rex-portal.terminal"
            ? Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/portal-rex-stream") : nil)
    }

    var onConnectionChange: ((Bool) -> Void)?
    private var binding: RexBinding?
    private var client: RexClient?
    private lazy var transcript = RexTranscript(id: sessionRef.sessionID)
    private var timer: DispatchSourceTimer?
    private var lastActivity = Date()
    private var lastInput = Date.distantPast
    private var stopped = false
    private var stream: RexStream?
    private var journal: RexJournal?
    private var streamFailed = false
    private var interruptGeneration = 0
    private var snapshots = 0
    private var streamedBytes = 0

    // Runtime counters let integration tests distinguish a real stream from fast polling.
    func diagnostics() -> (streamedBytes: Int, snapshots: Int) {
        queue.sync { (streamedBytes, snapshots) }
    }

    private var geometry: (rows: UInt16, cols: UInt16)?

    deinit { timer?.cancel() }

    func start(shellPath: String, create: Bool, workingDirectory: URL,
               completion: @escaping (Result<Void, Error>) -> Void) {
        queue.async { [self] in
            guard !stopped else { return }
            do {
                guard sessionRef.location == .local else { throw RexError("Only local Rex sessions are supported") }
                guard helper != nil else { throw RexError("Run the packaged Rex Portal app") }
                let id = sessionRef.sessionID
                let target = try create ? RexClient.create(id: id, directory: workingDirectory, shell: shellPath)
                                        : RexBinding.load(id)
                binding = target
                journal = RexJournal(url: target.journalURL)
                try connect(target, replay: !create)
                DispatchQueue.main.async { [weak self] in
                    completion(.success(()))
                    self?.onConnectionChange?(true)
                    self?.onReady?(create)
                }
                let source = DispatchSource.makeTimerSource(queue: queue)
                source.setEventHandler { [weak self] in self?.poll() }
                timer = source
                source.schedule(deadline: stream == nil ? .now() : .distantFuture)
                source.resume()
            } catch {
                finish()
                if create { try? binding?.close() }
                binding = nil
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
    }

    private func connect(_ target: RexBinding, replay: Bool) throws {
        let connection = try RexClient(target)
        _ = try connection.request("size")
        if let geometry {
            _ = try connection.request("resize", ["rows": Int(geometry.rows), "columns": Int(geometry.cols)])
        }
        var history = try journal?.read() ?? ""
        // An in-flight polling envelope still emits printable records.
        let pendingPoll = target.backend == "poll" && RexJournal.unfinished(history)
        if let helper, !pendingPoll, !streamFailed && ProcessInfo.processInfo.environment["REX_PORTAL_POLL"] != "1" {
            do {
                stream = try RexStream(client: connection, block: target.block, helper: helper)
            } catch {
                NSLog("Rex stream unavailable, using polling: %@", error.localizedDescription)
                streamFailed = true
            }
        }

        // Import pre-streaming scrollback once. On downgrade prime the fallback's
        // diff against Rex's existing screen without emitting it a second time.
        if (replay && target.backend == nil && history.isEmpty) ||
            (stream == nil && (replay || target.backend == "stream")) {
            let previous = try readScreen(connection)
            if replay && history.isEmpty && target.backend == nil {
                history = previous
                try journal?.append(previous)
            }
        }
        client = connection
        if RexJournal.unfinished(history) {
            recoverDetachedCommand(target, generation: interruptGeneration)
        }
        if replay { onHistoryOutput?(history) }
        if stream == nil, let geometry { onGeometry?(geometry.rows, geometry.cols) }
        if var current = binding {
            current.backend = stream == nil ? "poll" : "stream"
            try current.save()
            binding = current
        }
        stream?.listen(on: queue, receive: { [weak self] text in
            guard let self, !self.stopped else { return }
            self.streamedBytes += text.utf8.count
            self.deliver(text)
        }, ended: { [weak self] in
            guard let self, !self.stopped else { return }
            // The helper already attempted byte resume. Never reissue shell input.
            self.streamFailed = true
            self.disconnect()
        })
    }

    private func readScreen(_ client: RexClient) throws -> String {
        snapshots += 1
        let snapshot = try client.request("snapshot")
        guard let screen = snapshot["content"] as? String else { return "" }
        return transcript.update(screen, isAlternate: snapshot["alternate"] as? Bool == true)
    }

    private func deliver(_ text: String) {
        guard !text.isEmpty else { return }
        do { try journal?.append(text) }
        catch { NSLog("Rex history write failed: %@", error.localizedDescription) }
        onOutput?(text)
    }

    private func poll() {
        guard !stopped, let binding else { return }
        do {
            if client == nil {
                try connect(binding, replay: false)
                DispatchQueue.main.async { [weak self] in self?.onConnectionChange?(true) }
            }
            guard stream == nil, let client else { return }
            let delta = try readScreen(client)
            if !delta.isEmpty {
                deliver(delta)
                lastActivity = Date()
            }
            let idle = Date().timeIntervalSince(lastActivity)
            timer?.schedule(deadline: .now() + (idle < 1 ? 0.035 : idle < 5 ? 0.15 : 1.0))
        } catch {
            disconnect()
            if let live = try? RexClient.sessionIDs(),
               !live.contains(binding.session) || (try? binding.blocks().contains(binding.block)) == false {
                if live.contains(binding.session) { try? binding.close() }
                binding.forget()
                finish()
                DispatchQueue.main.async { [weak self] in self?.onExit?(-1) }
            }
        }
    }

    private func disconnect() {
        stream = nil
        client = nil
        DispatchQueue.main.async { [weak self] in self?.onConnectionChange?(false) }
        timer?.schedule(deadline: .now() + 1)
    }

    private func send(_ method: String, _ args: [String: Any]) {
        guard !stopped, let client else { return }
        do {
            _ = try client.request(method, args)
            lastActivity = Date()
            if stream == nil { timer?.schedule(deadline: .now() + 0.01) }
        } catch {
            // A failed write might already have reached the shell. Never resend input.
            disconnect()
        }
    }

    // Give queued terminal bytes a chance to finish the block first. Only
    // polling needs to recheck when an in-flight stream command loses its socket.
    private func recoverDetachedCommand(_ target: RexBinding, generation: Int) {
        queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, !self.stopped, self.client != nil,
                  generation == self.interruptGeneration else { return }
            guard let data = try? String(contentsOf: target.statusURL, encoding: .utf8),
                  data.hasSuffix("\n"), let status = UInt8(data.dropLast()) else {
                if self.stream == nil {
                    self.recoverDetachedCommand(target, generation: generation)
                }
                return
            }
            guard let history = try? self.journal?.read(), RexJournal.unfinished(history) else { return }
            self.deliver("\r\n[Output may be missing while detached]\r\n\u{1b}]133;D;\(status)\u{7}")
        }
    }

    // Only explicit user input should take the PTY size from Rex.app. A
    // background restore or layout pass should never take over another window.
    private func claimGrid(force: Bool = false) {
        let now = Date()
        defer { lastInput = now }
        guard let binding, let client, geometry != nil,
              force || now.timeIntervalSince(lastInput) > 1 else { return }
        // Older versions may lack ownership. A rejected claim is safe to ignore.
        _ = try? client.request("own", ["block": binding.block])
    }

    func writeCommand(_ command: String, prefix: String = "", exitsShellAfterCompletion: Bool = false) {
        queue.async { [self] in
            guard let binding, !stopped else { return }
            interruptGeneration += 1
            claimGrid(force: true)
            try? FileManager.default.removeItem(at: binding.statusURL)
            let script = prefix + PortalCommandEnvelope.shellScript(for: command,
                exitsShellAfterCompletion: exitsShellAfterCompletion, statusURL: binding.statusURL)
            send("write", ["data": stream == nil ? transcript.envelope(script) : script])
        }
    }

    func writeEnvelope(_ script: String) {
        queue.async { [self] in
            interruptGeneration += 1
            send("write", ["data": stream == nil ? transcript.envelope(script) : script])
        }
    }

    func write(_ data: Data, suppressEcho: Bool) {
        queue.async { [self] in
            if !suppressEcho { claimGrid() }
            send("write", ["data": String(decoding: data, as: UTF8.self)])
        }
    }

    func resize(rows: UInt16, cols: UInt16) {
        queue.async { [self] in
            guard geometry?.rows != rows || geometry?.cols != cols else { return }
            geometry = (rows, cols)
            if stream == nil { onGeometry?(rows, cols) }
            send("resize", ["rows": Int(rows), "columns": Int(cols)])
        }
    }

    func sendInterrupt() {
        queue.async { [self] in
            interruptGeneration += 1
            send("write", ["data": "\u{3}"])
            reconcileInterrupt(interruptGeneration)
        }
    }

    private func reconcileInterrupt(_ generation: Int) {
        queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, generation == self.interruptGeneration, let client = self.client else { return }
            if (try? client.request("idle")["idle"] as? Bool) == true {
                DispatchQueue.main.async { [weak self] in self?.onInterruptReconciled?() }
            } else {
                self.reconcileInterrupt(generation)
            }
        }
    }

    func recordInterruptedCommand() {
        queue.async { [self] in deliver("\u{1b}]133;D;130\u{7}") }
    }

    func clearHistory() {
        queue.async { [self] in
            send("clear", [:])
            do { try journal?.clear() } catch { NSLog("Rex history clear failed: %@", error.localizedDescription) }
            transcript = RexTranscript(id: sessionRef.sessionID)
        }
    }

    func updateState(title: String, cwd: String, createdAt: Date, commandCount: Int, lastCommandAt: Date?,
                     runningCommand: String?, commandHistory: [String]) {
        queue.async { [self] in
            guard !stopped, var current = binding else { return }
            current.metadata = SessionMetadata(sessionID: sessionRef.sessionID, title: title, cwd: cwd,
                createdAt: createdAt, commandCount: commandCount, lastCommandAt: lastCommandAt,
                runningCommand: runningCommand, commandHistory: commandHistory)
            binding = current
            do { try current.save() } catch { NSLog("Rex catalog: %@", error.localizedDescription) }
        }
    }

    private func finish() {
        stopped = true
        timer?.cancel()
        timer = nil
        stream = nil
        client = nil
    }

    func stop() { queue.async { [self] in finish() } }

    func kill() {
        queue.async { [self] in
            finish()
            do { try binding?.close() } catch { NSLog("Rex block close: %@", error.localizedDescription) }
        }
    }

    static func killDetachedSession(sessionRef: SessionRef) throws {
        guard sessionRef.location == .local else { throw RexError("Expected a local session") }
        try RexBinding.load(sessionRef.sessionID).close()
    }

    static func listSessions(location: SessionLocation = .local) throws -> [SessionMetadata] {
        guard location == .local else { return [] }
        return try RexBinding.list()
    }

    private static func makeLocalBridgeProcess() throws -> Process? {
        let url = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/portal-completions")
        guard FileManager.default.isExecutableFile(atPath: url.path) else { return nil }
        let process = Process()
        process.executableURL = url
        return process
    }

    static func runSSHBridgeSubcommand(
        hostID: String,
        arguments: [String],
        input: Data,
        timeout: TimeInterval = 5
    ) throws -> Data {
        let host = try sshHostRecord(id: hostID)
        let process = makeSSHBridgeProcess(host: host, batchMode: true, arguments: arguments)
        let inputPipe = Pipe()
        process.standardInput = inputPipe
        let output = try runProcess(process, timeout: timeout)
        try writeAll(input, to: inputPipe.fileHandleForWriting.fileDescriptor)
        try inputPipe.fileHandleForWriting.close()
        return try output()
    }

    static func runLocalBridgeSubcommand(
        arguments: [String],
        input: Data,
        timeout: TimeInterval = 5
    ) throws -> Data {
        guard let process = try makeLocalBridgeProcess() else {
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(ENOENT),
                userInfo: [NSLocalizedDescriptionKey: "Completion helper was not found"]
            )
        }
        process.arguments = arguments
        let inputPipe = Pipe()
        process.standardInput = inputPipe
        let output = try runProcess(process, timeout: timeout)
        try writeAll(input, to: inputPipe.fileHandleForWriting.fileDescriptor)
        try inputPipe.fileHandleForWriting.close()
        return try output()
    }

    private static func runProcess(_ process: Process, timeout: TimeInterval = 5) throws -> () throws -> Data {
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = errorPipe
        try process.run()
        return {
            let timeoutWorkItem = DispatchWorkItem {
                if process.isRunning {
                    process.terminate()
                }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: timeoutWorkItem)
            let output = outputPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            timeoutWorkItem.cancel()
            if process.terminationStatus == SIGTERM {
                throw NSError(
                    domain: NSPOSIXErrorDomain,
                    code: Int(ETIMEDOUT),
                    userInfo: [NSLocalizedDescriptionKey: "SSH command timed out"]
                )
            }
            if process.terminationStatus != 0 {
                let errorText = String(data: errorPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                throw NSError(
                    domain: NSPOSIXErrorDomain,
                    code: Int(process.terminationStatus),
                    userInfo: [NSLocalizedDescriptionKey: errorText.isEmpty ? "SSH command failed" : errorText]
                )
            }
            return output
        }
    }

    private static func writeAll(_ string: String, to fd: Int32) throws {
        _ = ignoreSIGPIPEOnce
        guard let data = string.data(using: .utf8) else { return }
        try writeAll(data, to: fd)
    }

    private static func writeAll(_ data: Data, to fd: Int32) throws {
        _ = ignoreSIGPIPEOnce
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var offset = 0
            while offset < data.count {
                let written = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
                if written > 0 {
                    offset += written
                } else if written == -1, errno == EINTR {
                    continue
                } else if written == -1, errno == EAGAIN || errno == EWOULDBLOCK {
                    usleep(1_000)
                } else {
                    throw NSError(
                        domain: NSPOSIXErrorDomain,
                        code: Int(errno),
                        userInfo: [NSLocalizedDescriptionKey: "socket write failed: \(String(cString: strerror(errno)))"]
                    )
                }
            }
        }
    }

    private static func sshHostRecord(id: String) throws -> SSHHostRecord {
        let stored = loadSSHHosts()
        if let host = stored.hosts.first(where: { $0.id == id }) {
            return host
        }
        throw NSError(
            domain: NSPOSIXErrorDomain,
            code: Int(ENOENT),
            userInfo: [NSLocalizedDescriptionKey: "SSH host is not configured"]
        )
    }

    private static let hostsLock = NSLock()
    private static var configuredHosts: [SSHHostRecord] = []

    static func configureSSHHosts(_ hosts: [TerminalHost]) {
        hostsLock.withLock {
            configuredHosts = hosts.filter { !$0.peer.isEmpty && !$0.peer.hasPrefix("-") }.map {
                SSHHostRecord(id: $0.id, alias: $0.name, hostname: $0.peer, user: "", port: 22,
                              remoteHelperPath: $0.helperPath, directory: $0.directory, enrolled: true)
            }
        }
    }

    static func loadSSHHosts() -> StoredSSHHosts {
        hostsLock.withLock { StoredSSHHosts(hosts: configuredHosts) }
    }

    private static func makeSSHBridgeProcess(
        host: SSHHostRecord,
        batchMode: Bool = false,
        arguments: [String] = []
    ) -> Process {
        makeSSHProcess(
            host: host,
            command: shellCommand(execPath: host.remoteHelperPath, arguments: arguments),
            batchMode: batchMode
        )
    }

    private static func makeSSHProcess(host: SSHHostRecord, command: String, batchMode: Bool = false) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        var arguments = ["-T", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
                         "-o", "ConnectTimeout=5", "-o", "ServerAliveInterval=10", "-o", "ServerAliveCountMax=2"]
        arguments += [
            "-o", "ControlMaster=no", "-o", "ControlPath=none"
        ]
        if batchMode {
            arguments += [
                "-o", "BatchMode=yes",
                "-o", "ConnectTimeout=2"
            ]
        }
        if host.port != 22 {
            arguments += ["-p", String(host.port)]
        }
        arguments.append("--")
        arguments.append(host.user.isEmpty ? host.hostname : "\(host.user)@\(host.hostname)")
        arguments.append(command)
        process.arguments = arguments
        return process
    }

    private static func shellCommand(execPath: String, arguments: [String] = []) -> String {
        let argumentText = arguments.map(shellQuote).joined(separator: " ")
        if argumentText.isEmpty {
            return "exec \(shellPathExpression(execPath))"
        }
        return "exec \(shellPathExpression(execPath)) \(argumentText)"
    }

    private static func shellQuote(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }

    static func shellPathExpression(_ path: String) -> String {
        if path.hasPrefix("~/") {
            let relativePath = String(path.dropFirst(2))
            return "\"$HOME/\(doubleQuoteEscaped(relativePath))\""
        }
        return shellQuote(path)
    }

    private static func doubleQuoteEscaped(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "$", with: "\\$")
            .replacingOccurrences(of: "`", with: "\\`")
    }

}
#endif
