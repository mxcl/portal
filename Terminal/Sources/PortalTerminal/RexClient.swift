#if os(macOS)
import Foundation

public enum RexAgentSession {
    // Each run owns a distinct Rex block. Reopening a job selects its newest live run.
    public static func launch(id: String, directory: URL, executable: URL, environment: [String: String]) throws {
        guard id.hasPrefix("agent-"), id.count == 70, id.dropFirst(6).allSatisfy({ $0.isHexDigit })
        else { throw RexError("Invalid agent ID") }
        try RexStartup.check()
        _ = try RexClient.create(id: UUID().uuidString, directory: directory, shell: executable.path,
                                 arguments: [], environment: environment, agentID: id)
    }

    static func resolve(_ id: String) throws -> RexBinding {
        guard let target = try RexBinding.bindings().filter({ $0.agentID == id })
            .max(by: { $0.metadata.createdAt < $1.metadata.createdAt })
        else { throw RexError("No live Rex session for this agent") }
        return target
    }
}

struct RexError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

/// Only IDs returned by Rex for our own blocks are valid targets. Never select by focus or label.
struct RexBinding: Codable {
    let session: String
    let block: String
    let id: String
    var metadata: SessionMetadata
    var hostID: String?
    var agentID: String?
    var remote: RexRemote?
    var statusURL: URL { Self.directory.appendingPathComponent(id + ".status") }
    var journalURL: URL { Self.directory.appendingPathComponent(id + ".vt") }

    static var storageName: String {
        (Bundle.main.bundleIdentifier ?? "").hasPrefix("dev.mxcl.stargate") ? "Stargate" : "RexPortal"
    }

    private static var directory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/\(storageName)/Rex", isDirectory: true)
    }

    static func load(_ id: String) throws -> Self {
        guard UUID(uuidString: id) != nil else { throw RexError("Invalid local session ID") }
        let url = directory.appendingPathComponent(id + ".json")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let data = try? Data(contentsOf: url),
              let binding = try? decoder.decode(Self.self, from: data),
              binding.id == id, binding.session.hasPrefix("session:"), binding.block.hasPrefix("block:")
        else { throw RexError("No Rex binding for this terminal. Open a new tab.") }
        return binding
    }

    func save() throws {
        try FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: Self.directory.path)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        let url = Self.directory.appendingPathComponent(id + ".json")
        try encoder.encode(self).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    func forget() {
        try? FileManager.default.removeItem(at: journalURL)
        try? FileManager.default.removeItem(at: statusURL)
        try? FileManager.default.removeItem(at: Self.directory.appendingPathComponent(id + ".json"))
    }

    static func bindings(hostID: String? = nil, remote: RexRemote? = nil) throws -> [Self] {
        let live = try RexClient.sessionIDs(endpoint: remote?.endpoint)
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.compactMap { file in
            guard file.pathExtension == "json", let binding = try? load(file.deletingPathExtension().lastPathComponent),
                  binding.hostID == hostID, binding.remote == remote, live.contains(binding.session) else { return nil }
            return binding
        }
    }

    static func list(hostID: String? = nil, remote: RexRemote? = nil) throws -> [SessionMetadata] {
        try bindings(hostID: hostID, remote: remote).filter { $0.agentID == nil }.map { $0.metadata }
    }

    func blocks() throws -> [String] {
        struct Inventory: Decodable {
            struct Item: Decodable { let block_id: String }
            let blocks: [Item]
        }
        let response = try RexClient.run(["api", "call", "-s", session, "session.list_blocks"], endpoint: remote?.endpoint)
        return try JSONDecoder().decode(Inventory.self, from: response).blocks.map(\.block_id)
    }

    func isGone() throws -> Bool {
        try remote?.validate()
        let live = try RexClient.sessionIDs(endpoint: remote?.endpoint)
        if !live.contains(session) { return true }
        return try !blocks().contains(block)
    }

    func close() throws {
        try closePane()
        forget()
    }

    // A failed replacement owns its new pane, but never the saved history.
    func closePane() throws {
        try remote?.validate()
        // A user can add other panes to the session in Rex. Close only our pane.
        if try blocks().contains(block) {
            _ = try RexClient.run(["block", "close", block], endpoint: remote?.endpoint)
        }
        if (try? blocks().isEmpty) == true {
            _ = try RexClient.run(["kill", session], endpoint: remote?.endpoint)
        }
    }
}

/// Rex's CLI negotiates the server protocol. A single Lua client keeps the session
/// attached and handles ordered input and terminal control without a process per key.
final class RexClient {
    private let process: Process
    private let input = Pipe()
    private let output = Pipe()
    private var buffer = Data()

    static let executable = "/Applications/Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex"

    private static func command(_ arguments: [String], endpoint: String?) throws -> Process {
        guard FileManager.default.isExecutableFile(atPath: executable) else {
            throw RexError("Install Rex.app in Applications to open a terminal.")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        let server = endpoint.map { ["--server", $0, "--autostart=false"] } ?? []
        process.arguments = ["--timeout", "8s"] + server + arguments
        process.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("REX_") }
        return process
    }

