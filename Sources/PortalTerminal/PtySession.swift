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
                guard sessionRef.location == .local else { throw RexError("Only local Rex sessions are supported") }
                guard helper != nil else { throw RexError("Run the packaged Portal app") }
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
            } catch {
                finish()
                if create { try? binding?.close() }
                binding = nil
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
    }

    private func connect(_ target: RexBinding, replay: Bool) throws {
        guard let helper else { throw RexError("Missing Rex stream helper") }
        guard let markerID = UUID(uuidString: target.id) else { throw RexError("Invalid terminal session ID") }
        var markers = LivePortalMarkers(id: markerID)
        let connection = try RexClient(target)
        let channel = try RexStream(client: connection, block: target.block, markerID: markerID, helper: helper)
        if let geometry {
            _ = try connection.request("resize", ["rows": Int(geometry.rows), "columns": Int(geometry.cols)])
        }
        let history = try journal?.read() ?? ""
        client = connection
        stream = channel
        if RexJournal.unfinished(history) {
            recoverDetachedCommand(target, generation: interruptGeneration)
        }
        if replay { onHistoryOutput?(history) }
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
                if let live = try? RexClient.sessionIDs(),
                   !live.contains(binding.session) || (try? binding.blocks().contains(binding.block)) == false {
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
                exitsShellAfterCompletion: exitsShellAfterCompletion, statusURL: binding.statusURL,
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
