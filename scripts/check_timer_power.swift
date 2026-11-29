import Combine
import Foundation

// Build with TaskTimerManager.swift only. All power calls and workspace notifications are local.
typealias IOPMAssertionID = UInt32
typealias IOPMAssertionLevel = UInt32
let kIOPMAssertionTypeNoIdleSleep = "NoIdleSleep"
let kIOPMAssertionLevelOn = 1
let kIOReturnSuccess: Int32 = 0

@MainActor private enum Power {
    static var creates = 0
    static var releases: [IOPMAssertionID] = []
    static var createResult: Int32 = 0
    static var releaseResult: Int32 = 0
}

@MainActor func IOPMAssertionCreateWithName(_: CFString, _: IOPMAssertionLevel, _: CFString, _ id: inout IOPMAssertionID) -> Int32 {
    Power.creates += 1
    id = IOPMAssertionID(Power.creates)
    return Power.createResult
}

@discardableResult @MainActor func IOPMAssertionRelease(_ id: IOPMAssertionID) -> Int32 {
    Power.releases.append(id)
    return Power.releaseResult
}

final class NSWorkspace {
    static let shared = NSWorkspace()
    static let screensDidWakeNotification = Notification.Name("wake")
    let notificationCenter = NotificationCenter()
}

final class RunLoop {
    static let current = RunLoop()
    private(set) var timers: [Timer] = []
    func add(_ timer: Timer, forMode: Foundation.RunLoop.Mode) { timers.append(timer) }
}

extension Notification.Name {
    static let MAAPreventSystemSleepingChanged = Self("sleepSetting")
}

struct ManualPlayGate {
    static let shared = Self()
    func permit() throws -> UInt64 { 1 }
}

@MainActor final class MAAViewModel {
    struct DailyTaskTimer {
        let id = UUID()
        let hour = 12
        let minute = 0
        let isEnabled = true
    }

    enum Status { case idle }
    var statusReads = 0
    var status: Status {
        statusReads += 1
        return .idle
    }
    var startPermits: [UInt64] = []
    func tryStartTasks(timerPermit: UInt64) async { startPermits.append(timerPermit) }

    @Published var scheduledDailyTaskTimers: [DailyTaskTimer] = []
    var preventSystemSleeping = false {
        didSet { NotificationCenter.default.post(name: .MAAPreventSystemSleepingChanged, object: preventSystemSleeping) }
    }
}

@main struct CheckTimerPower {
    private static func drainMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    @MainActor static func main() async {
        let manager = TaskTimerManager.shared
        let model = MAAViewModel()
        manager.connectToModel(viewModel: model)
        manager.connectToModel(viewModel: model)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        precondition(model.statusReads == 1, "A single wake must refresh timers once")

        model.preventSystemSleeping = true
        manager.connectToModel(viewModel: model)
        model.preventSystemSleeping = true
        precondition(Power.creates == 1)
        model.preventSystemSleeping = false
        model.preventSystemSleeping = false
        precondition(Power.releases == [1])

        Power.createResult = -1
        model.preventSystemSleeping = true
        precondition(Power.creates == 2)
        Power.createResult = 0
        manager.connectToModel(viewModel: model)
        precondition(Power.creates == 3)
        Power.releaseResult = -1
        model.preventSystemSleeping = false
        model.preventSystemSleeping = true
        precondition(Power.creates == 3)
        Power.releaseResult = 0
        model.preventSystemSleeping = false
        precondition(Power.releases == [1, 3, 3])

        model.scheduledDailyTaskTimers = [.init()]
        await drainMainQueue()
        precondition(RunLoop.current.timers.count == 1)
        let firstTimer = RunLoop.current.timers[0]
        manager.connectToModel(viewModel: model)
        firstTimer.fire()
        await drainMainQueue()
        precondition(model.startPermits == [1])

        let next = MAAViewModel()
        manager.connectToModel(viewModel: next)
        precondition(!firstTimer.isValid)
        model.scheduledDailyTaskTimers = [.init()]
        next.scheduledDailyTaskTimers = [.init()]
        await drainMainQueue()
        precondition(RunLoop.current.timers.count == 2)

        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        await drainMainQueue()
        precondition(model.statusReads == 2 && next.statusReads == 1)
        precondition(RunLoop.current.timers.count == 3 && !RunLoop.current.timers[1].isValid)
        RunLoop.current.timers[2].fire()
        await drainMainQueue()
        precondition(next.startPermits == [1])
        print("Task timer reconnect, scheduling, wake refresh and sleep assertion lifecycle passed")
    }
}
