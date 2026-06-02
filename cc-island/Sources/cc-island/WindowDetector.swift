import Foundation
import AppKit
import os.log

private let logger = Logger(subsystem: "com.dynamicisland.app", category: "detector")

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

/// Represents a terminal window running Claude Code
struct ClaudeWindow: Hashable {
    let windowID: CGWindowID
    let processID: pid_t       // Terminal app's pid
    let claudePID: pid_t        // Claude process's pid (for tty detection)
    let windowTitle: String
    let appName: String
    let frame: CGRect
    let isMinimized: Bool       // Whether this is a hidden/minimized session

    func hash(into hasher: inout Hasher) {
        hasher.combine(windowID)
        hasher.combine(processID)
        hasher.combine(claudePID)
    }

    static func == (lhs: ClaudeWindow, rhs: ClaudeWindow) -> Bool {
        lhs.windowID == rhs.windowID && lhs.processID == rhs.processID && lhs.claudePID == rhs.claudePID
    }
}

/// Snapshot of the process table: pid -> (ppid, comm).
private struct ProcSnapshot {
    var ppid: [pid_t: pid_t] = [:]
    var comm: [pid_t: String] = [:]
}

/// Detects terminal windows running Claude Code.
class WindowDetector {

    private let terminalNames: Set<String> = [
        "terminal", "iterm", "iterm2", "ghostty", "alacritty",
        "kitty", "warp", "hyper", "wezterm", "tabby"
    ]

