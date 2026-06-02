import AppKit
import SwiftUI
import os.log

private let logger = Logger(subsystem: "com.dynamicisland.app", category: "panel")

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

/// Floating panel that displays a dynamic island for multiple Claude windows
class DynamicIslandPanel: NSPanel {
    private var claudeWindows: [ClaudeWindow] = []
    private var windowStates: [ClaudeWindow: IslandState] = [:]
    private var hostingView: NSHostingView<DynamicIslandRootView>?
    private var isExpanded = false

    // Size constants
    private let compactSize = NSSize(width: 50, height: 26)
    private let expandedSize = NSSize(width: 180, height: 200)  // Will adjust based on window count

    // Save the top position to keep it fixed during expand/collapse
    private var savedTopY: CGFloat?
    private var eventMonitor: Any?

    init(claudeWindows: [ClaudeWindow]) {
        self.claudeWindows = claudeWindows

        super.init(
            contentRect: NSRect(origin: .zero, size: compactSize),
            styleMask: [.borderless, .nonactivatingPanel, .hudWindow],
            backing: .buffered,
            defer: false
        )

        self.level = .screenSaver
        self.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .fullScreenPrimary]
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = false
        self.ignoresMouseEvents = false
        self.hidesOnDeactivate = false

        setupView()
        setupEventMonitor()
    }

    deinit {
        if let monitor = eventMonitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    private func setupEventMonitor() {
        // Monitor global mouse events to detect clicks outside the island
        eventMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self = self, self.isExpanded else { return }

            // Get click location in screen coordinates
            let clickLocation = event.locationInWindow

            // Check if click is outside the island frame
            if !self.frame.contains(clickLocation) {
                self.collapse()
            }
        }
    }

    private func collapse() {
        guard isExpanded else { return }
        isExpanded = false
        animateSizeChange()
        updateView()
    }

    private func setupView() {
        let view = DynamicIslandRootView(
            windows: claudeWindows,
            states: windowStates,
            isExpanded: isExpanded,
            onToggle: { [weak self] in self?.toggleExpanded() },
            onSelectWindow: { [weak self] window in self?.focusWindow(window) }
        )
        hostingView = NSHostingView(rootView: view)
        contentView = hostingView
    }

    func show() {
        logToFile("show() called")
        makeKeyAndOrderFront(nil)
        updatePosition()
    }

    func update(windows: [ClaudeWindow], states: [ClaudeWindow: IslandState]) {
        self.claudeWindows = windows
        self.windowStates = states
        updateView()
    }

    private func toggleExpanded() {
        isExpanded.toggle()
        animateSizeChange()
        updateView()
    }

    private func updatePosition() {
        // Try to load saved position first
        if let savedPosition = loadSavedPosition() {
            setFrameOrigin(savedPosition)
            savedTopY = savedPosition.y + frame.height
            return
        }

        let screen = NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.main
        guard let targetScreen = screen else { return }
        let screenFrame = targetScreen.frame
        let safeArea = targetScreen.safeAreaInsets

        let islandWidth = frame.width
        let islandHeight = frame.height

        let x: CGFloat
        let y: CGFloat
        if safeArea.top > 0 {
            let notchLeftEdge = screenFrame.origin.x + (screenFrame.size.width / 2) - 100
            x = notchLeftEdge - islandWidth - 20
            y = screenFrame.origin.y + screenFrame.size.height - islandHeight - 2
        } else {
            x = screenFrame.origin.x + (screenFrame.size.width - islandWidth) / 2
            y = screenFrame.origin.y + screenFrame.size.height - islandHeight - 6
        }

        setFrameOrigin(NSPoint(x: x, y: y))
        savedTopY = y + islandHeight
    }

    private func animateSizeChange() {
        let itemCount = claudeWindows.count
        // Header: ~32pt, each item: ~36pt (padding + content), list padding: ~8pt
        let expandedHeight = CGFloat(itemCount * 36 + 40)
        let targetSize = isExpanded ? NSSize(width: 170, height: expandedHeight) : compactSize

        // Save top position on first expand
        if savedTopY == nil {
            savedTopY = frame.origin.y + frame.height
        }

        // Use saved top position to calculate new y
        let topY = savedTopY ?? (frame.origin.y + frame.height)
        let newY = topY - targetSize.height

        let newFrame = NSRect(origin: NSPoint(x: frame.origin.x, y: newY), size: targetSize)
        setFrame(newFrame, display: true, animate: false)
    }

    private func updateView() {
        let view = DynamicIslandRootView(
            windows: claudeWindows,
            states: windowStates,
            isExpanded: isExpanded,
            onToggle: { [weak self] in self?.toggleExpanded() },
            onSelectWindow: { [weak self] window in self?.focusWindow(window) }
        )
        hostingView?.rootView = view
    }

    private func focusWindow(_ window: ClaudeWindow) {
        // For minimized/hidden windows, try to activate the specific tab via AppleScript
        if window.isMinimized {
            // Try terminal-specific activation
            let lowerName = window.appName.lowercased()
            if lowerName.contains("ghostty") {
                // Ghostty: just activate the app
                if let app = NSRunningApplication(processIdentifier: window.processID) {
                    app.activate(options: [.activateIgnoringOtherApps])
                }
            } else if lowerName.contains("terminal") {
                // Terminal.app: try to activate specific tab via tty
                if let claudeTty = getClaudeTty(for: window.claudePID) {
                    activateTerminalTab(tty: claudeTty)
                } else if let app = NSRunningApplication(processIdentifier: window.processID) {
                    app.activate(options: [.activateIgnoringOtherApps])
                }
            } else if let app = NSRunningApplication(processIdentifier: window.processID) {
                app.activate(options: [.activateIgnoringOtherApps])
            }
            isExpanded = false
            animateSizeChange()
            updateView()
            return
        }

        let appRef = AXUIElementCreateApplication(window.processID)
        var windowsRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appRef, kAXWindowsAttribute as CFString, &windowsRef) == .success,
           let windows = windowsRef as? [AXUIElement] {
            var best: (AXUIElement, CGFloat)? = nil
            for w in windows {
                var posRef: CFTypeRef?
                var sizeRef: CFTypeRef?
                guard AXUIElementCopyAttributeValue(w, kAXPositionAttribute as CFString, &posRef) == .success,
                      AXUIElementCopyAttributeValue(w, kAXSizeAttribute as CFString, &sizeRef) == .success,
                      let p = posRef, let s = sizeRef else { continue }
                var pt = CGPoint.zero, sz = CGSize.zero
                AXValueGetValue(p as! AXValue, .cgPoint, &pt)
                AXValueGetValue(s as! AXValue, .cgSize, &sz)
                let dx = pt.x - window.frame.origin.x
                let dy = pt.y - window.frame.origin.y
                let dw = sz.width - window.frame.width
                let dh = sz.height - window.frame.height
                let dist = dx * dx + dy * dy + dw * dw + dh * dh
                if best == nil || dist < best!.1 { best = (w, dist) }
            }
            if let (target, _) = best {
                AXUIElementPerformAction(target, kAXRaiseAction as CFString)
                AXUIElementSetAttributeValue(target, kAXMainAttribute as CFString, kCFBooleanTrue)
                AXUIElementSetAttributeValue(target, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            }
        }
        NSRunningApplication(processIdentifier: window.processID)?
            .activate(options: [.activateIgnoringOtherApps])

        // Collapse after selecting
        isExpanded = false
        animateSizeChange()
        updateView()
    }

    /// Get tty for a Claude PID
    private func getClaudeTty(for claudePID: pid_t) -> String? {
        let task = Process()
        task.launchPath = "/bin/ps"
        task.arguments = ["-o", "pid=,tty=", "-p", "\(claudePID)"]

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
                if parts.count >= 2, parts[1].contains("ttys") {
                    return parts[1]
                }
            }
        } catch {
            // Ignore
        }
        return nil
    }

    /// Activate Terminal.app tab with specific tty
    private func activateTerminalTab(tty: String) {
        let script = """
        tell application "Terminal"
            activate
            set targetTty to "\(tty)"
            set windowCount to count of windows
            repeat with w from 1 to windowCount
                try
                    set tabCount to count of tabs of window w
                    repeat with t from 1 to tabCount
                        if tty of tab t of window w contains targetTty then
                            set frontmost of window w to true
                            set selected of tab t of window w to true
                            return
                        end if
                    end repeat
                end try
            end repeat
        end tell
        """

        let task = Process()
        task.launchPath = "/usr/bin/osascript"
        task.arguments = ["-e", script]
        try? task.run()
        task.waitUntilExit()
    }

    // Drag handling
    private var initialMouseLocation: NSPoint = .zero
    private var initialWindowLocation: NSPoint = .zero
    private var isDragging = false
    private let dragThreshold: CGFloat = 3.0

    override func mouseDown(with event: NSEvent) {
        initialMouseLocation = NSEvent.mouseLocation
        initialWindowLocation = frame.origin
        isDragging = false
    }

    override func mouseDragged(with event: NSEvent) {
        let currentMouseLocation = NSEvent.mouseLocation
        let dx = currentMouseLocation.x - initialMouseLocation.x
        let dy = currentMouseLocation.y - initialMouseLocation.y

        // Check if we've moved past the drag threshold
        if !isDragging && (dx * dx + dy * dy) >= dragThreshold * dragThreshold {
            isDragging = true
        }

        if isDragging {
            // Calculate new window position
            let newOrigin = NSPoint(
                x: initialWindowLocation.x + dx,
                y: initialWindowLocation.y + dy
            )
            setFrameOrigin(newOrigin)
        }
    }

    override func mouseUp(with event: NSEvent) {
        if isDragging {
            // Update saved top position after drag
            savedTopY = frame.origin.y + frame.height
            // Save position for next launch
            savePosition()
            return
        }
        toggleExpanded()
    }

    private func savePosition() {
        let defaults = UserDefaults.standard
        defaults.set(frame.origin.x, forKey: "islandPositionX")
        defaults.set(frame.origin.y, forKey: "islandPositionY")
    }

    private func loadSavedPosition() -> NSPoint? {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: "islandPositionX") != nil &&
           defaults.object(forKey: "islandPositionY") != nil {
            let x = defaults.double(forKey: "islandPositionX")
            let y = defaults.double(forKey: "islandPositionY")
            return NSPoint(x: x, y: y)
        }
        return nil
    }
}

