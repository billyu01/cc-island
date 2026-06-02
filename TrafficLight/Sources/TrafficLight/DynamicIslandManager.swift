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
    private var tickInFlight = false  // Only accessed on main thread

    init(windowDetector: WindowDetector, processMonitor: ProcessMonitor) {
        self.windowDetector = windowDetector
        self.processMonitor = processMonitor
    }

    deinit {
        stopMonitoring()
    }

    func startMonitoring() {
        logger.info("startMonitoring called")
        guard timer == nil else { return }  // Prevent double-start
        let newTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.scheduleTick()
        }
        timer = newTimer
        RunLoop.current.add(newTimer, forMode: .common)
    }

    func stopMonitoring() {
        timer?.invalidate()
        timer = nil
    }

    private func scheduleTick() {
        // All tickInFlight access is on main thread - no data race
        if tickInFlight { return }
        tickInFlight = true
        workQueue.async { [weak self] in
            self?.tick()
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
            // Reset flag on main thread after UI update completes
            self?.tickInFlight = false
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
