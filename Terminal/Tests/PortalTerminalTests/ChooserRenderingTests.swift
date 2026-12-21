#if os(macOS)
import Testing
@testable import PortalTerminal

struct ChooserRenderingTests {
    private let esc = "\u{1B}"

    @Test func keyboardNegotiationPreservesChooserPosition() {
        let csi = esc + "["
        // Reduced from Claude Code 2.1.352. It repaints only the changed cells.
        let initial = "Header\r\nQuestion\r\n ❯ No\r\n   Yes\r\n\r\n enter\r\n\(csi)1C\(csi)4A"
        let keyboard = "\(csi)?u\(csi)<u\(csi)>5u\(csi)>4;2m"
        let down = "\(csi)1D\(csi)4B\r\(csi)1C\(csi)4A \r\(csi)1C\(csi)1B❯\r\r\n\r\n\r\n\(csi)1C\(csi)3A"
        let up = "\(csi)1D\(csi)3B\r\(csi)1C\(csi)4A❯\r\(csi)1C\(csi)1B \r\r\n\r\n\r\n\(csi)1C\(csi)4A"
        let block = Ansi.StyledTextRenderer(rows: 30)
        let screen = Ansi.TerminalScreen(rows: 30, cols: 80)
        for (part, expected) in [(initial, " ❯ No\n   Yes"), (keyboard + down, "   No\n ❯ Yes"), (up, " ❯ No\n   Yes")] {
            let prefix = "Header\nQuestion\n" + expected
            #expect(block.process(part).plainText.hasPrefix(prefix))
            #expect(screen.process(part).text.hasPrefix(prefix))
        }
    }

    @Test func splitGraphicsProbeDoesNotPrintOrMoveCursor() {
        let block = Ansi.StyledTextRenderer()
        let screen = Ansi.TerminalScreen(rows: 3, cols: 80)
        for part in ["A\(esc)", "_Gi=1,a=q,t=d,f=24;AAAA", esc, "\\B"] {
            _ = block.process(part)
            screen.process(part)
        }
        #expect(block.process("").plainText == "AB")
        #expect(screen.state.text.hasPrefix("AB"))
    }

    @Test func ordinarySaveAndRestoreStillWork() {
        let text = "A\(esc)[sXX\(esc)[uBC"
        #expect(Ansi.visibleText(from: text) == "ABC")
        #expect(Ansi.TerminalScreen(rows: 2, cols: 20).process(text).text.hasPrefix("ABC"))
    }
}
#endif
