import Foundation
import Cocoa
import ApplicationServices
import os.log

private let logger = Logger(subsystem: "com.dynamicisland.app", category: "monitor")

// File logger for debugging
private func logToFile(_ message: String) {
    let logPath = "/tmp/dynamic_island_debug.log"
    let timestamp = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
    let line = "[\(timestamp)] \(message)\n"
    if let data = line.data(using: .utf8) {
        if let fileHandle = FileHandle(forWritingAtPath: logPath) {
            fileHandle.seekToEndOfFile()
            fileHandle.write(data)
            try? fileHandle.close()
        } else {
            FileManager.default.createFile(atPath: logPath, contents: data)
        }
    }
}

/// Check if a tty is in raw mode (allows arrow key navigation)
private func isTTYInRawMode(pid: pid_t) -> Bool {
    logToFile("isTTYInRawMode called for pid \(pid)")

    // Get the tty device for this process using lsof
    let task = Process()
    task.launchPath = "/usr/sbin/lsof"
    task.arguments = ["-p", "\(pid)"]

    let pipe = Pipe()
    task.standardOutput = pipe
    task.standardError = FileHandle.nullDevice

    do {
        try task.run()
        task.waitUntilExit()

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let output = String(data: data, encoding: .utf8) ?? ""
        logToFile("lsof output length: \(output.count)")

        // Find the tty device (format: "name pid user 0u CHR ... /dev/ttysXXX")
        var ttyPath: String?
        for line in output.components(separatedBy: "\n") {
            // Look for stdin (0u) with tty device
            if line.contains("0u") && line.contains("/dev/tty") {
                // Extract the tty path from the end of the line
                if let range = line.range(of: "/dev/tty") {
                    ttyPath = String(line[range.lowerBound...])
                        .trimmingCharacters(in: .whitespaces)
                    logToFile("Found TTY: \(ttyPath ?? "nil")")
                    break
                }
            }
        }

        guard let tty = ttyPath else {
            return false
        }

        // Check if tty is in raw mode using stty
        let sttyTask = Process()
        sttyTask.launchPath = "/bin/stty"
        sttyTask.arguments = ["-f", tty, "-a"]

        let sttyPipe = Pipe()
        sttyTask.standardOutput = sttyPipe
        sttyTask.standardError = FileHandle.nullDevice

        try sttyTask.run()
        sttyTask.waitUntilExit()

        let sttyData = sttyPipe.fileHandleForReading.readDataToEndOfFile()
        let sttyOutput = String(data: sttyData, encoding: .utf8) ?? ""

        // Raw mode indicators:
        // - icanon (canonical mode) is OFF: "-icanon"
        // This means the terminal is in raw mode and can accept arrow keys
        if sttyOutput.contains("-icanon") {
            logToFile("TTY \(tty) is in RAW mode (-icanon)")
            return true
        }

        return false
    } catch {
        logToFile("isTTYInRawMode error: \(error)")
        return false
    }
}

/// Traffic light state
enum TrafficLightState {
    case red      // Claude is outputting
    case yellow   // Waiting for user selection
    case green    // Idle / completed
}

/// Session information extracted from terminal output
struct SessionInfo {
    var round: Int?           // Current conversation round
    var tokensUsed: Int?      // Tokens used (actual count, e.g., 12300 for "12.3k tokens")
}

/// Action type for waiting state
enum WaitingAction {
    case yesNo       // Need to type Y/N
    case select      // Use arrow keys to select, Enter to confirm
    case input       // Need to type something
}

/// Status for the dynamic island
enum IslandStatus {
    case idle      // Green - compact
    case thinking  // Red - expanded
    case waiting   // Yellow - expanded

    /// Convert from TrafficLightState
    init(from state: TrafficLightState) {
        switch state {
        case .green: self = .idle
        case .red: self = .thinking
        case .yellow: self = .waiting
        }
    }
}

/// Combined state for dynamic island
struct IslandState {
    var status: IslandStatus
    var sessionInfo: SessionInfo?
    var waitingAction: WaitingAction?  // What action is needed when waiting

    init(status: IslandStatus, sessionInfo: SessionInfo? = nil, waitingAction: WaitingAction? = nil) {
        self.status = status
        self.sessionInfo = sessionInfo
        self.waitingAction = waitingAction
    }

    init(from state: TrafficLightState, sessionInfo: SessionInfo? = nil, waitingAction: WaitingAction? = nil) {
        self.status = IslandStatus(from: state)
        self.sessionInfo = sessionInfo
        self.waitingAction = waitingAction
    }
}

