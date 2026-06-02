# Dynamic Island 实现计划

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 将红绿灯指示器改造为灵动岛风格，根据状态动态变化尺寸，展开时显示状态文字和会话信息。

**Architecture:** 保持现有架构（WindowDetector → ProcessMonitor → Manager → Panel），重命名类并扩展视图支持紧凑/展开两种形态。会话信息从终端输出解析 token 统计。

**Tech Stack:** Swift 5.9, SwiftUI, AppKit, Accessibility API

---

## 文件结构

| 文件 | 操作 | 职责 |
|------|------|------|
| `ProcessMonitor.swift` | 修改 | 新增 SessionInfo 解析逻辑 |
| `DynamicIslandPanel.swift` | 重命名+修改 | 动态尺寸面板，支持紧凑/展开 |
| `DynamicIslandManager.swift` | 重命名+修改 | 传递 SessionInfo 到面板 |
| `AppDelegate.swift` | 修改 | 更新类名引用 |
| `TrafficLightPanel.swift` | 删除 | 合并到 DynamicIslandPanel |
| `TrafficLightManager.swift` | 删除 | 合并到 DynamicIslandManager |

---

### Task 1: 扩展数据模型 - 添加 SessionInfo

**Files:**
- Modify: `TrafficLight/Sources/TrafficLight/ProcessMonitor.swift`

- [ ] **Step 1: 添加 SessionInfo 结构体和 IslandStatus 枚举**

在 `ProcessMonitor.swift` 文件顶部，`TrafficLightState` 枚举之后添加：

```swift
/// Session information extracted from terminal output
struct SessionInfo {
    var round: Int?           // Current conversation round
    var tokensUsed: Int?      // Tokens used (in thousands)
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

    init(status: IslandStatus, sessionInfo: SessionInfo? = nil) {
        self.status = status
        self.sessionInfo = sessionInfo
    }

    init(from state: TrafficLightState, sessionInfo: SessionInfo? = nil) {
        self.status = IslandStatus(from: state)
        self.sessionInfo = sessionInfo
    }
}
```

- [ ] **Step 2: 添加会话信息解析方法**

在 `ProcessMonitor` 类中添加以下方法：

```swift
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

    // Match round number: "[1]", "Round 2", "turn 3"
    let roundPatterns = [
        #"\[(\d+)\]"#,
        #"[Rr]ound\s*(\d+)"#,
        #"[Tt]urn\s*(\d+)"#
    ]

    for pattern in roundPatterns {
        if let match = text.range(of: pattern, options: .regularExpression) {
            let matched = String(text[match])
            if let numRange = matched.range(of: #"\d+"#, options: .regularExpression) {
                if let num = Int(String(matched[numRange])) {
                    info.round = num
                    break
                }
            }
        }
    }

    // Return info only if we found something useful
    return (info.tokensUsed != nil || info.round != nil) ? info : nil
}
```

- [ ] **Step 3: 修改 getState 方法返回 IslandState**

在 `ProcessMonitor` 类中添加新方法：

```swift
/// Get the full island state including session info
func getIslandState(for window: ClaudeWindow) -> IslandState {
    let basicState = getState(for: window)

    // Try to get session info from terminal content
    guard let rawContent = getTerminalContent(for: window) else {
        return IslandState(from: basicState)
    }

    let sessionInfo = parseSessionInfo(from: rawContent)
    return IslandState(from: basicState, sessionInfo: sessionInfo)
}
```

需要将 `getTerminalContent` 方法的访问级别改为 `internal` 以便测试：

```swift
/// Get terminal content for the specific window we care about.
internal func getTerminalContent(for window: ClaudeWindow) -> String? {
```

- [ ] **Step 4: 提交数据模型更改**

```bash
git add TrafficLight/Sources/TrafficLight/ProcessMonitor.swift
git commit -m "feat: add SessionInfo and IslandState for dynamic island"
```

---

### Task 2: 创建 DynamicIslandPanel 和 DynamicIslandView

**Files:**
- Create: `TrafficLight/Sources/TrafficLight/DynamicIslandPanel.swift`

- [ ] **Step 1: 创建 DynamicIslandPanel.swift 文件**

创建新文件 `TrafficLight/Sources/TrafficLight/DynamicIslandPanel.swift`：

