import AppKit
import Foundation
import JBirdCore

@MainActor
final class UnattendedSession {
    typealias Mode = UnattendedMode
    private typealias Failure = UnattendedFailure
    private typealias Session = UnattendedIntent<DailyTask>

    private struct Incident: Encodable {
        var version = 1
        var id = UUID()
        let mode: Mode
        let reason: String
        let phase: String
        let attempts: Int
        let events: [String]
    }

    private let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Unattended", isDirectory: true)
    private let hostSignals = Result { try UnattendedSignals.currentUser() }
    private weak var model: MAAViewModel?
    private var session: Session?
    private var job: Task<Void, Never>?
    private var attempt: Task<Void, Error>?
    private var handle: MAAHandle?
    private var interruption: Failure?
    private var phase = "connection"
    private var events = [String]()
    private var lastProgress = ContinuousClock.now
    private var terminalIntent = false
    private var evidenceTaskID: Int32?
    private var lastCompletedStep: String?
    private var terminalSource: String?
    private var terminalReason: String?
    private var lastFailure: Failure?
    private var recordedStop = false
    var running: Bool { job != nil }

    static func mode(for row: DailyTask) -> Mode? {
        switch row.task {
        case .roguelike(let config) where config.theme == .Mizuki && config.mode == .exp: return .mizuki
        case .reclamation(let config) where config.theme == .relaunch && config.mode == 48: return .ra4
        default: return nil
        }
    }

    private func write<T: Encodable>(_ value: T, to filename: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(value).write(to: directory.appendingPathComponent(filename), options: .atomic)
    }

    private func save() throws {
        let manualPlay = ManualPlayGate.shared.isEnabled
        if session?.active == true, session?.settlementStop != true, !manualPlay {
            session?.wakeSignalVersion = 1
        }
        guard let session else { try disarmHost(); return }
        try hostSignals.get().save(session, manualPlay: manualPlay) {
            try write(session, to: "session.json")
        }
    }

    func disarmHost() throws {
        try hostSignals.get().disarm()
    }

    private var settlementHolds: SettlementTimerHolds {
        SettlementTimerHolds(file: directory.appendingPathComponent("settlement-holds.json"))
    }

    func holdAfterSettlement(profile: String) throws {
        if running { try disarmHost() }
        try settlementHolds.set(true, profile: profile)
        if running {
            session?.settlementStop = true
            try save()
        }
    }

    func blocksTimer(profile: String) -> Bool {
        guard (try? settlementHolds.profiles().contains(profile)) == false else { return true }
        guard let session, session.profile == profile else { return false }
        return running || model?.tasks.contains(where: { $0.id == session.row.id && $0.enabled }) == true
    }

    func handBackToManual(profile: String) throws {
        try settlementHolds.set(false, profile: profile)
        guard let session, !running, !session.active, session.profile == profile else { return }
        try disarmHost()
        try FileManager.default.removeItem(at: directory.appendingPathComponent("session.json"))
        self.session = nil
    }

    func begin(_ row: DailyTask, using model: MAAViewModel) {
        guard !running, let mode = Self.mode(for: row), model.clientChannel == .YoStarKR,
              model.touchMode != .MacPlayTools, Self.isLocalBlueStacks(model.connectionAddress) else {
            model.logError(verbatim: "한국 서버와 BlueStacks의 로컬 ADB 연결을 확인하세요.")
            return
        }
        do { try settlementHolds.set(false, profile: model.dailyTaskProfile) }
        catch { model.logError(verbatim: error.localizedDescription); return }
        model.settlement.prepare(profile: model.dailyTaskProfile)
        self.model = model
        session = Session(mode: mode, row: row, profile: model.dailyTaskProfile, address: model.connectionAddress)
        launch()
    }

