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
