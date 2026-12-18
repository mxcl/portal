import Foundation
import Testing
@testable import PortalTerminal

@Suite struct RexTests {
    @Test func restoreBoundaries() {
        var parser = RexTranscript(id: "abc")
        let ready = "prompt\r\n\u{1b}[0m\u{1b}[38;5;86m~RPabc:R;~\u{1b}[0m"
        #expect(parser.update(ready, isAlternate: false) == "\u{1b}]133;R;\u{7}")
        let output = ready + "\r\n\r\n~RPabc:C;ZWNobyBoaQ==~\r\nhi"
        #expect(parser.update(output, isAlternate: false) == "\u{1b}]133;C;ZWNobyBoaQ==\u{7}hi")
        #expect(parser.update(output, isAlternate: false).isEmpty)
        #expect(parser.update("editor", isAlternate: true).contains("\u{1b}[?1049h"))
        #expect(parser.update(output + "\r\n~RPabc:D;1~", isAlternate: false) == "\u{1b}[?1049l\u{1b}]133;D;1\u{7}")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["REX_PORTAL_INTEGRATION"] == "1"))
    func realRex() throws {
        let id = UUID().uuidString
        let target = try RexClient.create(id: id, directory: URL(fileURLWithPath: "/tmp"), shell: "/bin/zsh")
        defer { try? target.close() }
        let server = try RexClient.run(["whoami", "--json"])
        let serverPID = try #require((JSONSerialization.jsonObject(with: server) as? [String: Any])?["pid"] as? Int)
        let info = try RexClient.run(["block", "call", "-b", target.block, "process"])
        let child = try #require((JSONSerialization.jsonObject(with: info) as? [String: Any])?["child"] as? [String: Any])
        let shellPID = try #require(child["pid"] as? Int)
        var process = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        #expect(proc_pidinfo(Int32(shellPID), PROC_PIDTBSDINFO, 0, &process, size) == size)
        #expect(Int(process.pbi_ppid) == serverPID)
        var client: RexClient? = try RexClient(target)
        var transcript = RexTranscript(id: id)
        func write(_ script: String) throws {
            _ = try client?.request("write", ["data": transcript.envelope(script)])
        }
        func read(until marker: String) throws -> String {
            var output = ""
            for _ in 0..<100 {
                Thread.sleep(forTimeInterval: 0.05)
                if let frame = try client?.request("snapshot"), let text = frame["content"] as? String {
                    output += transcript.update(text, isAlternate: frame["alternate"] as? Bool == true)
                    if output.contains(marker) { return output }
                }
            }
            throw RexError("Missing marker \(marker.debugDescription), received \(output.suffix(150).debugDescription)")
        }
        try write(PortalCommandEnvelope.shellBootstrapScript)
        _ = try read(until: "133;R;")
        try write("PROMPT=''; RPROMPT=''; unsetopt prompt_cr prompt_sp; printf '\\033]133;R;%s\\a' \"$(pwd | base64)\"\n")
        _ = try read(until: "133;R;")
        _ = try client?.request("resize", ["columns": 94, "rows": 37])
        try write(PortalCommandEnvelope.shellScript(for: "stty size; echo BEFORE-$$; sleep 0.5; echo AFTER-$$; false"))
        let start = try read(until: "BEFORE-")
        #expect(start.contains("37 94"))
        client = nil
        Thread.sleep(forTimeInterval: 0.7)
        let saved = try RexBinding.load(id)
        #expect(saved.block == target.block)
        client = try RexClient(saved)
        transcript = RexTranscript(id: id)
        let replay = try read(until: "133;D;1")
        #expect(replay.contains("BEFORE-\(shellPID)"))
        #expect(replay.contains("AFTER-\(shellPID)"))
        #expect(replay.contains("133;C;"))
        #expect(try RexBinding.list().contains { $0.sessionID == id })
        try write(PortalCommandEnvelope.shellScript(for: #"printf '\033[?1049h\033[2J\033[HREX-FULLSCREEN'; sleep 0.5; printf '\033[?1049l'"#))
        let alt = try read(until: "REX-FULLSCREEN")
        #expect(alt.contains("\u{1b}[?1049h"))
        let primary = try read(until: "133;D;0")
        #expect(primary.contains("\u{1b}[?1049l"))
        client = nil
        try target.close()
        #expect(throws: RexError.self) { try RexBinding.load(id) }
        #expect(try !RexClient.sessionIDs().contains(target.session))
    }
}