// MARK: - Root View
struct DynamicIslandRootView: View {
    let windows: [ClaudeWindow]
    let states: [ClaudeWindow: IslandState]
    let isExpanded: Bool
    let onToggle: () -> Void
    let onSelectWindow: (ClaudeWindow) -> Void

    var body: some View {
        if isExpanded {
            ExpandedListView(
                windows: windows,
                states: states,
                onSelectWindow: onSelectWindow
            )
        } else {
            CompactAggregatedView(windows: windows, states: states)
        }
    }
}

// MARK: - Compact View (aggregated status)
struct CompactAggregatedView: View {
    let windows: [ClaudeWindow]
    let states: [ClaudeWindow: IslandState]

    var body: some View {
        ZStack {
            Capsule()
                .fill(Color.black)
                .frame(width: 50, height: 26)

            // Show action hint or count
            HStack(spacing: 4) {
                Circle()
                    .fill(aggregatedColor)
                    .frame(width: 10, height: 10)

                // Show action hint if waiting, otherwise show count
                if let action = primaryWaitingAction {
                    Text(actionText(action))
                        .font(.system(size: 8, weight: .medium))
                        .foregroundColor(.white)
                } else if windowCount > 1 {
                    Text("\(windowCount)")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(.white)
                }
            }
        }
        .frame(width: 50, height: 26)
    }