```swift
import AppKit
import SwiftUI
import os.log

private let logger = Logger(subsystem: "com.dynamicisland.app", category: "panel")

/// Floating panel that displays a dynamic island for a Claude window
class DynamicIslandPanel: NSPanel {
    private let claudeWindow: ClaudeWindow
    private var hostingView: NSHostingView<DynamicIslandView>?
    private var currentState: IslandState = IslandState(status: .idle)

    // Size constants
    private let compactSize = NSSize(width: 28, height: 28)
    private let expandedSize = NSSize(width: 140, height: 44)

    init(claudeWindow: ClaudeWindow) {
        self.claudeWindow = claudeWindow

        super.init(
            contentRect: NSRect(origin: .zero, size: compactSize),
            styleMask: [.borderless, .nonactivatingPanel, .hudWindow],
            backing: .buffered,
            defer: false
        )

        self.level = .floating
        self.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        self.isOpaque = false
        self.backgroundColor = .clear
        self.hasShadow = true
        self.ignoresMouseEvents = false
        self.hidesOnDeactivate = false

        setupView()
    }

    private func setupView() {
        let view = DynamicIslandView(state: currentState)
        hostingView = NSHostingView(rootView: view)
        contentView = hostingView
    }

    func show() {
        makeKeyAndOrderFront(nil)
    }

    func updatePosition(near terminalFrame: CGRect) {
        // Position at top-left corner of terminal window (with small offset)
        let x = terminalFrame.origin.x + 8

        // Convert from CGDisplay coordinates to AppKit coordinates
        let screenFrame = NSScreen.main?.frame ?? NSRect.zero
        // CGDisplay Y is from top-left, AppKit Y is from bottom-left
        let terminalTopInCG = terminalFrame.origin.y + terminalFrame.height
        let appKitY = screenFrame.height - terminalTopInCG - 8

        setFrameOrigin(NSPoint(x: x, y: appKitY))
    }

    /// Push a new state in from the manager.
    func apply(state: IslandState) {
        guard state.status != currentState.status ||
              state.sessionInfo?.tokensUsed != currentState.sessionInfo?.tokensUsed ||
              state.sessionInfo?.round != currentState.sessionInfo?.round else { return }

        let previousStatus = currentState.status
        currentState = state

        // Animate size change if status changed
        if previousStatus != state.status {
            animateSizeChange(toExpanded: state.status != .idle)
        }

        updateView()
    }

    private func animateSizeChange(toExpanded: Bool) {
        let targetSize = toExpanded ? expandedSize : compactSize
        let currentFrame = self.frame
        let newFrame = NSRect(
            origin: currentFrame.origin,
            size: targetSize
        )

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.25
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            self.animator().setFrame(newFrame, display: true)
        }
    }

    private func updateView() {
        let view = DynamicIslandView(state: currentState)
        hostingView?.rootView = view
    }

    private func focusTerminal() {
        let appRef = AXUIElementCreateApplication(claudeWindow.processID)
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
                let dx = pt.x - claudeWindow.frame.origin.x
                let dy = pt.y - claudeWindow.frame.origin.y
                let dw = sz.width - claudeWindow.frame.width
                let dh = sz.height - claudeWindow.frame.height
                let dist = dx * dx + dy * dy + dw * dw + dh * dh
                if best == nil || dist < best!.1 { best = (w, dist) }
            }
            if let (target, _) = best {
                AXUIElementPerformAction(target, kAXRaiseAction as CFString)
                AXUIElementSetAttributeValue(target, kAXMainAttribute as CFString, kCFBooleanTrue)
                AXUIElementSetAttributeValue(target, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            }
        }
        NSRunningApplication(processIdentifier: claudeWindow.processID)?
            .activate(options: [.activateIgnoringOtherApps])
    }

    // Click handling
    private var mouseDownLocation: NSPoint = .zero
    private var didDrag: Bool = false
    private let dragThreshold: CGFloat = 4.0

    override func mouseDown(with event: NSEvent) {
        mouseDownLocation = event.locationInWindow
        didDrag = false
    }

    override func mouseDragged(with event: NSEvent) {
        let p = event.locationInWindow
        let dx = p.x - mouseDownLocation.x
        let dy = p.y - mouseDownLocation.y
        if !didDrag && (dx * dx + dy * dy) >= dragThreshold * dragThreshold {
            didDrag = true
            performDrag(with: event)
        }
    }

    override func mouseUp(with event: NSEvent) {
        if didDrag { return }
        focusTerminal()
    }
}

// MARK: - Dynamic Island View
struct DynamicIslandView: View {
    let state: IslandState

    var body: some View {
        ZStack {
            if state.status == .idle {
                CompactIslandView()
            } else {
                ExpandedIslandView(state: state)
            }
        }
        .allowsHitTesting(false)
    }
}

// MARK: - Compact View (single dot)
struct CompactIslandView: View {
    var body: some View {
        ZStack {
            // Outer glow
            Circle()
                .fill(Color.green.opacity(0.3))
                .frame(width: 24, height: 24)
                .blur(radius: 4)

            // Main dot
            Circle()
                .fill(
                    RadialGradient(
                        colors: [
                            Color(red: 0.4, green: 1.0, blue: 0.5),
                            Color(red: 0.2, green: 0.78, blue: 0.35),
                            Color(red: 0.1, green: 0.5, blue: 0.2)
                        ],
                        center: .center,
                        startRadius: 0,
                        endRadius: 10
                    )
                )
                .frame(width: 12, height: 12)

            // Highlight
            Circle()
                .fill(Color.white.opacity(0.5))
                .frame(width: 4, height: 4)
                .offset(x: -2, y: -2)
        }
        .frame(width: 28, height: 28)
    }
}

// MARK: - Expanded View (capsule with info)
struct ExpandedIslandView: View {
    let state: IslandState

    @State private var glowAnimation = false

    var body: some View {
        ZStack {
            // Background capsule
            Capsule()
                .fill(Color.black)
                .frame(width: 136, height: 40)

            // Inner content
            HStack(spacing: 10) {
                // Status dot with glow
                ZStack {
                    if state.status != .idle {
                        Circle()
                            .fill(statusColor.opacity(0.5))
                            .frame(width: 20, height: 20)
                            .blur(radius: glowAnimation ? 6 : 3)
                            .animation(
                                .easeInOut(duration: 0.8)
                                .repeatForever(autoreverses: true),
                                value: glowAnimation
                            )
                    }

                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [
                                    statusColorBright,
                                    statusColor,
                                    statusColorDark
                                ],
                                center: .center,
                                startRadius: 0,
                                endRadius: 6
                            )
                        )
                        .frame(width: 12, height: 12)
                }

                // Text content
                VStack(alignment: .leading, spacing: 2) {
                    Text(statusText)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(.white)

                    if let info = state.sessionInfo {
                        Text(sessionInfoText(info))
                            .font(.system(size: 9))
                            .foregroundColor(Color(white: 0.6))
                    }
                }

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
        }
        .frame(width: 140, height: 44)
        .onAppear {
            glowAnimation = true
        }
        .onChange(of: state.status) { _ in
            glowAnimation = true
        }
    }

    private var statusColor: Color {
        switch state.status {
        case .idle: return Color(red: 0.2, green: 0.78, blue: 0.35)
        case .thinking: return Color(red: 1.0, green: 0.23, blue: 0.19)
        case .waiting: return Color(red: 1.0, green: 0.8, blue: 0.0)
        }
    }

    private var statusColorBright: Color {
        switch state.status {
        case .idle: return Color(red: 0.4, green: 1.0, blue: 0.5)
        case .thinking: return Color(red: 1.0, green: 0.4, blue: 0.4)
        case .waiting: return Color(red: 1.0, green: 0.95, blue: 0.5)
        }
    }

    private var statusColorDark: Color {
        switch state.status {
        case .idle: return Color(red: 0.1, green: 0.5, blue: 0.2)
        case .thinking: return Color(red: 0.6, green: 0.1, blue: 0.1)
        case .waiting: return Color(red: 0.7, green: 0.6, blue: 0.1)
        }
    }

    private var statusText: String {
        switch state.status {
        case .idle: return "空闲"
        case .thinking: return "思考中"
        case .waiting: return "等待选择"
        }
    }

    private func sessionInfoText(_ info: SessionInfo) -> String {
        var parts: [String] = []
        if let round = info.round {
            parts.append("第 \(round) 轮")
        }
        if let tokens = info.tokensUsed {
            if tokens >= 1000 {
                let k = Double(tokens) / 1000.0
                parts.append(String(format: "%.1fk tokens", k))
            } else {
                parts.append("\(tokens) tokens")
            }
        }
        return parts.joined(separator: " · ")
    }
}
```

