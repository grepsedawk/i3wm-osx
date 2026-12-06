import Foundation

final class GeometrySettler {
    typealias Schedule = (TimeInterval, @escaping () -> Void) -> Void

    static let correctionBudget = 2
    static let quietInterval: TimeInterval = 1

    private let now: () -> TimeInterval
    private let schedule: Schedule
    private let reconcile: () -> Bool
    private var settleNotBefore: TimeInterval = 0
    private var generation = 0
    private var correctionsLeft = 0
    private var lastActivity = -TimeInterval.infinity
    private(set) var episode = 0

    init(now: @escaping () -> TimeInterval, schedule: @escaping Schedule, reconcile: @escaping () -> Bool) {
        self.now = now
        self.schedule = schedule
        self.reconcile = reconcile
    }

    func applied(needsSettle: Bool) {
        cancel()
        startEpisode()
        let time = now()
        lastActivity = time
        settleNotBefore = time + (needsSettle ? 0.5 : 0.4)
        if needsSettle { enqueue(after: 0.5) }
    }

    func geometryChanged() {
        let time = now()
        if time - lastActivity >= Self.quietInterval { startEpisode() }
        lastActivity = time
        guard correctionsLeft > 0 else { return }
        enqueue(after: max(0.2, settleNotBefore - time))
    }

    func cancel() {
        generation += 1
    }

    private func startEpisode() {
        episode += 1
        correctionsLeft = Self.correctionBudget
    }

    private func enqueue(after delay: TimeInterval) {
        generation += 1
        let token = generation
        schedule(delay) { [weak self] in
            guard let self, self.generation == token, self.correctionsLeft > 0, self.reconcile() else { return }
            let time = self.now()
            self.correctionsLeft -= 1
            self.lastActivity = time
            self.settleNotBefore = time + 0.4
            if self.correctionsLeft > 0 { self.enqueue(after: 0.4) }
        }
    }
}