    /// Find all terminal windows running Claude Code (including hidden tabs)
    func detectClaudeWindows() -> [ClaudeWindow] {
        // 1. Single-shot read of the process table.
        let snap = readProcessSnapshot()

        // 2. Find Claude processes by command name
        let claudePIDs = snap.comm.compactMap { (pid, comm) -> pid_t? in
            comm.lowercased() == "claude" ? pid : nil
        }
        logToFile("Found \(claudePIDs.count) Claude PIDs: \(claudePIDs)")
        guard !claudePIDs.isEmpty else { return [] }

        // 3. Get ttys for Claude processes
        let claudeTtys = getTtysForPIDs(claudePIDs)
        logToFile("Claude ttys: \(claudeTtys)")

        // 4. Walk up each Claude pid's ancestry to find terminal app
        var terminalPIDs = Set<pid_t>()
        for cpid in claudePIDs {
            var cur: pid_t = cpid
            for _ in 0..<10 {
                guard let parent = snap.ppid[cur], parent > 0 else { break }
                if let comm = snap.comm[parent], isTerminalComm(comm) {
                    terminalPIDs.insert(parent)
                    break
                }
                cur = parent
            }
        }
        logToFile("Terminal PIDs: \(terminalPIDs)")
        guard !terminalPIDs.isEmpty else { return [] }

        // 5. Get visible terminal windows
        guard let windowList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]] else { return [] }

        var claudeWindows: [ClaudeWindow] = []
        var matchedClaudePIDs = Set<pid_t>()
        var matchedTtys = Set<String>()  // Track which ttys have been matched

        // 6. Match visible windows by checking content for Claude indicators
        for info in windowList {
            guard let windowID = info[kCGWindowNumber as String] as? CGWindowID,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                  let bounds = info[kCGWindowBounds as String] as? [String: CGFloat],
                  let ownerName = info[kCGWindowOwnerName as String] as? String else { continue }

            let width = bounds["Width"] ?? 0
            let height = bounds["Height"] ?? 0
            guard width > 100 && height > 100 else { continue }

            guard terminalPIDs.contains(pid) else { continue }

            let title = info[kCGWindowName as String] as? String ?? ""
            let frame = CGRect(
                x: bounds["X"] ?? 0,
                y: bounds["Y"] ?? 0,
                width: width,
                height: height
            )

            // Check if this window contains Claude content
            if let content = getWindowContent(pid: pid, frame: frame) {
                let isClaude = isClaudeContent(content)
                logToFile("Window \(windowID) (\(ownerName)): content len=\(content.count), isClaude=\(isClaude)")

                if isClaude {
                    // Try to find matching Claude PID via tty
                    if let (claudePID, tty) = findClaudePIDForWindow(pid: pid, ownerName: ownerName, claudeTtys: claudeTtys, claudePIDs: claudePIDs, matchedTtys: matchedTtys) {
                        matchedClaudePIDs.insert(claudePID)
                        matchedTtys.insert(tty)

                        claudeWindows.append(ClaudeWindow(
                            windowID: windowID,
                            processID: pid,
                            claudePID: claudePID,
                            windowTitle: title,
                            appName: ownerName,
                            frame: frame,
                            isMinimized: false
                        ))
                    }
                }
            } else {
                logToFile("Window \(windowID) (\(ownerName)): no content")
            }
        }

        // 7. Add hidden/minimized Claude sessions (no visible window)
        for cpid in claudePIDs {
            if !matchedClaudePIDs.contains(cpid) {
                // Find parent terminal for this Claude
                var terminalPID: pid_t = cpid
                var cur: pid_t = cpid
                for _ in 0..<10 {
                    guard let parent = snap.ppid[cur], parent > 0 else { break }
                    if let comm = snap.comm[parent], isTerminalComm(comm) {
                        terminalPID = parent
                        break
                    }
                    cur = parent
                }

                logToFile("Adding hidden Claude PID \(cpid)")
                claudeWindows.append(ClaudeWindow(
                    windowID: 0,
                    processID: terminalPID,
                    claudePID: cpid,
                    windowTitle: "Claude (隐藏)",
                    appName: snap.comm[terminalPID] ?? "Terminal",
                    frame: .zero,
                    isMinimized: true
                ))
            }
        }

        logToFile("Total Claude windows: \(claudeWindows.count)")
        return claudeWindows
    }

    /// Check if terminal content indicates a Claude session
    private func isClaudeContent(_ content: String) -> Bool {
        let lowerContent = content.lowercased()

        // Claude Code specific patterns
        let claudeIndicators = [
            "esc to interrupt",
            "tokens:",
            "claude code",
            "● expanded",
            "● thinking",
            "○ trust this project",
            "what would you like",
            "how can i help",
        ]

        var matchCount = 0
        for indicator in claudeIndicators {
            if lowerContent.contains(indicator) {
                matchCount += 1
            }
        }

        // Check for box-drawing pattern (Claude's TUI)
        let hasBoxDrawing = content.contains("╭") && content.contains("╮") &&
                           content.contains("╯") && content.contains("╰")

        // Check for selection menu pattern
        let hasSelectionMenu = content.contains("❯") && content.contains("1.")

        return matchCount >= 1 || hasBoxDrawing || hasSelectionMenu
    }

    /// Get window content via AX API
    private func getWindowContent(pid: pid_t, frame: CGRect) -> String? {
        let appRef = AXUIElementCreateApplication(pid)

        var windowsRef: CFTypeRef?
        let axResult = AXUIElementCopyAttributeValue(appRef, kAXWindowsAttribute as CFString, &windowsRef)
        guard axResult == .success, let windowList = windowsRef as? [AXUIElement], !windowList.isEmpty else {
            logToFile("getWindowContent: AXWindows failed for pid \(pid), result=\(axResult.rawValue)")
            return nil
        }

        logToFile("getWindowContent: Found \(windowList.count) AX windows for pid \(pid)")

        // For terminals with single window, just use it
        if windowList.count == 1 {
            let content = extractTextFromElement(windowList[0])
            logToFile("getWindowContent: Single window, content len=\(content?.count ?? 0)")
            return content
        }

        // Try to find matching window by frame
        for (i, window) in windowList.enumerated() {
            if let axFrame = getAXFrame(of: window) {
                logToFile("getWindowContent: Window \(i) frame=\(axFrame), target=\(frame)")
                // Check if frames match (within tolerance)
                if abs(axFrame.origin.x - frame.origin.x) < 50 &&
                   abs(axFrame.origin.y - frame.origin.y) < 50 {
                    if let content = extractTextFromElement(window) {
                        logToFile("getWindowContent: Frame match, content len=\(content.count)")
                        return content
                    }
                }
            }
        }

        // Fallback: try all windows
        for (i, window) in windowList.enumerated() {
            if let content = extractTextFromElement(window) {
                logToFile("getWindowContent: Fallback window \(i), content len=\(content.count)")
                return content
            }
        }

        logToFile("getWindowContent: No content found")
        return nil
    }

    private func getAXFrame(of element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let pos = posRef, let sz = sizeRef else { return nil }

        var point = CGPoint.zero
        var size = CGSize.zero
        AXValueGetValue(pos as! AXValue, .cgPoint, &point)
        AXValueGetValue(sz as! AXValue, .cgSize, &size)
        return CGRect(origin: point, size: size)
    }

    private func extractTextFromElement(_ element: AXUIElement) -> String? {
        // Try direct value
        var value: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value)
        if let text = value as? String, text.count > 50 {
            return text
        }

        // Try children
        var children: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &children)
        guard let childList = children as? [AXUIElement] else { return nil }

        for child in childList {
            // Check role
            var role: CFTypeRef?
            AXUIElementCopyAttributeValue(child, kAXRoleAttribute as CFString, &role)
            if let r = role as? String {
                // Try to get value from text areas
                if r == "AXTextArea" || r == "AXStaticText" || r == "AXWebArea" {
                    var childValue: CFTypeRef?
                    AXUIElementCopyAttributeValue(child, kAXValueAttribute as CFString, &childValue)
                    if let text = childValue as? String, text.count > 50 {
                        return text
                    }
                }
            }

            // Recurse into children
            if let text = extractTextFromElement(child) {
                return text
            }
        }
        return nil
    }

    /// Find Claude PID for a window (best effort), returns (PID, tty) if found
    private func findClaudePIDForWindow(pid: pid_t, ownerName: String, claudeTtys: Set<String>, claudePIDs: [pid_t], matchedTtys: Set<String>) -> (pid_t, String)? {
        // Get ttys for this terminal
        let windowTtys = getWindowTtys(pid: pid, ownerName: ownerName)

        logToFile("findClaudePIDForWindow: terminal=\(ownerName), windowTtys=\(windowTtys), claudeTtys=\(claudeTtys), matchedTtys=\(matchedTtys)")

        // Find matching tty that hasn't been matched yet
        for tty in windowTtys {
            let normalizedTty = tty.hasPrefix("/dev/") ? tty : "/dev/\(tty)"
            if claudeTtys.contains(normalizedTty) && !matchedTtys.contains(normalizedTty) {
                if let matchedPID = getClaudePIDForTty(normalizedTty, claudePIDs: claudePIDs) {
                    logToFile("Matched tty \(normalizedTty) to Claude PID \(matchedPID)")
                    return (matchedPID, normalizedTty)
                }
            }
        }

        // No unmatched tty found
        logToFile("No unmatched tty found for window")
        return nil
    }

    /// Match a terminal window to a Claude process via tty
    private func matchWindowToClaude(pid: pid_t, ownerName: String, claudePIDs: [pid_t], claudeTtys: Set<String>) -> pid_t? {
        guard !claudePIDs.isEmpty else { return nil }
        guard !claudeTtys.isEmpty else { return nil }

        // Get ttys for this terminal's windows
        let windowTtys = getWindowTtys(pid: pid, ownerName: ownerName)

        // Find matching tty - each tty should match at most one Claude process
        for tty in windowTtys {
            let normalizedTty = tty.hasPrefix("/dev/") ? tty : "/dev/\(tty)"
            if claudeTtys.contains(normalizedTty) {
                // Find which Claude PID owns this tty
                if let matchedPID = getClaudePIDForTty(normalizedTty, claudePIDs: claudePIDs) {
                    return matchedPID
                }
            }
        }

        return nil
    }

    /// Get the Claude PID that owns a specific tty
    private func getClaudePIDForTty(_ tty: String, claudePIDs: [pid_t]) -> pid_t? {
        let task = Process()
        task.launchPath = "/bin/ps"
        task.arguments = ["-o", "pid=,tty="]

        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice

        do {
            try task.run()
            task.waitUntilExit()

            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            let output = String(data: data, encoding: .utf8) ?? ""

            for line in output.components(separatedBy: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                let parts = trimmed.components(separatedBy: .whitespaces).filter { !$0.isEmpty }
                guard parts.count >= 2,
                      let pid = pid_t(parts[0]) else { continue }

                let lineTty = parts[1]
                if lineTty.contains("ttys") {
                    let normalizedLineTty = "/dev/" + lineTty
                    if normalizedLineTty == tty && claudePIDs.contains(pid) {
                        return pid
                    }
                }
            }
        } catch {
            // Ignore
        }

        return nil
    }

    /// Get ttys for Claude processes using ps
    private func getTtysForPIDs(_ pids: [pid_t]) -> Set<String> {
        var ttys: Set<String> = []

        let task = Process()
        task.launchPath = "/bin/ps"
        task.arguments = ["-o", "pid=,tty="]

        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice

        do {
            try task.run()
            task.waitUntilExit()

            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            let output = String(data: data, encoding: .utf8) ?? ""

            var pidTtyMap: [pid_t: String] = [:]
            for line in output.components(separatedBy: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                let parts = trimmed.components(separatedBy: .whitespaces).filter { !$0.isEmpty }
                guard parts.count >= 2,
                      let pid = pid_t(parts[0]) else { continue }

                let tty = parts[1]
                if tty.contains("ttys") {
                    pidTtyMap[pid] = "/dev/" + tty
                }
            }

            for pid in pids {
                if let tty = pidTtyMap[pid] {
                    ttys.insert(tty)
                }
            }
        } catch {
            // Ignore errors
        }

        return ttys
    }

    /// Get ttys for terminal windows
    private func getWindowTtys(pid: pid_t, ownerName: String) -> [String] {
        let lowerName = ownerName.lowercased()

        if lowerName.contains("iterm") {
            return getItermTtys()
        } else if lowerName.contains("terminal") {
            return getTerminalAppTtys()
        } else {
            return getTerminalChildTtysViaPs(pid: pid)
        }
    }

    /// Get ttys from child processes using ps
    private func getTerminalChildTtysViaPs(pid: pid_t) -> [String] {
        let task = Process()
        task.launchPath = "/bin/ps"
        task.arguments = ["-Ao", "pid=,ppid=,tty="]

        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice

        var ttys: [String] = []
        do {
            try task.run()
            task.waitUntilExit()

            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            let output = String(data: data, encoding: .utf8) ?? ""

            var children: [pid_t: [pid_t]] = [:]
            for line in output.components(separatedBy: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                let parts = trimmed.components(separatedBy: .whitespaces).filter { !$0.isEmpty }
                guard parts.count >= 3,
                      let childPid = pid_t(parts[0]),
                      let parentPid = pid_t(parts[1]) else { continue }

                children[parentPid, default: []].append(childPid)
            }

            var toCheck = [pid]
            while !toCheck.isEmpty {
                let current = toCheck.removeFirst()
                if let childs = children[current] {
                    for child in childs {
                        toCheck.append(child)
                    }
                }

                for line in output.components(separatedBy: "\n") {
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    let parts = trimmed.components(separatedBy: .whitespaces).filter { !$0.isEmpty }
                    guard parts.count >= 3,
                          let linePid = pid_t(parts[0]),
                          linePid == current else { continue }

                    let tty = parts[2]
                    if tty.contains("ttys") && !ttys.contains(tty) {
                        ttys.append(tty)
                    }
                    break
                }
            }
        } catch {
            // Ignore
        }

        return ttys
    }

    /// Get ttys from iTerm2 via AppleScript
    private func getItermTtys() -> [String] {
        let script = """
        tell application "iTerm2"
            set result to ""
            set windowCount to count of windows
            repeat with w from 1 to windowCount
                try
                    set tabCount to count of tabs of window w
                    repeat with t from 1 to tabCount
                        set sessCount to count of sessions of tab t of window w
                        repeat with s from 1 to sessCount
                            set ttyPath to tty of session s of tab t of window w
                            if ttyPath is not missing value then
                                set result to result & ttyPath & "|"
                            end if
                        end repeat
                    end repeat
                end try
            end repeat
            return result
        end tell
        """

        if let output = runAppleScript(script) {
            return output.components(separatedBy: "|").filter { !$0.isEmpty }
        }
        return []
    }

    /// Get ttys from Terminal.app via AppleScript
    private func getTerminalAppTtys() -> [String] {
        let script = """
        tell application "Terminal"
            set result to ""
            set windowCount to count of windows
            repeat with w from 1 to windowCount
                try
                    set tabCount to count of tabs of window w
                    repeat with t from 1 to tabCount
                        set ttyPath to tty of tab t of window w
                        if ttyPath is not missing value then
                            set result to result & ttyPath & "|"
                        end if
                    end repeat
                end try
            end repeat
            return result
        end tell
        """

        if let output = runAppleScript(script) {
            return output.components(separatedBy: "|").filter { !$0.isEmpty }
        }
        return []
    }

    /// Run AppleScript and return string result
    private func runAppleScript(_ source: String) -> String? {
        let task = Process()
        task.launchPath = "/usr/bin/osascript"
        task.arguments = ["-e", source]

        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice

        do {
            try task.run()
            task.waitUntilExit()

            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            let output = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (output?.isEmpty ?? true) ? nil : output
        } catch {
            return nil
        }
    }

    // MARK: - Process snapshot

    private func readProcessSnapshot() -> ProcSnapshot {
        var snap = ProcSnapshot()

        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/ps")
        task.arguments = ["-Ao", "pid=,ppid=,comm="]

        let outPipe = Pipe()
        task.standardOutput = outPipe
        task.standardError = FileHandle(forWritingAtPath: "/dev/null")

        do {
            try task.run()
        } catch {
            return snap
        }

        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()

        guard let output = String(data: data, encoding: .utf8) else { return snap }

        for line in output.split(separator: "\n") {
            let trimmed = line.drop(while: { $0 == " " })
            let parts = trimmed.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard parts.count >= 3,
                  let pid = pid_t(parts[0]),
                  let ppid = pid_t(parts[1]) else { continue }

            let commPath = String(parts[2])
            let comm = (commPath as NSString).lastPathComponent
            snap.ppid[pid] = ppid
            snap.comm[pid] = comm
        }

        return snap
    }

    private func isTerminalComm(_ comm: String) -> Bool {
        let c = comm.lowercased()
        for name in terminalNames {
            if c.contains(name) { return true }
        }
        return false
    }
}
