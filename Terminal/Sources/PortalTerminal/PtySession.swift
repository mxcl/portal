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
    var onExit: ((Int32) -> Void)?
    var onReady: ((Bool) -> Void)?
    var onPresence: ((Int) -> Void)?
    var onInterruptReconciled: (() -> Void)?

    private let sessionRef: SessionRef
    private let queue = DispatchQueue(label: "dev.mxcl.portal.terminal.session-client")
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
        self.helper = streamHelper ?? (["dev.mxcl.portal.terminal", "dev.mxcl.stargate"].contains(Bundle.main.bundleIdentifier ?? "")
            ? Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/portal-rex-stream") : nil)
    }

    var onConnectionChange: ((Bool) -> Void)?
    private var binding: RexBinding?
    private var client: RexClient?
    var onStreamFailure: ((String) -> Void)?
    private var lastInput = Date.distantPast
    private var stopped = false
    private var stream: RexStream?
    private var journal: RexJournal?
    private var interruptGeneration = 0
    var streamPID: Int32? { queue.sync { stream?.pid } }

    private var geometry: (rows: UInt16, cols: UInt16)?

    func start(shellPath: String, create: Bool, workingDirectory: URL,
               completion: @escaping (Result<Void, Error>) -> Void) {
        queue.async { [self] in
            guard !stopped else { return }
            do {
                guard helper != nil else { throw RexError("Run the packaged app") }
                if sessionRef.location == .local { try RexStartup.check() }
                else { try RexStartup.verifyCLI(at: RexClient.executable) }
                let id = sessionRef.sessionID
                let target: RexBinding
                if sessionRef.isAgent {
                    guard !create, sessionRef.location == .local else { throw RexError("Expected a local agent") }
                    target = try RexAgentSession.resolve(id)
                } else if !create {
                    target = try Self.lookup(sessionRef)
                } else if let hostID = sessionRef.location.rexHostID {
                    let remote = try Self.resolveRemote(hostID)
                    target = try RexClient.create(id: id, directory: workingDirectory, shell: "/bin/sh",
                        arguments: ["-c", #"exec "${SHELL:-/bin/bash}" -il"#], hostID: hostID, remote: remote)
                } else {
                    target = try RexClient.create(id: id, directory: workingDirectory, shell: shellPath)
                }
                if !sessionRef.isAgent { journal = RexJournal(url: target.journalURL) }
                var needsBootstrap = create
                let restoredLocal = !create && !sessionRef.isAgent && sessionRef.location == .local
                if restoredLocal {
                    try RexClient.restoreLocal(target, directory: workingDirectory, shell: shellPath) { active, replaced in
                        needsBootstrap = replaced
                        binding = active
                        try connect(active, replay: true, replacement: replaced)
                    }
                } else {
                    binding = target
                    try connect(target, replay: !create)
                }
                DispatchQueue.main.async { [weak self, needsBootstrap] in
                    completion(.success(()))
                    self?.onConnectionChange?(true)
                    self?.onReady?(needsBootstrap)
                }
            } catch {
                finish()
                if create { try? binding?.close() }
                binding = nil
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
    }

    private func connect(_ target: RexBinding, replay: Bool, replacement: Bool = false) throws {
        guard let helper else { throw RexError("Missing Rex stream helper") }
        guard let markerID = UUID(uuidString: target.id) else { throw RexError("Invalid terminal session ID") }
        var markers = LivePortalMarkers(id: markerID)
        if !replay { try target.remote?.validate() }
        let connection = try RexClient(target)
        let channel = try RexStream(client: connection, block: target.block, markerID: markerID, helper: helper)
        if let geometry {
            _ = try connection.request("resize", ["rows": Int(geometry.rows), "columns": Int(geometry.cols)])
        }
        var history = try journal?.read() ?? ""
        if replacement {
            // Commit only after the new stream has attached. Never send old input to the new shell.
            if RexJournal.unfinished(history) {
                let end = "\r\n[Previous shell ended]\r\n\u{1b}]133;D;1\u{7}"
                try journal?.append(end)
                history += end
            }
            try? FileManager.default.removeItem(at: target.statusURL)
            try target.save()
        }
        if let host = target.hostID, let remote = target.remote {
            Self.hostsLock.withLock { Self.attached[target.id] = (host, target.block, remote.endpoint) }
        }
        client = connection
        stream = channel
        if RexJournal.unfinished(history) {
            recoverDetachedCommand(target, generation: interruptGeneration)
        }
        if replay && sessionRef.isAgent {
            // Agent output starts before the pane opens. Seed one block, then use live data.
            let screen = try RexClient.run(["capture", "-b", target.block, "--trim"])
            onHistoryOutput?("\u{1b}]133;C;Y29kZXg=\u{7}" + String(decoding: screen, as: UTF8.self))
        } else if replay { onHistoryOutput?(history) }
        channel.listen(on: queue, receive: { [weak self] text in
            guard let self, !self.stopped else { return }
            self.deliver(markers.consume(text))
        }, ended: { [weak self] in
            guard let self, !self.stopped else { return }
            // The helper already attempted byte resume. Never reissue shell input.
            self.disconnect()
        })
    }

    private func deliver(_ text: String) {
        guard !text.isEmpty else { return }
        do { try journal?.append(text) }
        catch { NSLog("Rex history write failed: %@", error.localizedDescription) }
        onOutput?(text)
    }

    private func disconnect() {
        stream = nil
        client = nil
        DispatchQueue.main.async { [weak self] in self?.onConnectionChange?(false) }
        retryStream(attempt: 1)
    }

    // Only reconnect after transport failure. A fresh attachment never replays input.
    private func retryStream(attempt: Int) {
        queue.asyncAfter(deadline: .now() + .seconds(attempt)) { [weak self] in
            guard let self, !self.stopped, let binding = self.binding else { return }
            do {
                try self.connect(binding, replay: false)
                DispatchQueue.main.async { [weak self] in self?.onConnectionChange?(true) }
            } catch {
                if (try? binding.isGone()) == true {
                    binding.forget()
                    self.finish()
                    DispatchQueue.main.async { [weak self] in self?.onExit?(-1) }
                } else if attempt < 3 {
                    self.retryStream(attempt: attempt + 1)
                } else {
                    let message = error.localizedDescription
                    self.finish()
                    DispatchQueue.main.async { [weak self] in self?.onStreamFailure?(message) }
                }
            }
        }
    }

    private func send(_ method: String, _ args: [String: Any]) {
        guard !stopped, let client else { return }
        do {
            _ = try client.request(method, args)
        } catch {
            // A failed write might already have reached the shell. Never resend input.
            disconnect()
        }
    }

    // Give queued terminal bytes a chance to finish the block first.
    private func recoverDetachedCommand(_ target: RexBinding, generation: Int) {
        queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, !self.stopped, self.client != nil,
                  generation == self.interruptGeneration else { return }
            guard let data = try? String(contentsOf: target.statusURL, encoding: .utf8),
                  data.hasSuffix("\n"), let status = UInt8(data.dropLast()) else { return }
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
                exitsShellAfterCompletion: exitsShellAfterCompletion, statusURL: binding.hostID == nil ? binding.statusURL : nil,
                markerID: UUID(uuidString: binding.id))
            send("write", ["data": script])
        }
    }

    func writeEnvelope(_ script: String) {
        queue.async { [self] in
            guard let binding, let id = UUID(uuidString: binding.id) else { return }
            interruptGeneration += 1
            // Only the two fixed startup scripts pass through here.
            let tagged = script.replacingOccurrences(of: "\\033]133;R;", with: "\\033]133;\(id.uuidString);R;")
            send("write", ["data": tagged])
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

    func eraseSessionHistory() throws {
        try queue.sync {
            guard !stopped, let journal, var current = binding, client != nil else {
                throw RexError("Reconnect this session before erasing its history.")
            }
            guard !RexJournal.unfinished(try journal.read()) else {
                throw RexError("Wait for the current command to finish.")
            }
            try journal.clear()
            current.metadata.commandHistory = []
            current.metadata.lastCommandAt = nil
            current.metadata.runningCommand = nil
            try current.save()
            binding = current
        }
    }

    func clearHistory() {
        queue.async { [self] in
            send("clear", [:])
            do { try journal?.clear() } catch { NSLog("Rex history clear failed: %@", error.localizedDescription) }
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
        if let binding, binding.remote != nil {
            _ = Self.hostsLock.withLock { Self.attached.removeValue(forKey: binding.id) }
        }
        stopped = true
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

    static func lookup(_ ref: SessionRef) throws -> RexBinding {
        let target = try RexBinding.load(ref.sessionID)
        guard target.hostID == ref.location.rexHostID, target.agentID == nil else {
            throw RexError("Rex session belongs to another host or agent")
        }
        if let hostID = target.hostID {
            guard let remote = target.remote else { throw RexError("Legacy tab. Open a new Rex tab.") }
            guard try resolveRemote(hostID) == remote else { throw RexError("Rex host mapping changed") }
        }
        return target
    }

    private static func resolveRemote(_ id: String) throws -> RexRemote {
        guard let host = configuredHost(id) else { throw RexError("Unknown terminal host") }
        if let pinned = host.pinned {
            guard let node = host.node, try TailnetPeer.online().contains(node) else {
                throw RexError("Paired device is offline or changed. Check Portal’s Hosts settings.")
            }
            try pinned.validate()
            return pinned
        }
        return try RexRemote.resolve(peer: host.peer)
    }

    static func killDetachedSession(sessionRef: SessionRef) throws {
        try lookup(sessionRef).close()
    }

    static func listSessions(location: SessionLocation = .local) throws -> [SessionMetadata] {
        try RexBinding.list(hostID: location.rexHostID, remote: location.rexHostID.map(resolveRemote))
    }

    private static func makeLocalBridgeProcess() throws -> Process? {
        let url = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/portal-completions")
        guard FileManager.default.isExecutableFile(atPath: url.path) else { return nil }
        let process = Process()
        process.executableURL = url
        return process
    }

    static func runLocalBridgeSubcommand(
        historyHost: String? = nil,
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
        if let historyHost {
            guard let id = UUID(uuidString: historyHost) else { throw RexError("Invalid history host") }
            let file = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/\(RexBinding.storageName)/Terminal")
                .appendingPathComponent("history-\(id.uuidString).json")
            var env = ProcessInfo.processInfo.environment
            env["REX_PORTAL_TERMINAL_HISTORY_PATH"] = file.path
            process.environment = env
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
                    userInfo: [NSLocalizedDescriptionKey: "Completion helper timed out"]
                )
            }
            if process.terminationStatus != 0 {
                let errorText = String(data: errorPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                throw NSError(
                    domain: NSPOSIXErrorDomain,
                    code: Int(process.terminationStatus),
                    userInfo: [NSLocalizedDescriptionKey: errorText.isEmpty ? "Completion helper failed" : errorText]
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

    // list_dir uses an explicit block on the same server, never Rex's focused tab.
    private static var attached: [String: (hostID: String, block: String, endpoint: String)] = [:]

    static func directoryEntries(hostID: String, path: String, prefix: String, files: Bool) throws -> [RexDirectoryEntry] {
        let binding = hostsLock.withLock { attached.values.first { $0.hostID == hostID } }
        guard let binding else { return [] }
        let options = try JSONSerialization.data(withJSONObject: ["path": path, "prefix": prefix, "files": files])
        let result = try RexClient.run(["block", "call", "-b", binding.block, "list_dir",
                                        String(decoding: options, as: UTF8.self)], endpoint: binding.endpoint)
        struct Directory: Decodable { let entries: [RexDirectoryEntry]? }
        return try JSONDecoder().decode(Directory.self, from: result).entries ?? []
    }

    private static let hostsLock = NSLock()
    private static var configuredHosts: [TerminalHost] = []

    static func configureHosts(_ hosts: [TerminalHost]) {
        hostsLock.withLock { configuredHosts = hosts }
    }

    static func configuredHost(_ id: String) -> TerminalHost? {
        hostsLock.withLock { configuredHosts.first { $0.id == id } }
    }
}
#endif
