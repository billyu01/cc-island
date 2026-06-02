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
        updatePosition()  // Position at screen top center
    }

    func updatePosition(near terminalFrame: CGRect) {
        // Ignore terminal frame - always position at screen top center
        updatePosition()
    }

    /// Position the island at the top center of the screen (like iPhone Dynamic Island)
    private func updatePosition() {
        guard let screen = NSScreen.main else { return }
        let screenFrame = screen.frame

        // Position at top center of screen, below the camera notch area
        let islandWidth = frame.width
        let x = (screenFrame.width - islandWidth) / 2  // Center horizontally

        // Place near the top of the screen (with small offset from menu bar)
        // On MacBooks with notch, this will be in the notch area
        // On displays without notch, it will be just below the menu bar
        let topOffset: CGFloat = 8
        let y = screenFrame.height - frame.height - topOffset

        setFrameOrigin(NSPoint(x: x, y: y))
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
        guard let screen = NSScreen.main else { return }
        let screenFrame = screen.frame

        // Keep centered horizontally at top of screen
        let x = (screenFrame.width - targetSize.width) / 2
        let topOffset: CGFloat = 8
        let y = screenFrame.height - targetSize.height - topOffset

        let newFrame = NSRect(origin: NSPoint(x: x, y: y), size: targetSize)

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