- [ ] **Step 2: 提交新文件**

```bash
git add TrafficLight/Sources/TrafficLight/DynamicIslandPanel.swift
git commit -m "feat: add DynamicIslandPanel with compact/expanded states"
```

---

### Task 3: 创建 DynamicIslandManager

**Files:**
- Create: `TrafficLight/Sources/TrafficLight/DynamicIslandManager.swift`

- [ ] **Step 1: 创建 DynamicIslandManager.swift**

创建新文件 `TrafficLight/Sources/TrafficLight/DynamicIslandManager.swift`：

```swift
import Foundation
import AppKit
import os.log

private let logger = Logger(subsystem: "com.dynamicisland.app", category: "manager")

/// Manages dynamic island windows for each Claude terminal.
class DynamicIslandManager {
    private let windowDetector: WindowDetector
    private let processMonitor: ProcessMonitor
    private var islandWindows: [ClaudeWindow: DynamicIslandPanel] = [:]
    private var timer: Timer?

    private let workQueue = DispatchQueue(label: "com.dynamicisland.work", qos: .utility)
    private var tickInFlight = false

    init(windowDetector: WindowDetector, processMonitor: ProcessMonitor) {
        self.windowDetector = windowDetector
        self.processMonitor = processMonitor
    }

    func startMonitoring() {
        logger.info("startMonitoring called")
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.scheduleTick()
        }
        RunLoop.current.add(timer!, forMode: .common)
    }

    func stopMonitoring() {
        timer?.invalidate()
        timer = nil
    }

    private func scheduleTick() {
        if tickInFlight { return }
        tickInFlight = true
        workQueue.async { [weak self] in
            self?.tick()
            self?.tickInFlight = false
        }
    }

    private func tick() {
        let currentWindows = windowDetector.detectClaudeWindows()

        var states: [ClaudeWindow: IslandState] = [:]
        for w in currentWindows {
            states[w] = processMonitor.getIslandState(for: w)
        }
        processMonitor.prune(activeWindows: currentWindows)

        DispatchQueue.main.async { [weak self] in
            self?.applyToUI(currentWindows: currentWindows, states: states)
        }
    }

    private func applyToUI(currentWindows: [ClaudeWindow], states: [ClaudeWindow: IslandState]) {
        let currentSet = Set(currentWindows)

        // Drop panels for windows that disappeared
        for (window, panel) in islandWindows where !currentSet.contains(window) {
            panel.close()
            islandWindows.removeValue(forKey: window)
        }

        // Spin up panels for new windows
        for window in currentWindows where islandWindows[window] == nil {
            let panel = DynamicIslandPanel(claudeWindow: window)
            islandWindows[window] = panel
            panel.show()
        }

        // Update each panel
        for window in currentWindows {
            guard let panel = islandWindows[window] else { continue }
            panel.updatePosition(near: window.frame)
            if let state = states[window] {
                panel.apply(state: state)
            }
        }
    }
}
```

