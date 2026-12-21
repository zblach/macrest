import AppKit
import MacrestCore

/// launchd owns this process. All callbacks and deadline replacement are serialized
/// by the main run loop. No persistent scheduler state lives here.
final class Agent {
    private var alarm: Timer?
    private var history: HistoryObserver?
    private let workers = WorkerObserver()
    private var scheduled = false

    func run() -> Never {
        let workspace = NSWorkspace.shared.notificationCenter
        for event in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification,
                      NSWorkspace.didRenameVolumeNotification, NSWorkspace.didWakeNotification] {
            workspace.addObserver(forName: event, object: nil, queue: .main) { _ in self.signal() }
        }
        for event in [Notification.Name.NSSystemClockDidChange, .NSSystemTimeZoneDidChange] {
            NotificationCenter.default.addObserver(forName: event, object: nil, queue: .main) { _ in self.signal() }
        }
        DistributedNotificationCenter.default().addObserver(forName: ConfigStore.changed, object: nil, queue: .main) { _ in self.signal() }
        history = HistoryObserver { self.signal() }
        if ProcessInfo.processInfo.environment["MACREST_HOME"] == nil { Scheduler.removeLegacyAgents() }
        reconcile()
        RunLoop.main.run()
        exit(0)
    }

    private func signal() {
        guard !scheduled else { return }
        scheduled = true
        DispatchQueue.main.async { self.scheduled = false; self.reconcile() }
    }

    private func reconcile() {
        alarm?.invalidate()
        workers.watch(History.reconcileWorkers()) { [weak self] in self?.signal() }
        let deadline = Scheduler.tick(runner: "") { _, args in launchSelf(args) }
        if let deadline {
            let timer = Timer(fire: deadline, interval: 0, repeats: false) { _ in self.signal() }
            alarm = timer
            RunLoop.main.add(timer, forMode: .common)
        }
    }
}