    private var windowCount: Int {
        windows.count
    }

    private var primaryWaitingAction: WaitingAction? {
        // Find the first waiting window's action
        for window in windows {
            if let state = states[window], state.status == .waiting {
                return state.waitingAction
            }
        }
        return nil
    }

    private func actionText(_ action: WaitingAction) -> String {
        switch action {
        case .yesNo: return "Y/N"
        case .select: return "选择"
        case .input: return "输入"
        }
    }

    private var aggregatedStatus: IslandStatus {
        // Priority: waiting > thinking > idle
        var hasThinking = false
        for window in windows {
            if let state = states[window] {
                if state.status == .waiting { return .waiting }
                if state.status == .thinking { hasThinking = true }
            }
        }
        return hasThinking ? .thinking : .idle
    }

    private var aggregatedColor: Color {
        switch aggregatedStatus {
        case .idle: return Color(red: 0.2, green: 0.78, blue: 0.35)
        case .thinking: return Color(red: 1.0, green: 0.23, blue: 0.19)
        case .waiting: return Color(red: 1.0, green: 0.8, blue: 0.0)
        }
    }
}

// MARK: - Expanded List View
struct ExpandedListView: View {
    let windows: [ClaudeWindow]
    let states: [ClaudeWindow: IslandState]
    let onSelectWindow: (ClaudeWindow) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header
            HStack {
                Text("Claude 窗口")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.white)
                Spacer()
                Text("\(windows.count)")
                    .font(.system(size: 11))
                    .foregroundColor(Color(white: 0.6))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)

            Divider()
                .background(Color(white: 0.3))

            // Window list - no ScrollView, let it size naturally
            VStack(alignment: .leading, spacing: 2) {
                ForEach(windows, id: \.windowID) { window in
                    WindowItemView(
                        window: window,
                        state: states[window] ?? IslandState(status: .idle),
                        onSelect: { onSelectWindow(window) }
                    )
                }
            }
            .padding(.vertical, 4)
        }
        .background(Color.black)
        .cornerRadius(12)
    }
}

