#if os(macOS)
import AppKit

final class TerminalOutputProcessor {
    struct Snapshot {
        let blockID: UUID
        let plainText: String
        let attributedText: NSAttributedString
        let isAlternateScreenActive: Bool
        let isApplicationCursorModeActive: Bool
        let mouseTrackingMode: Ansi.MouseTrackingMode?
        let usesSGRMouseMode: Bool
    }

    enum Event {
        case snapshot(Snapshot)
        case marker(PortalMarker, isReplay: Bool)
        case replayCommandStarted(blockID: UUID, command: String)
    }

    var onEvent: ((Event) -> Void)?

    private let queue = DispatchQueue(label: "dev.mxcl.portal.terminal.output-render", qos: .userInitiated)
    private let flushDelay: DispatchTimeInterval
    private let inputFeedbackFlushDelay: DispatchTimeInterval = .milliseconds(2)
    private let terminalScreen = Ansi.TerminalScreen(rows: 30, cols: 100)
    private let styledRenderer = Ansi.StyledTextRenderer(rows: 30)
    private var pendingShellOutput = ""
    private var isShellOutputFlushScheduled = false
    private var isInputFeedbackPending = false
    private var markerParser = PortalMarkerParser()
    private var pendingBlockID: UUID?
    private var activeBlockID: UUID?
    private var activeBlockCwd: String?
    private var isReplayingCommand = false
    private var isReplayingHistoryOutput = false
    private var replayFallbackCommand: String?
    private var usesPagerScreenRendering = false
    private var didSeeAlternateScreenSwitch = false
    private var isAlternateScreenActive = false
    private var isApplicationCursorModeActive = false
    private var mouseTrackingMode: Ansi.MouseTrackingMode?
    private var usesSGRMouseMode = false

    init(flushDelay: DispatchTimeInterval = .milliseconds(33)) {
        self.flushDelay = flushDelay
    }