    func restore(using model: MAAViewModel) {
        guard !running else { return }
        self.model = model
        do {
            guard !model.manualPlay else { try disarmHost(); return }
            session = try JSONDecoder().decode(Session.self, from: Data(contentsOf: directory.appendingPathComponent("session.json")))
            guard let saved = session, saved.active else { try disarmHost(); return }
            if try saved.settlementStop == true || settlementHolds.profiles().contains(saved.profile) || !hostSignals.get().permits(saved) {
                finish(reason: nil)
                return
            }
            model.settlement.prepare(profile: saved.profile)
            try validate()
            try chargeRetry()
            launch()
        } catch CocoaError.fileReadNoSuchFile {
            do { try disarmHost() } catch { model.logError(verbatim: error.localizedDescription) }
        } catch {
            finish(reason: (error as? Failure) ?? .configuration)
        }
    }

    private static func isLocalBlueStacks(_ address: String) -> Bool {
        let parts = address.split(separator: ":")
        return parts.count == 2 && ["127.0.0.1", "localhost"].contains(String(parts[0])) && UInt16(parts[1]).map { $0 > 0 } == true
    }

    private func validate() throws {
        guard let model, let s = session, model.clientChannel == .YoStarKR, model.touchMode != .MacPlayTools,
              Self.isLocalBlueStacks(s.address), s.matches(row: model.tasks.first(where: { $0.id == s.row.id }),
                                                         mode: Self.mode(for: s.row), profile: model.dailyTaskProfile,
                                                         address: model.connectionAddress) else {
            throw Failure.configuration
        }
    }

    func rowsDidChange(_ rows: [DailyTask]) {
        guard running, let s = session, !rows.contains(s.row) else { return }
        interrupt(.configuration)
    }

    private func interrupt(_ reason: Failure) {
        interruption = reason
        attempt?.cancel()
    }

    private func launch() {
        guard let model else { return }
        recordedStop = false
        evidenceTaskID = nil
        lastCompletedStep = nil
        terminalSource = nil
        terminalReason = nil
        lastFailure = nil
        do { try save() } catch { finish(reason: .configuration); return }
        terminalIntent = false
        events.removeAll()
        model.setUnattendedBusy(true)
        model.logStore?.setDailyTasksDetailMode(.log)
        model.logInfo(verbatim: "\(session?.mode.rawValue ?? "") 자동 운용을 시작합니다.")
        job = Task {
            defer {
                job = nil
                handle = nil
                model.setUnattendedBusy(false)
            }
            do {
                try Task.checkCancellation()
                try await model.waitForInputResources()
                while !Task.isCancelled {
                    try validate()
                    interruption = nil
                    handle = nil
                    evidenceTaskID = nil
                    lastProgress = .now
                    let next = Task { try await self.runAttempt() }
                    attempt = next
                    let watcher = Task { await self.watch() }
                    let result = await next.result
                    watcher.cancel()
                    attempt = nil
                    if let handle, await handle.running { try await handle.stop() }
                    if let handle { model.settlement.end(handle, model: model) }
                    try Task.checkCancellation()
                    if terminalIntent {
                        finish(reason: nil)
                        await recordLocalStop(source: terminalSource ?? "요청 주체 미확인", reason: terminalReason ?? "작업 중지")
                        return
                    }
                    if case .success = result { finish(reason: nil); return }
                    let reason: Failure
                    if let interruption { reason = interruption }
                    else if case let .failure(error) = result { reason = (error as? Failure) ?? .configuration }
                    else { return }
                    lastFailure = reason
                    guard session?.settlementStop != true, reason.retryable else { throw reason }
                    try chargeRetry()
                    model.logWarn(verbatim: "자동 운용 재시도 \(session?.attempts ?? 0)/2 (\(reason.rawValue))")
                    try await Task.sleep(for: .seconds(5 * (session?.attempts ?? 1)))
                }
            } catch is CancellationError {
                return
            } catch {
                if let handle {
                    do { try await handle.stop() }
                    catch { model.logError(verbatim: error.localizedDescription) }
                }
                if let handle { model.settlement.end(handle, model: model) }
                if !Task.isCancelled {
                    let failure = (error as? Failure) ?? .configuration
                    finish(reason: failure)
                    await recordLocalStop(source: terminalSource ?? "MAA 자동 복구", reason: terminalReason ?? describe(failure))
                }
            }
        }
    }

    private func chargeRetry() throws {
        guard session?.chargeRetry() == true else { throw Failure.retryLimit }
        try save()
    }