- [ ] **Step 2: 提交 Manager 文件**

```bash
git add TrafficLight/Sources/TrafficLight/DynamicIslandManager.swift
git commit -m "feat: add DynamicIslandManager"
```

---

### Task 4: 更新 AppDelegate

**Files:**
- Modify: `TrafficLight/Sources/TrafficLight/AppDelegate.swift`

- [ ] **Step 1: 更新 AppDelegate 使用新的类**

将 `AppDelegate.swift` 内容替换为：

```swift
import AppKit
import SwiftUI
import os.log

private let logger = Logger(subsystem: "com.dynamicisland.app", category: "main")

// MARK: - App Delegate
class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private var windowDetector: WindowDetector!
    private var islandManager: DynamicIslandManager!
    private var processMonitor: ProcessMonitor!

    func applicationDidFinishLaunching(_ notification: Notification) {
        logger.info("Application did finish launching")

        // Request Accessibility permission
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        let trusted = AXIsProcessTrustedWithOptions(options)
        logger.info("Accessibility permission: \(trusted ? "YES" : "NO")")

        // Setup status bar first
        setupStatusBar()

        // Hide from Dock - show only in menu bar
        NSApp.setActivationPolicy(.accessory)

        // Initialize components
        processMonitor = ProcessMonitor()
        windowDetector = WindowDetector()
        islandManager = DynamicIslandManager(
            windowDetector: windowDetector,
            processMonitor: processMonitor
        )

        // Start monitoring
        islandManager.startMonitoring()

        // Activate the app
        NSApp.activate(ignoringOtherApps: true)
    }

    private func setupStatusBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        if let button = statusItem?.button {
            button.image = NSImage(systemSymbolName: "rectangle.topthird.inset.filled", accessibilityDescription: "Dynamic Island")
            button.image?.isTemplate = true
        }

        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "退出", action: #selector(quitApp), keyEquivalent: "q"))
        statusItem?.menu = menu
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}
```