/// Per-window tracking state. Keyed by (pid, windowID) so multiple terminals
/// belonging to the same app no longer trample each other.
private struct WindowKey: Hashable {
    let pid: pid_t
    let windowID: CGWindowID
}

private struct WindowTrack {
    var lastOutputHash: Int = 0
    var lastChangeAt: Date = .distantPast
    var lastState: TrafficLightState = .green
}

/// Monitors Claude Code terminal output via Accessibility API
class ProcessMonitor {
    private var tracks: [WindowKey: WindowTrack] = [:]

    /// How long after the last detected output change we keep the light RED.
    /// This swallows the spinner's "tick / no-tick" jitter and any single-poll
    /// gaps where the AX text happens to be identical between two reads.
    private let redHoldInterval: TimeInterval = 1.5

    /// Get the current state for a Claude window.
    func getState(for window: ClaudeWindow) -> TrafficLightState {
        // For minimized/hidden windows, we can't detect state via AX
        // Return the last known state or green
        if window.isMinimized {
            let key = WindowKey(pid: window.processID, windowID: CGWindowID(window.claudePID))
            let track = tracks[key] ?? WindowTrack()
            return track.lastState
        }

        let key = WindowKey(pid: window.processID, windowID: window.windowID)
        var track = tracks[key] ?? WindowTrack()

        // 1. Pull terminal text for THIS specific window.
        guard let rawContent = getTerminalContent(for: window) else {
            logToFile("[\(window.windowID)] no AX content; keeping last state \(track.lastState)")
            return track.lastState
        }

        // 2. Strip the input-box region and the animated spinner/timer.
        //    Only the "output region" should drive RED.
        let outputRegion = stripInputBox(from: rawContent)
        let normalized = normalizeForHash(outputRegion)

        // 3. Decide state with correct priority: YELLOW > RED > GREEN.
        let state = decideState(
            outputRegion: outputRegion,
            normalizedOutput: normalized,
            track: &track,
            windowID: window.windowID,
            pid: window.claudePID
        )

        track.lastState = state
        tracks[key] = track
        return state
    }

    /// Get the full island state including session info
    func getIslandState(for window: ClaudeWindow) -> IslandState {
        // For minimized/hidden windows, return basic state
        if window.isMinimized {
            let key = WindowKey(pid: window.processID, windowID: CGWindowID(window.claudePID))
            let track = tracks[key] ?? WindowTrack()
            return IslandState(from: track.lastState)
        }

        let basicState = getState(for: window)

        // Try to get session info from terminal content
        guard let rawContent = getTerminalContent(for: window) else {
            return IslandState(from: basicState)
        }

        let sessionInfo = parseSessionInfo(from: rawContent)
        let waitingAction = basicState == .yellow ? detectWaitingAction(from: rawContent, pid: window.claudePID) : nil
        return IslandState(from: basicState, sessionInfo: sessionInfo, waitingAction: waitingAction)
    }