    private func describe(_ failure: Failure) -> String {
        switch failure {
        case .protectedScreen: return "보호 화면을 인식했습니다."
        case .unknownScreen: return "현재 화면을 확인하지 못했습니다."
        case .configuration: return "작업 설정을 확인하지 못했습니다."
        case .startup: return "게임 시작 화면을 확인하지 못했습니다."
        case .connection: return "에뮬레이터 연결에 실패했습니다."
        case .noProgress: return "다음 단계로 진행하지 못했습니다."
        case .retryLimit:
            guard let lastFailure, lastFailure != .retryLimit else { return "재시도 횟수를 소진했습니다." }
            return "재시도 횟수를 소진했습니다. " + describe(lastFailure)
        }
    }

    private func recordLocalStop(source: String, reason: String, stoppedHandle: MAAHandle? = nil) async {
        guard !recordedStop, let model, let session else { return }
        recordedStop = true
        let step = lastCompletedStep ?? session.lastMilestone
        let recognition: StopRecognition?
        if let handle = stoppedHandle ?? handle, let id = evidenceTaskID { recognition = await model.readStopRecognition(id: id, handle: handle) }
        else { recognition = nil }
        model.recordStop(task: session.mode.rawValue, source: source, reason: reason,
                         lastStep: step, recognition: recognition)
    }

    private func finish(reason: Failure?) {
        session?.active = false
        if job == nil, let reason {
            model?.recordStop(task: session?.mode.rawValue ?? "자동 운용", source: "MAA 자동 복구",
                              reason: describe(reason), lastStep: session?.lastMilestone, recognition: nil)
        }
        do {
            try save()
            if let reason {
                if let s = session {
                    let incident = Incident(mode: s.mode, reason: reason.rawValue, phase: phase, attempts: s.attempts, events: events)
                    try write(incident, to: "incident.json")
                    try hostSignals.get().write(incident, to: "incident.json")
                }
                model?.logError(verbatim: "자동 운용 중지 (\(reason.rawValue))")
            } else {
                model?.logInfo(verbatim: "자동 운용을 종료했습니다.")
            }
        } catch {
            model?.logError(verbatim: "자동 운용 상태를 저장하지 못했습니다. \(error.localizedDescription)")
        }
    }

    func stop(preserveIntent: Bool = false, source: String = "사용자", reason: String = "작업 중지") async {
        guard let job else {
            // A quit during initial resource loading can precede restore(using:).
            guard !preserveIntent else { return }
            do {
                let file = directory.appendingPathComponent("session.json")
                let contents: Data
                do { contents = try Data(contentsOf: file) }
                catch CocoaError.fileReadNoSuchFile { try disarmHost(); return }
                var saved: Session
                do { saved = try JSONDecoder().decode(Session.self, from: contents) }
                catch { try disarmHost(); throw error }
                guard saved.active else { try disarmHost(); return }
                saved.active = false
                try hostSignals.get().save(saved, manualPlay: false) { try write(saved, to: "session.json") }
                session = saved
            } catch {
                model?.logError(verbatim: error.localizedDescription)
            }
            return
        }
        if session?.shouldDisarm(systemLogout: preserveIntent) == true { finish(reason: nil) }
        let stoppedHandle = handle
        job.cancel()
        attempt?.cancel()
        if let handle {
            do { try await handle.stop() }
            catch { model?.logError(verbatim: error.localizedDescription) }
        }
        await recordLocalStop(source: source, reason: reason, stoppedHandle: stoppedHandle)
        await job.value
    }

    private func event(_ value: String) {
        events.append(value)
        if events.count > 8 { events.removeFirst() }
    }

