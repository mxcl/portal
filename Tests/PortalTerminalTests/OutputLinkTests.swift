#if os(macOS)
import AppKit
import Testing
@testable import PortalTerminal

struct OutputLinkTests {
    @Test @MainActor func activationClickHoversLinkWithoutAcceptingFirstMouse() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 80),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let output = BlockOutputTextView(frame: window.contentView!.bounds)
        window.contentView = output
        output.textStorage?.setAttributedString(NSAttributedString(
            string: "link plain link", attributes: [.font: NSFont.monospacedSystemFont(ofSize: 14, weight: .regular)]
        ))
        output.textStorage?.addAttribute(.link, value: "https://example.com", range: NSRange(location: 0, length: 4))
        output.textStorage?.addAttribute(.link, value: "https://example.com", range: NSRange(location: 11, length: 4))
        let layout = try #require(output.layoutManager)
        let container = try #require(output.textContainer)
        layout.ensureLayout(for: container)

        func click(atGlyph index: Int, offset: CGFloat = 0) throws -> NSEvent {
            let rect = layout.boundingRect(forGlyphRange: NSRange(location: index, length: 1), in: container)
            let point = NSPoint(x: rect.midX + output.textContainerOrigin.x + offset, y: rect.midY + output.textContainerOrigin.y)
            return try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: output.convert(point, to: nil),
                                                   modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                                   context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }

        let linkClick = try click(atGlyph: 1)
        #expect(!output.acceptsFirstMouse(for: linkClick))
        #expect(layout.temporaryAttribute(.underlineStyle, atCharacterIndex: 1, effectiveRange: nil) != nil)
        let trailingWhitespace = try click(atGlyph: 14, offset: 40)
        #expect(output.acceptsFirstMouse(for: trailingWhitespace))
        let plainClick = try click(atGlyph: 6)
        #expect(output.acceptsFirstMouse(for: plainClick))
        #expect(layout.temporaryAttribute(.underlineStyle, atCharacterIndex: 1, effectiveRange: nil) == nil)
    }
}
#endif