    /// Detect what kind of action is needed when waiting
    private func detectWaitingAction(from text: String, pid: pid_t) -> WaitingAction? {
        let lines = text.components(separatedBy: "\n")
        let tail = Array(lines.suffix(20))

        // Check for selection cursor (❯) at line start with number
        let cursorAtStart = try? NSRegularExpression(pattern: #"^\s*❯\s+\d"#)
        for line in tail {
            if cursorAtStart?.firstMatch(in: line, range: NSRange(location: 0, length: line.utf16.count)) != nil {
                return .select
            }
        }

        // Check for Y/N prompts
        let joined = tail.joined(separator: "\n").lowercased()
        if joined.contains("[y/n]") || joined.contains("(y/n)") || joined.contains("(y/n/a)") {
            return .yesNo
        }

        // Check for Yes/No options on adjacent lines
        for i in 0..<tail.count-1 {
            let line1 = tail[i].lowercased()
            let line2 = tail[i+1].lowercased()
            if (line1.contains("yes") && line2.contains("no")) ||
               (line1.contains("no") && line2.contains("yes")) {
                return .yesNo
            }
        }

        // Default to input needed
        return .input
    }

    /// Extract session info from terminal output
    /// Looks for patterns like "Tokens: 12.3k" or "1.2k tokens"
    private func parseSessionInfo(from text: String) -> SessionInfo? {
        var info = SessionInfo()

        // Match token usage patterns: "12.3k tokens", "Tokens: 1,234", "1.2k tokens"
        let tokenPatterns = [
            #"(\d+(?:\.\d+)?)[kK]\s*tokens"#,
            #"[Tt]okens?:\s*(\d+(?:[,.\d]*))"#,
            #"(\d+(?:[,.\d]*))\s*tokens"#
        ]

        for pattern in tokenPatterns {
            if let match = text.range(of: pattern, options: .regularExpression) {
                let matched = String(text[match])
                // Extract number from match
                let numPattern = #"(\d+(?:\.\d+)?)"#
                if let numRange = matched.range(of: numPattern, options: .regularExpression) {
                    let numStr = String(matched[numRange])
                        .replacingOccurrences(of: ",", with: "")
                    if let num = Double(numStr) {
                        // If matched pattern contains 'k', multiply by 1000
                        if matched.lowercased().contains("k") {
                            info.tokensUsed = Int(num * 1000)
                        } else {
                            info.tokensUsed = Int(num)
                        }
                        break
                    }
                }
            }
        }

        // Match round number: "Round 2", "Turn 3", or "[1]" at line start
        // Note: The bracket pattern is intentionally last to prefer explicit Round/Turn markers
        let roundPatterns = [
            #"[Rr]ound\s*(\d+)"#,
            #"[Tt]urn\s*(\d+)"#,
            #"^\s*\[(\d+)\]"#  // Bracketed number at line start only
        ]

        for pattern in roundPatterns {
            if let match = text.range(of: pattern, options: .regularExpression) {
                let matched = String(text[match])
                if let numRange = matched.range(of: #"\d+"#, options: .regularExpression) {
                    if let num = Int(String(matched[numRange])) {
                        // Sanity check: round should be reasonable (1-999)
                        if num >= 1 && num <= 999 {
                            info.round = num
                            break
                        }
                    }
                }
            }
        }

        // Return info only if we found something useful
        return (info.tokensUsed != nil || info.round != nil) ? info : nil
    }

    /// Forget windows that no longer exist so the dictionary doesn't leak.
    func prune(activeWindows: [ClaudeWindow]) {
        let keep = Set(activeWindows.map { WindowKey(pid: $0.processID, windowID: $0.windowID) })
        tracks = tracks.filter { keep.contains($0.key) }
    }

    // MARK: - State machine

    private func decideState(
        outputRegion: String,
        normalizedOutput: String,
        track: inout WindowTrack,
        windowID: CGWindowID,
        pid: pid_t
    ) -> TrafficLightState {
        let now = Date()

        // YELLOW: Check for real selection menu (cursor + numbered options)
        if looksLikeSelectionPrompt(outputRegion) {
            logToFile("[\(windowID)] YELLOW (selection menu)")
            return .yellow
        }

        // Check if Claude is actively working (has spinner or "esc to interrupt")
        let isClaudeActive = looksLikeClaudeActive(outputRegion)

        // RED: Only when Claude is actively outputting
        // We check if the output changed AND Claude is showing active indicators
        let currentHash = normalizedOutput.hashValue
        let changed = (track.lastOutputHash != 0) && (currentHash != track.lastOutputHash)
        if track.lastOutputHash == 0 {
            // First sample: seed without flagging a change.
            track.lastOutputHash = currentHash
        }

        if changed && isClaudeActive {
            track.lastChangeAt = now
            track.lastOutputHash = currentHash
            logToFile("[\(windowID)] RED (Claude active + output changed)")
            return .red
        }
        if changed {
            // Output changed but Claude not active - just update hash, don't go red
            track.lastOutputHash = currentHash
            logToFile("[\(windowID)] Output changed but Claude not active, staying green")
        }
        if now.timeIntervalSince(track.lastChangeAt) < redHoldInterval && isClaudeActive {
            logToFile("[\(windowID)] RED (hold)")
            return .red
        }

        // GREEN: nothing changed for a while or Claude not active.
        return .green
    }

    /// Check if Claude is actively working (showing spinner or "esc to interrupt")
    private func looksLikeClaudeActive(_ text: String) -> Bool {
        // Check for Claude's active indicators
        let lowerText = text.lowercased()

        // "esc to interrupt" is shown when Claude is processing
        if lowerText.contains("esc to interrupt") {
            return true
        }

        // Check for braille spinner patterns (used by Claude)
        let braillePattern = #"[\u{2800}-\u{28FF}]"#
        if text.range(of: braillePattern, options: .regularExpression) != nil {
            return true
        }

        // Check for other spinner glyphs
        let spinnerPattern = #"[◐◓◑◒◴◷◶◵⣾⣽⣻⢿⡿⣟⣯⣷]"#
        if text.range(of: spinnerPattern, options: .regularExpression) != nil {
            return true
        }

        // Check for elapsed time indicator like "(12s ·" or "(1m 4s ·"
        let elapsedPattern = #"\(\d+[ms](\s+\d+[ms])?\s*·"#
        if text.range(of: elapsedPattern, options: .regularExpression) != nil {
            return true
        }

        return false
    }

    private func looksLikeSelectionPrompt(_ text: String) -> Bool {
        // Claude Code's selection menu is right above the input box.
        // Only check the last 8 lines to avoid matching old menus in terminal history.
        let lines = text.components(separatedBy: "\n")
        let tail = Array(lines.suffix(8))

        var cursorLineIndex: Int?
        var numberedLines: [Int] = []

        for (i, line) in tail.enumerated() {
            // Check for cursor at line start: "  ❯ 1." or "❯ 1."
            let cursorAtStart = try? NSRegularExpression(pattern: #"^\s*❯\s+\d"#)
            if cursorAtStart?.firstMatch(in: line, range: NSRange(location: 0, length: line.utf16.count)) != nil {
                cursorLineIndex = i
            }

            // Check for numbered options without cursor: "   1. xxx" or "  2) xxx"
            let numberedLine = try? NSRegularExpression(pattern: #"^\s*\d+[.)\]]\s+\S"#)
            if numberedLine?.firstMatch(in: line, range: NSRange(location: 0, length: line.utf16.count)) != nil {
                if !line.contains("❯") {
                    numberedLines.append(i)
                }
            }
        }

        // Real menu: cursor on a numbered line, AND at least one other numbered line nearby
        if let cursorIdx = cursorLineIndex {
            for numIdx in numberedLines {
                if abs(cursorIdx - numIdx) <= 3 {
                    return true
                }
            }
        }

        // Also check for Y/N prompts in last few lines
        let joined = tail.joined(separator: "\n").lowercased()
        if joined.contains("[y/n]") || joined.contains("(y/n)") || joined.contains("(y/n/a)") {
            return true
        }

        return false
    }

    /// Show invisible characters so we can see what AX really gave us.
    private func repr(_ s: String) -> String {
        let truncated = s.count > 120 ? String(s.prefix(120)) + "…" : s
        return "\"" + truncated
            .replacingOccurrences(of: "\t", with: "\\t")
            .replacingOccurrences(of: "\r", with: "\\r")
            + "\""
    }

    // MARK: - Content cleaning

    /// Drop the bottom "input box" region. Claude Code's TUI draws the input
    /// area with box-drawing borders (╭ ─ ╮ │ ╰ ╯). User keystrokes only
    /// mutate text *inside* that region, so excluding it makes typing
    /// invisible to the hash — which is exactly what we want.
    private func stripInputBox(from content: String) -> String {
        let lines = content.components(separatedBy: "\n")
        // Walk from the bottom up; once we find a line that contains a
        // box-drawing character, treat everything from there on as input chrome.
        let boxChars: Set<Character> = ["╭", "╮", "╯", "╰", "─", "│", "┌", "┐", "└", "┘", "━", "┃"]
        var cutoff = lines.count
        for i in stride(from: lines.count - 1, through: max(0, lines.count - 8), by: -1) {
            let line = lines[i]
            if line.contains(where: { boxChars.contains($0) }) {
                cutoff = i
            }
        }
        if cutoff < lines.count {
            return lines.prefix(cutoff).joined(separator: "\n")
        }
        return content
    }

    /// Strip animated bits that change every frame even when Claude is idle on
    /// the spinner: braille spinner glyphs, the "(Ns · esc to interrupt)"
    /// counter, and stray ANSI escape sequences.
    private func normalizeForHash(_ text: String) -> String {
        var out = text

        // ANSI CSI sequences (e.g. cursor moves, color resets).
        out = out.replacingOccurrences(
            of: "\u{001B}\\[[0-9;?]*[ -/]*[@-~]",
            with: "",
            options: .regularExpression
        )

        // Braille spinner frames used by Claude Code and most TUI tools.
        out = out.replacingOccurrences(
            of: "[\u{2800}-\u{28FF}]",
            with: "",
            options: .regularExpression
        )

        // Other common spinner glyphs.
        out = out.replacingOccurrences(
            of: "[◐◓◑◒◴◷◶◵⣾⣽⣻⢿⡿⣟⣯⣷]",
            with: "",
            options: .regularExpression
        )

        // The elapsed-seconds counter Claude prints next to the spinner, e.g.
        // "(12s · esc to interrupt)" or "(1m 4s · esc to interrupt)".
        out = out.replacingOccurrences(
            of: "\\((?:\\d+m\\s*)?\\d+s[^)]*\\)",
            with: "",
            options: .regularExpression
        )

        // "esc to interrupt" can also appear bare.
        out = out.replacingOccurrences(of: "esc to interrupt", with: "")

        // Token counters like "1.2k tokens" sometimes tick during streaming —
        // collapse digit runs so that only structural changes matter.
        out = out.replacingOccurrences(
            of: "\\d+",
            with: "#",
            options: .regularExpression
        )

        return out
    }

    // MARK: - AX text extraction

    /// Get terminal content for the specific window we care about.
    /// Critically: when one terminal app hosts multiple windows (the common
    /// case with iTerm2), `kAXWindowsAttribute` returns ALL of them. We must
    /// pick the one whose on-screen frame matches `window.frame`, otherwise
    /// the two traffic lights end up reading the same text.
    internal func getTerminalContent(for window: ClaudeWindow) -> String? {
        let appRef = AXUIElementCreateApplication(window.processID)

        var windowsRef: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(appRef, kAXWindowsAttribute as CFString, &windowsRef)
        guard result == .success, let windowList = windowsRef as? [AXUIElement] else {
            return nil
        }

        // Try to match by frame first.
        if let matched = matchAXWindow(in: windowList, to: window.frame) {
            return extractTextFromElement(matched)
        }

        // Fallback: only one window — must be it.
        if windowList.count == 1 {
            return extractTextFromElement(windowList[0])
        }

        // Last-resort fallback: the focused window.
        var focused: CFTypeRef?
        if AXUIElementCopyAttributeValue(appRef, kAXFocusedWindowAttribute as CFString, &focused) == .success,
           let el = focused, CFGetTypeID(el) == AXUIElementGetTypeID() {
            return extractTextFromElement(el as! AXUIElement)
        }

        return nil
    }

    /// Pick the AX window whose position+size best matches the CGWindow frame.
    private func matchAXWindow(in windows: [AXUIElement], to target: CGRect) -> AXUIElement? {
        var best: (AXUIElement, CGFloat)? = nil
        for w in windows {
            guard let frame = axFrame(of: w) else { continue }
            let dx = frame.origin.x - target.origin.x
            let dy = frame.origin.y - target.origin.y
            let dw = frame.size.width - target.size.width
            let dh = frame.size.height - target.size.height
            let dist = dx * dx + dy * dy + dw * dw + dh * dh
            if best == nil || dist < best!.1 {
                best = (w, dist)
            }
        }
        // Require a reasonably tight match (within ~50px on each axis combined).
        if let (w, d) = best, d < 10000 {
            return w
        }
        return best?.0
    }

    private func axFrame(of element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let pos = posRef, let sz = sizeRef else { return nil }

        var point = CGPoint.zero
        var size = CGSize.zero
        // swiftlint:disable force_cast
        AXValueGetValue(pos as! AXValue, .cgPoint, &point)
        AXValueGetValue(sz as! AXValue, .cgSize, &size)
        // swiftlint:enable force_cast
        return CGRect(origin: point, size: size)
    }

    /// Recursively extract text from AXUIElement
    private func extractTextFromElement(_ element: AXUIElement) -> String? {
        var value: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value)
        if let text = value as? String, text.count > 50 {
            return text
        }

        var children: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &children)
        guard let childList = children as? [AXUIElement] else { return nil }

        for child in childList {
            var role: CFTypeRef?
            AXUIElementCopyAttributeValue(child, kAXRoleAttribute as CFString, &role)
            if let r = role as? String,
               r == "AXTextArea" || r == "AXStaticText" || r == "AXWebArea" {
                var childValue: CFTypeRef?
                AXUIElementCopyAttributeValue(child, kAXValueAttribute as CFString, &childValue)
                if let text = childValue as? String, text.count > 50 {
                    return text
                }
            }
            if let text = extractTextFromElement(child) {
                return text
            }
        }
        return nil
    }
}
