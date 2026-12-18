#if os(macOS)
import Foundation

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
    var backend: String?
    var statusURL: URL { Self.directory.appendingPathComponent(id + ".status") }
    var journalURL: URL { Self.directory.appendingPathComponent(id + ".vt") }

    private static var directory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/RexPortal/Rex", isDirectory: true)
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
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        try encoder.encode(self).write(to: Self.directory.appendingPathComponent(id + ".json"), options: .atomic)
    }

    func forget() {
        try? FileManager.default.removeItem(at: journalURL)
        try? FileManager.default.removeItem(at: statusURL)
        try? FileManager.default.removeItem(at: Self.directory.appendingPathComponent(id + ".json"))
    }

    static func list() throws -> [SessionMetadata] {
        let live = try RexClient.sessionIDs()
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.compactMap { file in
            guard file.pathExtension == "json", let binding = try? load(file.deletingPathExtension().lastPathComponent),
                  live.contains(binding.session) else { return nil }
            return binding.metadata
        }
    }

    func blocks() throws -> [String] {
        struct Inventory: Decodable {
            struct Item: Decodable { let block_id: String }
            let blocks: [Item]
        }
        let response = try RexClient.run(["api", "call", "-s", session, "session.list_blocks"])
        return try JSONDecoder().decode(Inventory.self, from: response).blocks.map(\.block_id)
    }

    func close() throws {
        // A user can add other panes to the session in Rex. Close only our pane.
        if try blocks().contains(block) {
            _ = try RexClient.run(["block", "close", block])
        }
        forget()
        if (try? blocks().isEmpty) == true {
            _ = try RexClient.run(["kill", session])
        }
    }
}

/// Rex's CLI negotiates the server protocol. A single Lua client keeps the session
/// attached and handles ordered input and VT screen reads without a process per key.
final class RexClient {
    private let process: Process
    private let input = Pipe()
    private let output = Pipe()
    private var buffer = Data()

    private static func command(_ arguments: [String]) throws -> Process {
        let executable = "/Applications/Rex.app/Contents/Helpers/Rex Server.rex/Contents/MacOS/rex"
        guard FileManager.default.isExecutableFile(atPath: executable) else {
            throw RexError("Install Rex.app in Applications to open a terminal.")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["--timeout", "5s"] + arguments
        process.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("REX_") }
        return process
    }

    static func run(_ arguments: [String]) throws -> Data {
        let process = try command(arguments)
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

    static func sessionIDs() throws -> Set<String> {
        struct Inventory: Decodable {
            struct Item: Decodable { let session_id: String }
            let sessions: [Item]
        }
        let inventory = try JSONDecoder().decode(Inventory.self, from: run(["ls", "--json"]))
        return Set(inventory.sessions.map(\.session_id))
    }

    static func create(id: String, directory: URL, shell: String) throws -> RexBinding {
        struct Created: Decodable {
            struct Window: Decodable { let block_ids: [String] }
            let session_id: String
            let initial_windows: [Window]
        }
        guard UUID(uuidString: id) != nil, (try? RexBinding.load(id)) == nil else {
            throw RexError("Cannot create a duplicate Rex terminal")
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw RexError("Terminal directory is unavailable")
        }
        let data = try run(["new", "Portal-" + id.prefix(8), "--json", "--cwd", directory.path,
                            "--shell=none", "--env", "PORTAL=1", "--env", "TERM=xterm-256color",
                            "--", shell, "-il"])
        let created = try JSONDecoder().decode(Created.self, from: data)
        guard let block = created.initial_windows.first?.block_ids.first else {
            throw RexError("Rex returned no terminal block")
        }
        let binding = RexBinding(session: created.session_id, block: block, id: id,
            metadata: SessionMetadata(sessionID: id, title: directory.lastPathComponent, cwd: directory.path,
                createdAt: Date(), commandCount: 0, runningCommand: nil, commandHistory: []))
        do { try binding.save() } catch { try? binding.close(); throw error }
        return binding
    }

    init(_ binding: RexBinding) throws {
        process = try Self.command(["do", "-s", binding.session, "-b", binding.block, "-e", Self.script])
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
    local previous, previousScreen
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
        if q.method == "size" then return call("size", {}) end
        if q.method ~= "snapshot" then
            call(q.method, q.args)
            if q.method == "clear" then previous = nil end
            return {ok=true}
        end
        local screen = call("modes", {}).screen
        local alt = screen == "alternate"
        local result = call("format", {format="vt", trim=true, unwrap=not alt,
            extra_cursor=alt, extra_modes=alt, max_bytes=900000})
        local content = result.content
        if result.id then
            local parts, offset = {content}, #content
            repeat
                local page = call("blob_read", {id=result.id, offset=offset, max_bytes=900000})
                parts[#parts+1] = page.data
                offset = offset + #page.data
            until page.eof
            content = table.concat(parts)
        end
        if content == previous and screen == previousScreen then return {changed=false} end
        previous, previousScreen = content, screen
        return {changed=true, alternate=alt, content=content}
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
