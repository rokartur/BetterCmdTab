import Foundation

/// When to scan an app again after it let the Accessibility reads of a scan time out.
struct BusyRescanSchedule {
    /// Bounded, so an app that never answers stops costing scans.
    static let delays: [TimeInterval] = [0.5, 2, 5, 15]

    private var states: [pid_t: (attempts: Int, isPending: Bool)] = [:]

    /// Delay before the next scan. Nil while one is already pending, or once the
    /// app has used up `delays` without a scan it answered.
    mutating func next(_ pid: pid_t) -> TimeInterval? {
        let state = states[pid] ?? (0, false)
        guard !state.isPending, Self.delays.indices.contains(state.attempts) else { return nil }
        states[pid] = (state.attempts + 1, true)
        return Self.delays[state.attempts]
    }

    /// The pending scan is due. False when the app has answered or quit since.
    mutating func fire(_ pid: pid_t) -> Bool {
        guard let state = states[pid], state.isPending else { return false }
        states[pid] = (state.attempts, false)
        return true
    }

    mutating func reset(_ pid: pid_t) {
        states[pid] = nil
    }
}
