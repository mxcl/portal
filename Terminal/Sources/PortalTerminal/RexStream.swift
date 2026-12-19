#if os(macOS)
import Darwin
import Foundation

/// A verified local build is allowed to try the experimental data channel.
/// Refuse unknown builds before requesting a data ticket.
struct RexServer: Decodable {
    let rex_version: String
    let api_revision: Int
    let commit: String

    var supported: Bool {
        rex_version == "1.0.1" && api_revision == 31 &&
            commit == "fd6318a2a8b1aeb29f554dc25d55aaaa8febbdb0"
    }

    func validate() throws {
        guard supported else {
            throw RexError("Found Rex \(rex_version), API \(api_revision), build \(commit.prefix(8)). This beta requires Rex 1.0.1, API 31, build fd6318a2. Use Rex.app until a compatible Portal update is available.")
        }
    }

    static func socket() throws -> String {
        let server = try JSONDecoder().decode(Self.self, from: RexClient.run(["api", "call", "server.version"]))
        try server.validate()
        struct Identity: Decodable { let endpoint: URL }
        let url = try JSONDecoder().decode(Identity.self, from: RexClient.run(["whoami", "--json"])).endpoint
        guard url.scheme == "unix", url.host?.isEmpty != false, url.path.hasPrefix("/") else {
            throw RexError("Expected local Rex socket")
        }
        return url.path
    }
}

public enum RexStartup {
    /// Check before restoring windows or creating a new shell.
    public static func check() throws {
        try verifyCLI(at: RexClient.executable)
        _ = try RexServer.socket()
    }

    static func verifyCLI(at path: String) throws {
        guard FileManager.default.isExecutableFile(atPath: path) else {
            throw RexError("Install Rex 1.0.1 in /Applications, open it once, then retry. Portal requires the local Rex server.")
        }
        let verifier = Process()
        verifier.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        verifier.arguments = ["--verify", #"-R=anchor apple generic and identifier "com.superlogical.rex.server" and certificate leaf[subject.OU] = "AG92C3PT77""#, path]
        verifier.standardError = FileHandle.nullDevice
        try verifier.run()
        verifier.waitUntilExit()
        guard verifier.terminationStatus == 0 else {
            throw RexError("Could not verify the Rex server signature. Reinstall Rex from Superlogical and retry.")
        }
    }
}

final class RexStream {
    private let process = Process()
    var pid: Int32 { process.processIdentifier }
    private let input = Pipe()
    private let output = Pipe()
    private var source: DispatchSourceRead?
    private var decoder = StreamTextDecoder()

    init(client: RexClient, block: String, markerID: UUID, helper: URL) throws {
        let path = try client.remote?.endpoint ?? RexServer.socket()
        let result = try client.request("ticket", ["block": block])
        guard let ticket = result["ticket"] as? String else { throw RexError("Missing Rex stream ticket") }
        process.executableURL = helper
        process.arguments = [path, markerID.uuidString]
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        do {
            try input.fileHandleForWriting.write(contentsOf: Data((ticket + "\n").utf8))
            let handle = output.fileHandleForReading
            var event = pollfd(fd: handle.fileDescriptor, events: Int16(POLLIN), revents: 0)
            guard Darwin.poll(&event, 1, 5000) > 0, try handle.read(upToCount: 1) == Data([1]) else {
                throw RexError("Rex stream handshake or snapshot failed")
            }
        } catch {
            if process.isRunning { process.terminate() }
            throw error
        }
    }

    // Bound memory and let the pipe apply backpressure while the session queue is busy.
    func listen(on queue: DispatchQueue, receive: @escaping (String) -> Void, ended: @escaping () -> Void) {
        let handle = output.fileHandleForReading
        let source = DispatchSource.makeReadSource(fileDescriptor: handle.fileDescriptor, queue: queue)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let chunk = handle.availableData
            if chunk.isEmpty {
                self.source?.cancel()
                ended()
            } else {
                let text = self.decoder.consume(chunk)
                if !text.isEmpty { receive(text) }
            }
        }
        source.setCancelHandler { try? handle.close() }
        self.source = source
        source.resume()
    }

    deinit {
        source?.cancel()
        try? input.fileHandleForWriting.close()
    }
}

struct StreamTextDecoder {
    private var carry = Data()

    mutating func consume(_ chunk: Data) -> String {
        let bytes = carry.isEmpty ? chunk : carry + chunk
        carry.removeAll()
        // A pipe read can split any UTF-8 scalar, including a four-byte emoji.
        if let start = bytes.suffix(4).lastIndex(where: { $0 & 0xc0 != 0x80 }) {
            let head = bytes[start]
            let size = (0xc2...0xdf).contains(head) ? 2 : (0xe0...0xef).contains(head) ? 3 :
                (0xf0...0xf4).contains(head) ? 4 : 1
            if bytes.endIndex - start < size {
                carry = Data(bytes[start...])
                return String(decoding: bytes[..<start], as: UTF8.self)
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}

/// One local journal per Portal block. Never persist WebSocket tickets or resume tokens.
final class RexJournal {
    private let url: URL
    private var file: FileHandle?
    private let limit: Int
    private var count = 0
    private static let start = Data("\u{1b}]133;C;".utf8)

    init(url: URL, limit: Int = 8 * 1024 * 1024) {
        self.url = url
        self.limit = limit
    }

    func read() throws -> String {
        guard FileManager.default.fileExists(atPath: url.path) else { return "" }
        return String(decoding: try Data(contentsOf: url), as: UTF8.self)
    }

    func append(_ text: String) throws {
        guard !text.isEmpty else { return }
        if file == nil {
            let fd = Darwin.open(url.path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            count = Int(try handle.seekToEnd())
            file = handle
        }
        let data = Data(text.utf8)
        try file?.write(contentsOf: data)
        count += data.count
        if count > limit + limit / 2 {
            let bytes = try Data(contentsOf: url)
            let tail = bytes.suffix(limit)
            if let first = tail.range(of: Self.start) {
                try replace(Data(bytes[first.lowerBound...]))
            } else {
                // A single very long command can outgrow the budget. Keep its
                // opening record so replay can still pair it with the exit status.
                var retained = Data()
                if let last = bytes.range(of: Self.start, options: .backwards),
                   let end = bytes[last.upperBound...].firstIndex(of: 7), end - last.lowerBound < limit / 4 {
                    retained.append(bytes[last.lowerBound...end])
                }
                retained.append(Data("[earlier output trimmed]\r\n".utf8))
                retained.append(tail)
                try replace(retained)
            }
        }
    }

    private func replace(_ data: Data) throws {
        file = nil
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        count = data.count
    }

    static func unfinished(_ history: String) -> Bool {
        guard let start = history.range(of: "\u{1b}]133;C;", options: .backwards) else { return false }
        return !history[start.upperBound...].contains("\u{1b}]133;D;")
    }

    func clear() throws {
        let bytes = Data(try read().utf8)
        if let start = bytes.range(of: Self.start, options: .backwards),
           bytes[start.upperBound...].range(of: Data("\u{1b}]133;D;".utf8)) == nil {
            try replace(Data(bytes[start.lowerBound...]))
        } else {
            try replace(Data())
        }
    }
}
#endif
