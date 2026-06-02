import Foundation
import AppKit
import os.log

private let logger = Logger(subsystem: "com.dynamicisland.app", category: "manager")

/// Manages dynamic island windows for each Claude terminal.
class DynamicIslandManager {
    private let windowDetector: WindowDetector
    private let processMonitor: ProcessMonitor
    private var islandPanel: DynamicIslandPanel?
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
        // Create single panel if needed
        if islandPanel == nil && !currentWindows.isEmpty {
            islandPanel = DynamicIslandPanel(claudeWindows: currentWindows)
            islandPanel?.show()
        }

        // Update panel with all windows and states
        if let panel = islandPanel {
            if currentWindows.isEmpty {
                panel.close()
                islandPanel = nil
            } else {
                panel.update(windows: currentWindows, states: states)
            }
        }
    }
}