    private func runAttempt() async throws {
        guard let model, let s = session else { throw Failure.configuration }
        phase = "connection"
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.now.gg.BlueStacks") else { throw Failure.connection }
        let h = try await MAAHandle(options: model.instanceOptions)
        handle = h
        let deadline = ContinuousClock.now.advanced(by: .seconds(90))
        try await UnattendedPreparation.connect(
            hostRunning: !NSRunningApplication.runningApplications(withBundleIdentifier: "com.now.gg.BlueStacks").isEmpty,
            openHost: {
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.activates = false
                try Task.checkCancellation()
                _ = try ManualPlayGate.shared.permit()
                do { _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration) }
                catch { throw Failure.connection }
            },
            connectADB: {
                try self.validate()
                try await model.connect(h, timeout: .seconds(20))
            },
            retry: {
                guard ContinuousClock.now < deadline else { return false }
                try await Task.sleep(for: .seconds(3))
                return true
            })
        event("Connected")
        phase = "startup"
        try await UnattendedPreparation.prepare(
            mode: s.mode,
            foreground: { try await Self.gameIsForeground(adb: model.adbPath, address: s.address) },
            probe: { try await self.probe($0, handle: h) },
            startGame: { launch in
                let params = #"{"client_type":"YoStarKR","unattended":true,"account_name":"","start_game_enabled":\#(launch)}"#
                return try await self.chain(.StartUp, params: params, handle: h)
            },
            waitForBattle: {
                if self.phase != "battle" { model.logInfo(verbatim: "진행 중인 전투가 끝날 때까지 기다립니다.") }
                self.phase = "battle"
                try await Task.sleep(for: .seconds(10))
            })
        phase = "target"
        lastProgress = .now
        guard let params = try targetParams() else { return }
        guard try await chain(s.mode == .mizuki ? .Roguelike : .Reclamation, params: params, handle: h) else { throw Failure.noProgress }
    }

    private func targetParams() throws -> String? {
        guard let s = session else { throw Failure.configuration }
        let raw: Data
        switch s.row.task {
        case .roguelike(var c):
            try c.resolveStartOperator()
            try c.validateSamiInputs()
            // A run in progress may still finish after the final new exploration was counted.
            c.starts_count = max(0, c.starts_count - s.starts)
            raw = try JSONEncoder().encode(c.params)
        case .reclamation(let c):
            raw = try JSONEncoder().encode(c.resolvingKoreanCraftTools().params)
        default: throw Failure.configuration
        }
        guard var params = try JSONSerialization.jsonObject(with: raw) as? [String: Any] else { throw Failure.configuration }
        params["unattended"] = true
        params["client_type"] = "YoStarKR"
        return String(decoding: try JSONSerialization.data(withJSONObject: params), as: UTF8.self)
    }

    private func probe(_ name: String, handle: MAAHandle) async throws -> Bool {
        try await chain(.UnattendedProbe, params: #"{"probe":"\#(name)","client_type":"YoStarKR"}"#, handle: handle)
    }

    private func chain(_ type: MAATaskType, params: String, handle: MAAHandle) async throws -> Bool {
        while await handle.running { try await Task.sleep(for: .milliseconds(100)) }
        try Task.checkCancellation()
        try validate()
        let id = try await handle.appendTask(type: type, params: params)
        evidenceTaskID = id
        try Task.checkCancellation()
        try await handle.start()
        var chain = UnattendedChain(taskID: id)
        for await message in handle.messages {
            try Task.checkCancellation()
            if let model { model.settlement.receive(message, from: handle, model: model) }
            let info = message.details
            let what = (try? info["what"] as String) ?? ""
            if let reason = message.coreStopReason {
                terminalSource = "MAA 본체"
                terminalReason = reason
                terminalIntent = true
                throw CancellationError()
            }
            let event: UnattendedChain.Event
            switch (message.code, what) {
            case (.ConnectionInfo, "Disconnect"): event = .disconnect
            case (_, "UnattendedProtectedScreen"), (_, "RoguelikeAuthenticationFailed"), (_, "UnattendedBlocked"):
                event = .protectedScreen
            case (.TaskChainStopped, _): event = .stopped
            case (.TaskChainError, _): event = .error
            case (.TaskChainCompleted, _): event = .completed
            case (.AllTasksCompleted, _): event = .queueFinished
            default: event = .activity
            }
            let id: Int32? = try? info["taskid"]
            switch chain.receive(event, id: id) {
            case .wait: break
            case .retryConnection: self.event("Disconnect"); throw Failure.connection
            case .block: throw Failure.protectedScreen
            case .stop: terminalIntent = true; throw CancellationError()
            case .finish(let succeeded): return succeeded
            case .activity:
                if let step = MAAViewModel.completedRecognitionStep(message) { lastCompletedStep = step }
                if what == "RA4SettlementConfirmed" || what == "RA4SettlementUnconfirmed" {
                    terminalSource = "정산 후 종료"
                    terminalReason = what == "RA4SettlementConfirmed" ? "RA-4 정산 확인" : "RA-4 정산 미확인"
                }
                if phase == "target" {
                    if message.code == .SubTaskExtraInfo { model?.processMessage(message) }
                    try observe(message, what: what)
                }
            }
        }
        try Task.checkCancellation()
        throw Failure.connection
    }

    private func observe(_ message: MaaMessage, what: String) throws {
        let task = ((try? message.details["details"]["task"] as String) ?? "").components(separatedBy: "@").last ?? ""
        if message.code == .SubTaskStart, task == "StartExplore" {
            session?.starts += 1
            try save()
        }
        let recovered = (session?.attempts ?? 0) > 0
        let stage: String? = try? message.details["details"]["name"]
        if session?.recordProgress(task: task, completed: message.code == .SubTaskCompleted,
                                   what: what, stageName: stage) == true {
            lastProgress = .now
            try save()
            event("Progress")
            if recovered { model?.logInfo(verbatim: "자동 복구 후 게임 진행을 확인했습니다.") }
        }
    }

    private func watch() async {
        var previousHash: Int?
        var previousProgress = lastProgress
        var lastForegroundCheck = ContinuousClock.now
        while !Task.isCancelled {
            do {
                try await Task.sleep(for: .seconds(15))
                try validate()
                if phase == "target", let model, let address = session?.address,
                   lastForegroundCheck.duration(to: .now) >= .seconds(60) {
                    lastForegroundCheck = .now
                    guard try await Self.gameIsForeground(adb: model.adbPath, address: address) else {
                        try Task.checkCancellation()
                        interrupt(.startup)
                        return
                    }
                }
                if previousProgress != lastProgress { previousHash = nil; previousProgress = lastProgress }
                guard let handle, ["startup", "target"].contains(phase),
                      lastProgress.duration(to: .now) >= (phase == "target" ? .seconds(900) : .seconds(180)) else { continue }
                let hash = try await handle.freshScreenHash()
                try Task.checkCancellation()
                if hash == previousHash {
                    interrupt(.noProgress)
                    return
                }
                previousHash = hash
            } catch is CancellationError { return }
            catch {
                if !Task.isCancelled { interrupt((error as? Failure) ?? .connection) }
                return
            }
        }
    }

    private static func gameIsForeground(adb: String, address: String) async throws -> Bool {
        // Only the game or Android’s resolved launcher is eligible for input.
        let command = """
        pkg=com.YoStarKR.Arknights
        command -v pidof >/dev/null || exit 2
        pm path "$pkg" | grep -q '^package:' || exit 2
        top=$(dumpsys activity activities | grep -E 'topResumedActivity=|mResumedActivity:' | head -n 1)
        printf '%s' "$top" | grep -F " $pkg/" >/dev/null && exit 0
        pidof "$pkg" >/dev/null && exit 3
        home=$(cmd package resolve-activity --brief -a android.intent.action.MAIN -c android.intent.category.HOME | tail -n 1)
        case "$home" in */*) ;; *) exit 2;; esac
        owner=${home%%/*}
        printf '%s' "$top" | grep -F " $owner/" >/dev/null && exit 1
        exit 3
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: adb)
        process.arguments = ["-s", address, "shell", command]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { throw Failure.connection }
        defer { if process.isRunning { process.terminate() } }
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while process.isRunning {
            try Task.checkCancellation()
            if ContinuousClock.now >= deadline { throw Failure.connection }
            try await Task.sleep(for: .milliseconds(100))
        }
        switch process.terminationStatus {
        case 0: return true
        case 1: return false
        case 3: throw Failure.unknownScreen
        default: throw Failure.connection
        }
    }
}