// MARK: - Window Item View
struct WindowItemView: View {
    let window: ClaudeWindow
    let state: IslandState
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 8) {
                // Status indicator
                Circle()
                    .fill(statusColor)
                    .frame(width: 8, height: 8)

                // Window title or status
                Text(statusLineText)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.white)
                    .lineLimit(1)

                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
        .background(Color(white: 0.15))
        .cornerRadius(4)
        .padding(.horizontal, 4)
    }

    private var statusLineText: String {
        var parts: [String] = [statusText]

        // Show action hint for waiting state
        if state.status == .waiting, let action = state.waitingAction {
            parts.append(actionText(action))
        }

        if let info = state.sessionInfo {
            if let round = info.round {
                parts.append("R\(round)")
            }
            if let tokens = info.tokensUsed {
                if tokens >= 1000 {
                    let k = Double(tokens) / 1000.0
                    parts.append(String(format: "%.1fk", k))
                } else {
                    parts.append("\(tokens)")
                }
            }
        }
        return parts.joined(separator: " · ")
    }

    private func actionText(_ action: WaitingAction) -> String {
        switch action {
        case .yesNo: return "Y/N"
        case .select: return "↑↓+Enter"
        case .input: return "输入"
        }
    }

    private var statusColor: Color {
        switch state.status {
        case .idle: return Color(red: 0.2, green: 0.78, blue: 0.35)
        case .thinking: return Color(red: 1.0, green: 0.23, blue: 0.19)
        case .waiting: return Color(red: 1.0, green: 0.8, blue: 0.0)
        }
    }

    private var statusText: String {
        switch state.status {
        case .idle: return "空闲"
        case .thinking: return "思考中"
        case .waiting: return "等待选择"
        }
    }
}