    func resetForCommand(blockID: UUID, cwd: String, usesPagerScreenRendering: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            self.pendingShellOutput.removeAll(keepingCapacity: true)
            self.isShellOutputFlushScheduled = false
            self.isInputFeedbackPending = false
            self.markerParser.reset()
            self.pendingBlockID = blockID
            self.activeBlockID = nil
            self.activeBlockCwd = cwd
            self.isReplayingCommand = false
            self.usesPagerScreenRendering = usesPagerScreenRendering
            self.didSeeAlternateScreenSwitch = false
            self.isAlternateScreenActive = false
            self.isApplicationCursorModeActive = false
            self.mouseTrackingMode = nil
            self.usesSGRMouseMode = false
            self.terminalScreen.resetForCommand()
            self.styledRenderer.reset()
        }
    }

    func resetForReplay(fallbackCommand: String? = nil) {
        queue.async { [weak self] in
            guard let self else { return }
            self.resetForReplayOnQueue()
            self.replayFallbackCommand = fallbackCommand
        }
    }

    func replayShellOutput(_ text: String, completion: (() -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else { return }
            self.isReplayingHistoryOutput = true
            self.resetForReplayOnQueue()
            self.consumeShellOutput(Self.replayText(text, fallbackCommand: self.replayFallbackCommand))
            self.replayFallbackCommand = nil
            self.isReplayingHistoryOutput = false
            self.flushPendingShellOutputOnQueue()
            DispatchQueue.main.async {
                completion?()
            }
        }
    }

    func enqueueShellOutput(_ text: String) {
        // Only Rex owns the PTY. Replies sent over its input channel can arrive
        // after the querying program exits and become the next shell command.
        queue.async { [weak self] in
            self?.enqueueShellOutputOnQueue(text)
        }
    }

    func prioritizeNextOutputForInput() {
        queue.async { [weak self] in
            self?.isInputFeedbackPending = true
        }
    }

    func flushAndFinish(_ completion: (() -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else { return }
            self.flushPendingShellOutputOnQueue()
            self.activeBlockID = nil
            self.activeBlockCwd = nil
            DispatchQueue.main.async {
                completion?()
            }
        }
    }

    func resize(rows: Int, cols: Int) {
        queue.async { [weak self] in
            self?.terminalScreen.resize(rows: rows, cols: cols)
            self?.styledRenderer.resize(rows: rows)
        }
    }

    private func enqueueShellOutputOnQueue(_ text: String) {
        if isReplayingHistoryOutput {
            pendingShellOutput += text
            return
        }

        pendingShellOutput += text
        let delay = consumeInputFeedbackPriority() ? inputFeedbackFlushDelay : flushDelay
        guard !isShellOutputFlushScheduled else { return }

        isShellOutputFlushScheduled = true
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.flushPendingShellOutputOnQueue()
        }
    }

    private func consumeInputFeedbackPriority() -> Bool {
        guard isInputFeedbackPending else { return false }
        isInputFeedbackPending = false
        return true
    }

    private func resetForReplayOnQueue() {
        pendingShellOutput.removeAll(keepingCapacity: true)
        isShellOutputFlushScheduled = false
        isInputFeedbackPending = false
        markerParser.reset()
        pendingBlockID = nil
        activeBlockID = nil
        activeBlockCwd = nil
        isReplayingCommand = false
        usesPagerScreenRendering = false
        didSeeAlternateScreenSwitch = false
        isAlternateScreenActive = false
        isApplicationCursorModeActive = false
        mouseTrackingMode = nil
        usesSGRMouseMode = false
        terminalScreen.resetForCommand()
        styledRenderer.reset()
    }

    private func flushPendingShellOutputOnQueue() {
        guard !pendingShellOutput.isEmpty else {
            isShellOutputFlushScheduled = false
            return
        }

        let text = pendingShellOutput
        pendingShellOutput.removeAll(keepingCapacity: true)
        isShellOutputFlushScheduled = false
        consumeShellOutput(text)
    }

    private func consumeShellOutput(_ text: String) {
        let events = markerParser.consume(text)
        let prioritizedCompletionIndex = isReplayingHistoryOutput ? nil : events.lastIndex {
            guard case .marker(let marker) = $0,
                  case .commandFinished = marker.kind
            else { return false }
            return true
        }
        if let prioritizedCompletionIndex,
           case .marker(let marker) = events[prioritizedCompletionIndex] {
            emit(.marker(marker, isReplay: false))
        }

        for (index, event) in events.enumerated() {
            switch event {
            case .text(let visible):
                flushVisible(visible)
            case .marker(let marker):
                // A resize shares the output queue with Vim's cursor addresses.
                // Rex can select another client's grid while we are attached.
                if case .unknown("G", let payload) = marker.kind {
                    let fields = payload.split(separator: ";", omittingEmptySubsequences: false)
                    if fields.count == 2, let rows = Int(fields[0]), let cols = Int(fields[1]),
                       (1...4096).contains(rows), (1...4096).contains(cols), rows * cols <= 1_000_000 {
                        terminalScreen.resize(rows: rows, cols: cols)
                        styledRenderer.resize(rows: rows)
                    }
                    continue
                }
                if index != prioritizedCompletionIndex {
                    emit(.marker(marker, isReplay: isReplayingCommand))
                }
                if case .commandStarted(let command) = marker.kind {
                    if let pendingBlockID {
                        activeBlockID = pendingBlockID
                        self.pendingBlockID = nil
                        isReplayingCommand = false
                    } else {
                        let blockID = UUID()
                        terminalScreen.resetForCommand()
                        styledRenderer.reset()
                        isAlternateScreenActive = false
                        isApplicationCursorModeActive = false
                        mouseTrackingMode = nil
                        usesSGRMouseMode = false
                        activeBlockID = blockID
                        activeBlockCwd = nil
                        isReplayingCommand = true
                        emit(.replayCommandStarted(
                            blockID: blockID,
                            command: command
                        ))
                    }
                }
                if case .commandFinished = marker.kind {
                    activeBlockID = nil
                    pendingBlockID = nil
                    activeBlockCwd = nil
                    isReplayingCommand = false
                }
            }
        }
    }

    private func flushVisible(_ text: String) {
        guard !text.isEmpty, let activeBlockID else { return }
        consumeVisible(text, blockID: activeBlockID) { [weak self] snapshot in
            self?.emit(.snapshot(snapshot))
        }
    }

    private func consumeVisible(
        _ text: String,
        blockID: UUID,
        onSnapshot: (Snapshot) -> Void
    ) {
        let switches = Ansi.alternateScreenSwitchRanges(in: text)
        guard !switches.isEmpty else {
            consumeVisibleSegment(text, blockID: blockID, onSnapshot: onSnapshot)
            return
        }

        var cursor = text.startIndex
        for screenSwitch in switches {
            consumeVisibleSegment(
                String(text[cursor..<screenSwitch.range.lowerBound]),
                blockID: blockID,
                onSnapshot: onSnapshot
            )
            didSeeAlternateScreenSwitch = true
            consumeScreen(
                String(text[screenSwitch.range]),
                blockID: blockID,
                onSnapshot: onSnapshot
            )
            cursor = screenSwitch.range.upperBound
        }
        consumeVisibleSegment(String(text[cursor...]), blockID: blockID, onSnapshot: onSnapshot)
    }

    private func consumeVisibleSegment(
        _ text: String,
        blockID: UUID,
        onSnapshot: (Snapshot) -> Void
    ) {
        guard !text.isEmpty else { return }
        if isAlternateScreenActive || (usesPagerScreenRendering && !didSeeAlternateScreenSwitch) {
            consumeScreen(text, blockID: blockID, onSnapshot: onSnapshot)
        } else {
            let state = terminalScreen.process(text)
            isApplicationCursorModeActive = state.isApplicationCursorModeActive
            mouseTrackingMode = state.mouseTrackingMode
            usesSGRMouseMode = state.usesSGRMouseMode
            let rendered = styledRenderer.process(text, linkBaseDirectory: activeBlockCwd)
            onSnapshot(snapshot(
                blockID: blockID,
                plainText: rendered.plainText,
                attributedText: rendered.attributedText
            ))
        }
    }

    private func consumeScreen(
        _ text: String,
        blockID: UUID,
        onSnapshot: (Snapshot) -> Void
    ) {
        let state = terminalScreen.process(text, preservesAllRows: true)
        isAlternateScreenActive = state.isAlternateScreenActive
        isApplicationCursorModeActive = state.isApplicationCursorModeActive
        mouseTrackingMode = state.mouseTrackingMode
        usesSGRMouseMode = state.usesSGRMouseMode
        if state.isAlternateScreenActive || (usesPagerScreenRendering && !didSeeAlternateScreenSwitch) {
            onSnapshot(snapshot(
                blockID: blockID,
                plainText: state.text,
                attributedText: state.attributedText
            ))
        } else {
            let rendered = styledRenderer.process("", linkBaseDirectory: activeBlockCwd)
            onSnapshot(snapshot(
                blockID: blockID,
                plainText: rendered.plainText,
                attributedText: rendered.attributedText
            ))
        }
    }

    private func snapshot(
        blockID: UUID,
        plainText: String,
        attributedText: NSAttributedString
    ) -> Snapshot {
        Snapshot(
            blockID: blockID,
            plainText: plainText,
            attributedText: attributedText,
            isAlternateScreenActive: isAlternateScreenActive,
            isApplicationCursorModeActive: isApplicationCursorModeActive,
            mouseTrackingMode: mouseTrackingMode,
            usesSGRMouseMode: usesSGRMouseMode
        )
    }

    static func alternateScreenTranscriptSelfTest() -> Bool {
        func finalSnapshot(for text: String) -> Snapshot? {
            let processor = TerminalOutputProcessor()
            let blockID = UUID()
            var last: Snapshot?
            processor.consumeVisible(text, blockID: blockID) { snapshot in
                last = snapshot
            }
            return last
        }

        return finalSnapshot(for: "before\n\u{1B}[?1049heditor text\u{1B}[?1049lafter\n")?.plainText == "before\nafter\n"
            && finalSnapshot(for: "\u{1B}[?1049heditor text\u{1B}[?1049l")?.plainText == ""
            && finalSnapshot(for: "\u{1B}[?1h\u{1B}=\u{1B}[?1049hpager")?.isApplicationCursorModeActive == true
            && finalSnapshot(for: "\u{1B}[?1000h\u{1B}[?1002h\u{1B}[?1006hmouse")?.mouseTrackingMode == .button
            && finalSnapshot(for: "\u{1B}[?1003h\u{1B}[?1006hmouse")?.usesSGRMouseMode == true
    }

    static func terminalQueriesAreInvisibleSelfTest() -> Bool {
        let processor = TerminalOutputProcessor()
        var last: Snapshot?
        let id = UUID()
        for chunk in ["before\u{1B}]11;?", "\u{7}\u{1B}]10;?\u{1B}", "\\\u{1B}[6nafter"] {
            processor.consumeVisible(chunk, blockID: id) { last = $0 }
        }
        return last?.plainText == "beforeafter"
    }

    static func inputFeedbackPrioritySelfTest() -> Bool {
        let processor = TerminalOutputProcessor()
        return processor.queue.sync {
            processor.isInputFeedbackPending = true
            processor.enqueueShellOutputOnQueue("\u{1B}[41;130H~@k")
            guard processor.pendingShellOutput.hasSuffix("~@k") else { return false }
            processor.enqueueShellOutputOnQueue("\u{1B}[41;130H   ")
            return processor.pendingShellOutput.hasSuffix("~@k\u{1B}[41;130H   ")
        }
    }

    static func truncatedHistoryReplaySelfTest() -> Bool {
        let finish = "output\u{1B}]133;P;L3RtcA==\u{7}\u{1B}]133;D;0\u{7}"
        let restored = replayText(finish, fallbackCommand: "make release")
        let existing = "\u{1B}]133;C;bWFrZSByZWxlYXNl\u{7}" + finish
        let startup = "export PORTAL=1\r\nPROMPT=''\r\n\u{1B}]133;R;L3RtcA==\u{7}"
        return restored.hasPrefix("\u{1B}]133;C;bWFrZSByZWxlYXNl\u{7}")
            && replayText(existing, fallbackCommand: "make release") == existing
            && replayText("", fallbackCommand: "make release").isEmpty
            && replayText(startup, fallbackCommand: "p") == startup
            && replayText(startup + existing, fallbackCommand: "p") == startup + existing
    }

    private static func replayText(_ text: String, fallbackCommand: String?) -> String {
        let text = TerminalHistory.normalizedReplay(text)
        // A retained shell-ready marker identifies startup output, not a truncated command.
        guard !text.isEmpty,
              !text.contains("\u{1B}]133;R;"),
              !text.contains("\u{1B}]133;C;"),
              let fallbackCommand
        else { return text }
        return "\u{1B}]133;C;\(Data(fallbackCommand.utf8).base64EncodedString())\u{7}" + text
    }

    private func emit(_ event: Event) {
        DispatchQueue.main.async { [weak self] in
            self?.onEvent?(event)
        }
    }
}

#endif