    static func run(_ arguments: [String], endpoint: String? = nil) throws -> Data {
        let process = try command(arguments, endpoint: endpoint)
        let pipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw RexError(String(decoding: data, as: UTF8.self)) }
        return data
    }

    static func sessionIDs(endpoint: String? = nil) throws -> Set<String> {
        struct Inventory: Decodable {
            struct Item: Decodable { let session_id: String }
            let sessions: [Item]
        }
        let inventory = try JSONDecoder().decode(Inventory.self, from: run(["ls", "--json"], endpoint: endpoint))
        return Set(inventory.sessions.map(\.session_id))
    }

    static func create(id: String, directory: URL, shell: String, arguments: [String] = ["-il"],
                       environment: [String: String] = [:], hostID: String? = nil,
                       agentID: String? = nil, remote: RexRemote? = nil) throws -> RexBinding {
        guard UUID(uuidString: id) != nil, (try? RexBinding.load(id)) == nil else {
            throw RexError("Cannot create a duplicate Rex terminal")
        }
        let binding = try launch(id: id, directory: directory, shell: shell, arguments: arguments,
                                 environment: environment, hostID: hostID, agentID: agentID, remote: remote)
        do { try binding.save() } catch { try? binding.close(); throw error }
        return binding
    }

    private static let recoveryLock = NSLock()

    // Re-check under the lock in case two windows restored the same tab.
    static func restoreLocal(_ saved: RexBinding, directory: URL, shell: String,
                             attach: (RexBinding, Bool) throws -> Void) throws {
        guard saved.remote == nil, saved.hostID == nil, saved.agentID == nil else {
            throw RexError("Expected a local shell")
        }
        guard try saved.isGone() else { return try attach(saved, false) }
        try recoveryLock.withLock {
            let current = try RexBinding.load(saved.id)
            guard current.session == saved.session, current.block == saved.block else {
                guard current.remote == nil, current.hostID == nil, current.agentID == nil else {
                    throw RexError("Terminal binding changed during recovery")
                }
                return try attach(current, false)
            }
            var replacement = try launch(id: saved.id, directory: directory, shell: shell, arguments: ["-il"],
                                         environment: [:], hostID: nil, agentID: nil, remote: nil)
            replacement.metadata = current.metadata
            replacement.metadata.runningCommand = nil
            replacement.metadata.cwd = directory.path
            do { try attach(replacement, true) }
            catch { try? replacement.closePane(); throw error }
        }
    }

    private static func launch(id: String, directory: URL, shell: String, arguments: [String],
                               environment: [String: String], hostID: String?, agentID: String?,
                               remote: RexRemote?) throws -> RexBinding {
        struct Created: Decodable {
            struct Window: Decodable { let block_ids: [String] }
            let session_id: String
            let initial_windows: [Window]
        }
        guard (hostID == nil) == (remote == nil) else { throw RexError("Missing Rex host binding") }
        if remote == nil {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                throw RexError("Terminal directory is unavailable")
            }
        }
        var command = ["new", (agentID == nil ? "Portal-" : "Stargate-") + String(id.prefix(8)),
                       "--json", "--cwd", directory.path, "--shell=none", "--env", "PORTAL=1",
                       "--env", "TERM=xterm-256color"]
        for (key, value) in environment { command += ["--env", key + "=" + value] }
        let data = try run(command + ["--", shell] + arguments, endpoint: remote?.endpoint)
        let created = try JSONDecoder().decode(Created.self, from: data)
        guard let block = created.initial_windows.first?.block_ids.first else {
            throw RexError("Rex returned no terminal block")
        }
        let binding = RexBinding(session: created.session_id, block: block, id: id,
            metadata: SessionMetadata(sessionID: id, title: directory.lastPathComponent, cwd: directory.path,
                createdAt: Date(), commandCount: 0, runningCommand: nil, commandHistory: []),
            hostID: hostID, agentID: agentID, remote: remote)
        return binding
    }

    let remote: RexRemote?

    init(_ binding: RexBinding) throws {
        remote = binding.remote
        process = try Self.command(["do", "-s", binding.session, "-b", binding.block, "-e", Self.script], endpoint: remote?.endpoint)
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.standardError
        try process.run()
    }

    deinit {
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
    }

    func request(_ method: String, _ args: [String: Any] = [:]) throws -> [String: Any] {
        let data = try JSONSerialization.data(withJSONObject: ["method": method, "args": args])
        let timeout = DispatchWorkItem { [process] in
            if process.isRunning { process.terminate() }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 8, execute: timeout)
        defer { timeout.cancel() }
        try input.fileHandleForWriting.write(contentsOf: data + [10])
        while true {
            let start = buffer.endIndex
            let chunk = output.fileHandleForReading.availableData
            guard !chunk.isEmpty else { throw RexError("Rex connection closed") }
            buffer.append(chunk)
            if let end = buffer[start...].firstIndex(of: 10) {
                let line = buffer[..<end]
                defer { buffer.removeAll(keepingCapacity: true) }
                guard let response = try JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                    throw RexError("Unexpected Rex response")
                }
                if let error = response["error"] as? String { throw RexError(error) }
                return response
            }
        }
    }

    private static let script = #"""
    local terminal = "com.superlogical.terminal"
    local function call(method, args)
        local value, err = rex.block.call(terminal, method, args)
        if not value then error(tostring(err)) end
        return value
    end
    local function perform(q)
        if q.method == "own" then
            local result, err = rex.call("session.own_block", {session_id=rex.session_id,
                block_ids={q.args.block}, mode="take"})
            if not result then error(tostring(err)) end
            return result
        end
        if q.method == "ticket" then
            local result, err = rex.call("data.connect", {session_id=rex.session_id,
                block_id=q.args.block, data_ref_id="terminal", subprotocol="rex.data.terminal.v1"})
            if not result then error(tostring(err)) end
            return result
        end
        if q.method == "idle" then
            local p = call("process", {})
            return {idle=p.foreground and p.child and p.foreground.pid == p.child.pid}
        end
        return call(q.method, q.args)
    end
    for line in io.lines() do
        local ok, response = pcall(perform, rex.json.decode(line))
        if not ok then response = {error=tostring(response)} end
        io.write(rex.json.encode(response), "\n")
        io.flush()
    end
    """#
}
#endif