- [ ] **Step 2: 提交 AppDelegate 更改**

```bash
git add TrafficLight/Sources/TrafficLight/AppDelegate.swift
git commit -m "feat: update AppDelegate to use DynamicIslandManager"
```

---

### Task 5: 删除旧文件并构建测试

**Files:**
- Delete: `TrafficLight/Sources/TrafficLight/TrafficLightPanel.swift`
- Delete: `TrafficLight/Sources/TrafficLight/TrafficLightManager.swift`

- [ ] **Step 1: 删除旧文件**

```bash
rm TrafficLight/Sources/TrafficLight/TrafficLightPanel.swift
rm TrafficLight/Sources/TrafficLight/TrafficLightManager.swift
```

- [ ] **Step 2: 构建项目验证编译**

```bash
cd TrafficLight && swift build -c release
```

Expected: Build succeeds with no errors

- [ ] **Step 3: 提交删除旧文件**

```bash
git add -A
git commit -m "refactor: remove old TrafficLight files, replaced by DynamicIsland"
```

---

### Task 6: 更新调试日志

**Files:**
- Modify: `TrafficLight/Sources/TrafficLight/ProcessMonitor.swift`

- [ ] **Step 1: 更新日志子系统名称**

将 `ProcessMonitor.swift` 顶部的 logger 改为：

```swift
private let logger = Logger(subsystem: "com.dynamicisland.app", category: "monitor")
```

更新 `logToFile` 函数中的日志路径：

```swift
private func logToFile(_ message: String) {
    let logPath = "/tmp/dynamic_island_debug.log"
    // ... rest of function unchanged
}
```

- [ ] **Step 2: 提交日志更新**

```bash
git add TrafficLight/Sources/TrafficLight/ProcessMonitor.swift
git commit -m "chore: update log paths for dynamic island"
```

---

### Task 7: 更新应用包并测试

**Files:**
- Modify: `TrafficLight.app/Contents/MacOS/TrafficLight` (binary)

- [ ] **Step 1: 复制新二进制到应用包**

```bash
cp TrafficLight/.build/release/TrafficLight TrafficLight.app/Contents/MacOS/TrafficLight
codesign --force --deep --sign - TrafficLight.app
```

- [ ] **Step 2: 手动测试应用**

运行应用并验证：
1. 空闲时显示紧凑绿色圆点
2. Claude 思考时展开显示红色胶囊 + "思考中"
3. 等待选择时显示黄色胶囊 + "等待选择"
4. 点击能聚焦终端窗口
5. 拖动能移动灵动岛

- [ ] **Step 3: 最终提交**

```bash
git add -A
git commit -m "feat: complete Dynamic Island implementation"
```

---

## 验收标准

- [ ] 空闲状态：紧凑绿色圆点（约 28x28 px）
- [ ] 忙碌状态：展开红色胶囊 + "思考中" + 会话信息
- [ ] 等待状态：展开黄色胶囊 + "等待选择" + 会话信息
- [ ] 尺寸变化有平滑动画（约 250ms）
- [ ] 点击聚焦终端窗口正常
- [ ] 拖动移动位置正常
- [ ] 编译无错误无警告
