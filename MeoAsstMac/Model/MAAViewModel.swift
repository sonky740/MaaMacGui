//
//  MAAViewModel.swift
//  MAA
//
//  Created by hguandl on 13/4/2023.
//

import Combine
import IOKit.pwr_mgt
import SwiftUI

@MainActor class MAAViewModel: ObservableObject {
    // MARK: - Core Status

    enum Status: Equatable {
        case busy
        case idle
        case pending
    }

    var medicineUsedTimes = 0
    var expiringMedicineUsedTimes = 0

    @Published private(set) var status = Status.idle

    private var wakeupAssertionID: UInt32?
    private var awakeAssertionID: UInt32?
    private var resourceLoad: Task<Void, Error>?
    private var resourceGeneration = 0
    private var handle: MAAHandle?
    @Published private(set) var growthStatus = ""
    private var growthTask: Task<Void, Never>?
    private var growthStopSource: String?
    private var growthHandle: MAAHandle?
    let unattended = UnattendedSession()
    let settlement = RA4SettlementControl()
    let stopHistory = StopHistory()
    private var observedTaskID: Int32?
    private var observedTaskName = ""
    private var lastCompletedStep: String?
    private(set) var recordedNormalTaskID: Int32?
    private var lastFailedRecordID: UUID?
    private var requestedStopSource: String?
    private var observedStopReason: String?
    @Published private(set) var manualPlay = ManualPlayGate.shared.isEnabled
    @Published private(set) var manualPlaySaveFailed = false
    @Published private(set) var changingManualPlay = false
    private var initialized = false
    var growthRunning: Bool { growthTask != nil }
    private var cancellables = Set<AnyCancellable>()

    // MARK: - Core Callback

    private var messageTask: Task<Void, Never>?
    weak var logStore: (any LogStore)?

    // MARK: - Daily Tasks

    @AppStorage("DailyTaskProfile") var dailyTaskProfile = "Default"

    enum DailyTasksDetailMode: Hashable {
        case taskConfig
        case log
        case timerConfig
    }

    @Published var tasks = [DailyTask]()
    @Published var taskIDMap: [Int32: UUID] = [:]
    @Published var newTaskAdded = false

    enum TaskStatus: Equatable {
        case cancel
        case failure
        case running
        case success
    }

    @Published var taskStatus: [UUID: TaskStatus] = [:]

    var tasksDirectory: URL {
        Self.userDirectory.appendingPathComponent("DailyTasks", isDirectory: true)
    }

    var tasksURL: URL {
        tasksDirectory.appendingPathComponent(dailyTaskProfile, isDirectory: false)
            .appendingPathExtension("plist")
    }

    @AppStorage("MAAScheduledDailyTaskTimer") var serializedScheduledDailyTaskTimers: String?

    struct DailyTaskTimer: Codable {
        let id: UUID
        var hour: Int
        var minute: Int
        var isEnabled: Bool
    }

    @Published var scheduledDailyTaskTimers: [DailyTaskTimer] = []

    // MARK: - OTA Resources

    @Published private var stageActivities = [String: MAAStageActivity]()

    var stageActivity: MAAStageActivity? {
        stageActivities[clientChannel.rawValue]
    }

    // MARK: - Recognition

    @Published var recruitConfig = RecruitConfiguration.recognition
    @Published var recruit: MAARecruit?

    // MARK: - Connection Settings

    @AppStorage("MAAConnectionAddress") var connectionAddress = "127.0.0.1:5555"

    @AppStorage("MAAUseGzip") var useGzip = false

    @AppStorage("MAAUseAdbLite") var useAdbLite = true

    @AppStorage("MAAToolsMode") var toolsMode = MaaToolsMode.BGR

    @AppStorage("MAATouchMode") var touchMode = MaaTouchMode.maatouch {
        didSet {
            guard touchMode != oldValue else { return }
            if touchMode == .MacPlayTools || oldValue == .MacPlayTools {
                scheduleResourceLoad(channel: clientChannel)
            }
        }
    }

    // MARK: - Game Settings

    @AppStorage("MAAClientChannel") var clientChannel = MAAClientChannel.Official {
        didSet {
            updateChannel(channel: clientChannel)
        }
    }

    // MARK: - Update Settings

    @AppStorage("AutoResourceUpdate") var autoResourceUpdate = false

    @AppStorage("ResourceUpdateChannel") var resourceChannel = MAAResourceChannel.github

    @Published var showResourceUpdate = false

    // MARK: - System Settings

    @AppStorage("MAAPreventSystemSleeping") var preventSystemSleeping = false {
        didSet {
            NotificationCenter.default.post(name: .MAAPreventSystemSleepingChanged, object: preventSystemSleeping)
        }
    }

    @AppStorage("MAAUseWebGPU") var useWebGPU = false

    // MARK: - Initializer

    init() {
        do {
            let data = try Data(contentsOf: tasksURL)
            tasks = try PropertyListDecoder().decode([DailyTask].self, from: data)
        } catch {
            var isDirectory: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: tasksDirectory.path, isDirectory: &isDirectory)
            switch (exists, isDirectory.boolValue) {
            case (true, true):
                break
            case (true, false):
                try? FileManager.default.removeItem(at: tasksDirectory)
                try? FileManager.default.createDirectory(at: tasksDirectory, withIntermediateDirectories: true)
            case (false, _):
                try? FileManager.default.createDirectory(at: tasksDirectory, withIntermediateDirectories: true)
            }

            do {
                tasks = try migrateLegacyConfigurations()
            } catch {
                tasks = defaultTaskConfigurations.map { .init(config: $0) }
            }
        }

        $tasks.sink { [weak self] rows in
            self?.unattended.rowsDidChange(rows)
        }.store(in: &cancellables)
        $tasks.sink(receiveValue: writeBack).store(in: &cancellables)
        $status.sink(receiveValue: switchAwakeGuard).store(in: &cancellables)

        initScheduledDailyTaskTimer()
    }

    deinit {
        messageTask?.cancel()
        Self.releaseAssertion(awakeAssertionID)
        Self.releaseAssertion(wakeupAssertionID)
    }
}

// MARK: - MaaCore

extension MAAViewModel {
    func initialize() async throws {
        guard !initialized, status == .idle else { return }
        status = .pending
        defer { if !initialized { status = .idle } }
        try await MAAProvider.shared.setUserDirectory(path: Self.userDirectory.path)
        if useWebGPU {
            try await MAAProvider.shared.setStaticOption(key: 2, value: "webgpu:0")
        }
        scheduleResourceLoad(channel: clientChannel)
        try await waitForInputResources()
        initialized = true
        status = .idle
        if !manualPlay { unattended.restore(using: self) }
    }

    func ensureHandle(requireConnect: Bool = true) async throws -> MAAHandle {
        guard !unattended.running else { throw MAAError.handleNotRunning }
        let permit = try ManualPlayGate.shared.permit()
        if handle == nil {
            let handle = try await MAAHandle(options: instanceOptions)
            try ManualPlayGate.shared.validate(permit)
            self.handle = handle
            messageTask?.cancel()

            let messages = handle.messages
            messageTask = Task { [weak self, messages] in
                for await message in messages {
                    guard let self, !self.unattended.running else { continue }
                    await self.observeStop(message, from: handle)
                    self.settlement.receive(message, from: handle, model: self)
                    self.processMessage(message)
                }
            }
        } else {
            // 实例已存在时重新应用选项（如触控模式），使设置变更在下次连接即生效，无需重启应用。
            try await handle?.apply(options: instanceOptions)
        }

        try ManualPlayGate.shared.validate(permit)
        guard let handle, await !handle.running else {
            throw MAAError.handleNotRunning
        }

        logStore?.clearLogs()
        requestedStopSource = nil
        observedTaskID = nil
        recordedNormalTaskID = nil
        lastFailedRecordID = nil
        taskIDMap.removeAll()
        taskStatus.removeAll()

        if requireConnect { try await connect(handle) }
        try ManualPlayGate.shared.validate(permit)
        return handle
    }

    private func startPrepared(_ handle: MAAHandle) async throws {
        try await handle.start()
        guard self.handle === handle, !manualPlay else { throw ManualPlayGate.Blocked() }
        status = .busy
    }

    func connect(_ handle: MAAHandle, timeout: Duration? = nil) async throws {

        logTrace("ConnectingToEmulator")
        if touchMode == .MacPlayTools {
            logTrace("如果长时间连接不上或出错，请尝试下载使用“文件” > “PlayCover链接…”中的最新版本")
            if toolsMode == .MacSCK && !CGPreflightScreenCaptureAccess() {
                logError("未开启屏幕录制权限，请前往“系统设置” > “隐私与安全性” > “录屏与系统录音”允许MAA访问")
            }
            if toolsMode == .MacSCK {
                logInfo("运行过程中，请勿将游戏设置为全屏幕、最小化，或移动窗口至其他显示器")
            }
        }

        let connectionProfile: String
        switch (touchMode, toolsMode, useGzip) {
        case (.MacPlayTools, .MacSCK, _):
            connectionProfile = "MacSCK"
        case (.MacPlayTools, .BGR, _):
            connectionProfile = "MacBGR"
        case (_, _, true):
            connectionProfile = "Compatible"
        default:
            connectionProfile = "CompatMac"
        }

        try await handle.connect(adbPath: adbPath, address: connectionAddress, profile: connectionProfile, timeout: timeout)
        logTrace("Running")
    }

    func stopForTermination(systemLogout: Bool) async {
        let source = systemLogout ? "시스템 로그아웃" : "앱 종료"
        let wasUnattended = unattended.running
        await unattended.stop(preserveIntent: systemLogout, source: source)
        guard initialized, !wasUnattended, status != .idle || growthRunning else { return }
        do { try await stop(source: source) }
        catch { logError(verbatim: "종료 전 작업 중지 실패 · " + error.localizedDescription) }
    }

    func stop(source: String = "사용자", reason: String = "작업 중지") async throws {
        if unattended.running || !initialized {
            await unattended.stop(source: source, reason: reason)
            return
        }
        if let growthTask {
            growthStopSource = source
            growthTask.cancel()
            try await growthHandle?.stop()
            await growthTask.value
            return
        }
        status = .pending
        defer { handleEarlyReturn(backTo: .busy) }

        requestedStopSource = source
        observedStopReason = reason
        if let handle {
            do { try await handle.stop() }
            catch { requestedStopSource = nil; throw error }
            if let id = observedTaskID {
                await finishObservedStop(id: id, handle: handle, reason: observedStopReason ?? reason, source: source)
            }
        }
        if let handle { settlement.end(handle, model: self) }
        status = .idle
    }

    func resetStatus() {
        guard !unattended.running else { return }
        status = .idle
        medicineUsedTimes = 0
        expiringMedicineUsedTimes = 0

        logStore?.screencapCost = nil
        logStore?.screencapWarning = ScreencapWarning()
        logStore?.hasPrintedFPSHighTip = false
        logStore?.taskStartTime = nil
        logStore?.sanityReport = nil
        logStore?.fightReport = nil
        logStore?.stoneUsedTimes = 0
        logStore?.recruitConfirmTimes = 0
    }

    func screenshot() async throws -> NSImage {
        guard let image = try await handle?.getImage() else {
            throw MAAError.imageUnavailable
        }

        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }

    /// Reloads the resources from the documents directory after update.
    func reloadResources(channel: MAAClientChannel) async throws {
        guard !unattended.running else {
            throw NSError(domain: "MAA.Unattended", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "자동 운용을 중지한 뒤 리소스를 적용하세요."])
        }
        scheduleResourceLoad(channel: channel, documentsOnly: true)
        try await waitForInputResources()
    }

    private func scheduleResourceLoad(channel: MAAClientChannel, documentsOnly: Bool = false) {
        let previous = resourceLoad
        resourceGeneration += 1
        resourceLoad = Task {
            // Let a later reload recover even if the previous one failed.
            _ = await previous?.result
            if documentsOnly {
                try await loadDocumentResources(channel: channel)
            } else {
                try await loadResource(channel: channel)
            }
        }
    }

    func waitForInputResources() async throws {
        repeat {
            let generation = resourceGeneration
            let result = await resourceLoad?.result
            if generation == resourceGeneration {
                try result?.get()
                return
            }
        } while true
    }

    private func loadDocumentResources(channel: MAAClientChannel) async throws {
        let documentsDirectory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        try await loadResource(url: documentsDirectory, channel: channel)
    }

    /// Load base resources and channel-specific resources.
    ///
    /// Should be called by `loadResource(channel:)`.
    private func loadResource(url: URL, channel: MAAClientChannel, reset: Bool = false) async throws {
        try await loadResource(url: url, channel: channel, isBase: true, reset: reset)

        if channel.isGlobal {
            let extraResource = url.appendingPathComponent("resource")
                .appendingPathComponent("global")
                .appendingPathComponent(channel.rawValue)
            if FileManager.default.fileExists(atPath: extraResource.path) {
                try await loadResource(url: extraResource, channel: channel, isBase: false)
            }
        }
    }

    /// Core process to load resources at url.
    ///
    /// Should be called by `loadResource(url:channel:)`.
    private func loadResource(url: URL, channel: MAAClientChannel, isBase: Bool, reset: Bool = false) async throws {
        try await MAAProvider.shared.loadResource(path: url.path)
        KoreanInputResources.record(url.appendingPathComponent("resource"), base: isBase, reset: reset, koreanServer: channel == .YoStarKR)

        if touchMode == .MacPlayTools {
            let platformResource = url.appendingPathComponent("resource")
                .appendingPathComponent("platform_diff")
                .appendingPathComponent("iOS")
            if FileManager.default.fileExists(atPath: platformResource.path) {
                try await MAAProvider.shared.loadResource(path: platformResource.path)
                KoreanInputResources.record(platformResource.appendingPathComponent("resource"), base: false, reset: false, koreanServer: channel == .YoStarKR)
            }
        }
    }

    /// Fetches OTA resources for the specified channel.
    private func fetchOTAResource(channel: MAAClientChannel) async throws {
        let otaFetcher = OTAFetcher()
        var files = [
            (path: "resource/tasks.json", name: "resource/tasks/tasks.json"),
            (path: "gui/StageActivityV2.json", name: "gui/StageActivityV2.json"),
        ]
        if channel.isGlobal {
            files.append(
                (
                    path: "resource/global/\(channel.rawValue)/resource/tasks.json",
                    name: "resource/global/\(channel.rawValue)/resource/tasks/tasks.json"
                ))
        }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (path, name) in files {
                group.addTask {
                    try await otaFetcher.download(path: path, name: name)
                }
            }
            try await group.waitForAll()
        }
        let data = try otaFetcher.data(name: "gui/StageActivityV2.json")
        let decoder = JSONDecoder()
        stageActivities = try decoder.decode([String: MAAStageActivity].self, from: data)
    }

    /// Load resources from bundled, user, and remote resources.
    ///
    /// Should be the outermost call to load resources.
    private func loadResource(channel: MAAClientChannel) async throws {
        let (preferUser, currentResourceVersion) = try resourceChannel.version()
        try await loadResource(url: Bundle.main.resourceURL!, channel: channel, reset: true)

        let documentsDirectory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        if preferUser {
            try await loadDocumentResources(channel: channel)
            logTrace(
                """
                外部资源版本：\(currentResourceVersion.title)
                更新时间：\(currentResourceVersion.last_updated)
                """)
        } else {
            logTrace(
                """
                内置资源版本：\(currentResourceVersion.title)
                更新时间：\(currentResourceVersion.last_updated)
                """)
            let url = documentsDirectory.appendingPathComponent("resource", isDirectory: true)
            try? FileManager.default.removeItem(at: url)
        }

        do {
            try await fetchOTAResource(channel: channel)
            let cachedBaseURL = documentsDirectory.appendingPathComponent("cache")
            try await loadResource(url: cachedBaseURL, channel: channel)
        } catch {
            logError("关卡数据获取失败: \(error.localizedDescription)")
        }

        #if DEBUG
        guard false else { return }
        #endif

        Task {
            do {
                let version = try await self.resourceChannel.latestVersion()
                if version > currentResourceVersion.last_updated {
                    logInfo("发现新资源版本：\(version)")
                    if autoResourceUpdate {
                        showResourceUpdate = true
                    }
                } else {
                    logInfo("资源已是最新版本")
                }
            } catch {
                logError("无法检查资源更新: \(error.localizedDescription)")
            }
        }
    }

    private func updateChannel(channel: MAAClientChannel) {
        for (index, task) in tasks.enumerated() {
            guard case .startup(var config) = task.task else {
                continue
            }

            config.client_type = channel

            tasks[index] = .init(id: task.id, task: .startup(config), enabled: task.enabled)
        }

        scheduleResourceLoad(channel: channel)
    }

    private func handleEarlyReturn(backTo: Status) {
        if status == .pending {
            status = unattended.running ? .busy : backTo
        }
    }

    private static var userDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
    }

    var instanceOptions: MAAInstanceOptions {
        [
            .LocalRecognitionEvidence: "1",
            .TouchMode: touchMode.rawValue,
            .AdbLiteEnabled: (touchMode != .MacPlayTools && useAdbLite) ? "1" : "0",
        ]
    }

    var adbPath: String {
        Bundle.main.url(forAuxiliaryExecutable: "adb")!.path
    }
}

// MARK: Daily Tasks

extension MAAViewModel {
    func persistManualPlay() {
        do {
            try ManualPlayGate.shared.enable()
            manualPlaySaveFailed = false
        } catch {
            manualPlaySaveFailed = true
            logError(verbatim: "직접 플레이를 디스크에 저장하지 못했습니다. " + error.localizedDescription)
        }
    }

    func setManualPlay(_ enabled: Bool) async {
        guard enabled != manualPlay, !changingManualPlay else { return }
        changingManualPlay = true
        defer { changingManualPlay = false }
        if enabled {
            persistManualPlay()
            manualPlay = true
        }

        do {
            let shouldStopRegular = !unattended.running && initialized && (status != .idle || growthRunning)
            if unattended.running || !initialized || shouldStopRegular { try await stop(source: "직접 플레이") }
            // Quit during startup can leave an active intent even when no job is running.
            await unattended.stop(source: "직접 플레이")
            if let handle, await handle.running {
                try await handle.stop()
                while await handle.running { try await Task.sleep(for: .milliseconds(50)) }
            }
            messageTask?.cancel()
            handle = nil
            if !enabled {
                try ManualPlayGate.shared.disable()
                manualPlay = false
                manualPlaySaveFailed = false
            }
        } catch {
            logError(verbatim: "직접 플레이 전환을 마치지 못했습니다. " + error.localizedDescription)
        }
    }

    func setUnattendedBusy(_ busy: Bool) {
        status = busy ? .busy : .idle
    }

    func startUnattended(_ row: DailyTask) {
        guard !manualPlay, initialized, status == .idle else { return }
        unattended.begin(row, using: self)
    }

    func tryStartTasks(timerPermit: UInt64? = nil) async {
        let scheduled = timerPermit != nil
        if let timerPermit, (try? ManualPlayGate.shared.validate(timerPermit)) == nil { return }
        guard !manualPlay else { return }
        if scheduled && unattended.blocksTimer(profile: dailyTaskProfile) { return }

        guard status == .idle else { return }
        do {
            if !scheduled { try unattended.handBackToManual(profile: dailyTaskProfile) }
            logStore?.setDailyTasksDetailMode(.log)
            try await startTasks()
        } catch {
            let message = (error as NSError).userInfo[NSLocalizedDescriptionKey] as? String ?? String(describing: error)
            logError("StartTasksFailed: \(message)")
            let source = manualPlay ? "직접 플레이" : (scheduled ? "MAA 예약 실행" : "MAA 작업 준비")
            recordStop(task: "작업 대기열", source: source, reason: "시작 실패 · " + message,
                       lastStep: nil, recognition: nil)
            logInfo("CheckSettings")
        }
    }

    private func startTasks() async throws {
        status = .pending
        defer { handleEarlyReturn(backTo: .idle) }

        let permit = try ManualPlayGate.shared.permit()
        try await waitForInputResources()
        try ManualPlayGate.shared.validate(permit)
        settlement.prepare(profile: dailyTaskProfile)
        let queue = try tasks.filter(\.enabled).map { row in
            let task: MAATask
            switch row.task {
            case .roguelike(var config):
                try config.resolveStartOperator()
                try config.validateSamiInputs()
                task = .roguelike(config)
            case .mall(let config):
                task = .mall(try config.resolvingKoreanShopFilters())
            case .reclamation(var config):
                config.client_type = clientChannel
                task = .reclamation(try config.resolvingKoreanCraftTools())
            case .startup(var config):
                config.client_type = clientChannel
                task = .startup(config)
            case .closedown(var config):
                config.client_type = clientChannel
                task = .closedown(config)
            default:
                task = row.task
            }
            return DailyTask(id: row.id, task: task, enabled: true)
        }

        if touchMode == .MacPlayTools, queue.contains(where: { row in
            if case .startup(let config) = row.task { return config.start_game_enabled }
            return false
        }) {
            guard await startGame(client: clientChannel) else { throw MAAError.gameStartFailed }
            try ManualPlayGate.shared.validate(permit)
        }

        let handle = try await ensureHandle()
        for row in queue {
            let coreID = try await handle.appendTask(row.task)
            taskIDMap[coreID] = row.id
        }

        try await startPrepared(handle)
        logStore?.taskStartTime = .now
    }

    private func initScheduledDailyTaskTimer() {
        scheduledDailyTaskTimers = {
            guard let serializedString = serializedScheduledDailyTaskTimers else {
                return []
            }

            return JSONHelper.json(from: serializedString, of: [DailyTaskTimer].self) ?? []
        }()
        $scheduledDailyTaskTimers
            .sink { [weak self] value in
                guard let self else {
                    return
                }

                guard let jsonString = try? value.jsonString() else {
                    print("Skip saving $scheduledDailyTaskTimers. Failed to serialize daily task timer.")
                    return
                }

                guard jsonString != self.serializedScheduledDailyTaskTimers else {
                    return
                }

                self.serializedScheduledDailyTaskTimers = jsonString
            }
            .store(in: &cancellables)
    }

    func appendNewTaskTimer() {
        scheduledDailyTaskTimers.append(DailyTaskTimer(id: UUID(), hour: 9, minute: 0, isEnabled: false))
    }
}

// MARK: Copilot

extension MAAViewModel {
    func startCopilot(type: MAATaskType, params: String, permit: UInt64) async throws {
        try ManualPlayGate.shared.validate(permit)
        status = .pending
        defer { handleEarlyReturn(backTo: .idle) }

        let handle = try await ensureHandle()
        _ = try await handle.appendTask(type: type, params: params)
        try await startPrepared(handle)
    }
}

// MARK: Utility

extension MAAViewModel {
    func startGrowth(_ request: OperatorGrowthRequest) {
        guard !manualPlay, status == .idle, growthTask == nil, clientChannel == .YoStarKR else { return }
        status = .busy
        growthStopSource = nil
        growthStatus = "육성 목표를 확인합니다."
        growthTask = Task {
            var failure: String?
            var taskID: Int32?
            var lastStep: String?
            defer {
                growthHandle = nil
                growthTask = nil
                growthStopSource = nil
                status = .idle
            }
            do {
                try await waitForInputResources()
                let forms = KoreanOperatorNames.current.growthCandidates(request.name)
                guard let form = forms.count == 1 ? forms.first : forms.first(where: { $0.id == request.formID }) else {
                    throw GrowthError("대상 오퍼레이터와 분류를 확인하세요.")
                }
                let probe = try await MAAHandle(options: instanceOptions)
                _ = try await probe.appendTask(type: .OperProgress, params: request.params(form: form))
                let session = try await MAAHandle(options: instanceOptions)
                growthHandle = session
                try Task.checkCancellation()
                try await connect(session)
                try await OperatorGrowthSession.run(request, form: form, handle: session,
                                                    stageActivity: .init(channel: clientChannel, activities: stageActivity),
                                                    observe: { id, message in
                    taskID = id
                    if let message, let step = Self.completedRecognitionStep(message) { lastStep = step }
                }) { message in
                    self.growthStatus = message
                    self.logTrace(verbatim: message)
                }
                growthStatus = "육성 목표를 확인했습니다."
            } catch {
                if let growthHandle {
                    do {
                        try await growthHandle.stop()
                    } catch {
                        logTrace(verbatim: error.localizedDescription)
                    }
                }
                growthStatus = Task.isCancelled ? "육성을 중지했습니다." : "육성 중단 · " + error.localizedDescription
                failure = growthStatus
                logTrace(verbatim: growthStatus)
            }
            if growthStopSource != nil || failure != nil {
                var recognition: StopRecognition?
                if let taskID, let growthHandle {
                    recognition = await readStopRecognition(id: taskID, handle: growthHandle)
                }
                recordStop(task: "오퍼레이터 육성", source: growthStopSource ?? "MAA 육성 작업",
                           reason: failure ?? "작업 중지", lastStep: lastStep, recognition: recognition)
            }
        }
    }

    func recognizeRecruit() async throws {
        status = .pending
        defer { handleEarlyReturn(backTo: .idle) }

        guard let params = try? recruitConfig.params.jsonString() else {
            return
        }

        let handle = try await ensureHandle()
        _ = try await handle.appendTask(type: .Recruit, params: params)
        try await startPrepared(handle)
    }

    func recognizeDepot() async throws {
        status = .pending
        defer { handleEarlyReturn(backTo: .idle) }

        let handle = try await ensureHandle()
        _ = try await handle.appendTask(type: .Depot, params: "")
        try await startPrepared(handle)
    }

    func recognizeVideo(video url: URL) async throws {
        status = .pending
        defer { handleEarlyReturn(backTo: .idle) }

        let config = VideoRecognitionConfiguration(filename: url.path)
        guard let params = config.params else {
            return
        }

        let handle = try await ensureHandle(requireConnect: false)
        _ = try await handle.appendTask(type: .VideoRecognition, params: params)
        try await startPrepared(handle)
    }

    func recognizeOperBox() async throws {
        status = .pending
        defer { handleEarlyReturn(backTo: .idle) }

        let handle = try await ensureHandle()
        _ = try await handle.appendTask(type: .OperBox, params: "")
        try await startPrepared(handle)
    }

    func gachaPoll(once: Bool) async throws {
        status = .pending
        defer { handleEarlyReturn(backTo: .idle) }

        let handle = try await ensureHandle()

        let name = once ? "GachaOnce" : "GachaTenTimes"
        let params = ["task_names": [name]]
        let data = try JSONSerialization.data(withJSONObject: params)
        let string = String(data: data, encoding: .utf8)

        _ = try await handle.appendTask(type: .Custom, params: string ?? "")
        try await startPrepared(handle)
    }

    func miniGame(name: String, params: Any? = nil) async throws {
        status = .pending
        defer { handleEarlyReturn(backTo: .idle) }

        let handle = try await ensureHandle()

        let taskParams: [String: Any?]
        if name == "StrongholdProtocol" {
            taskParams = (params as? [String: Any]) ?? [:]
        } else {
            taskParams = ["task_names": [name], "params": params]
        }

        let data = try JSONSerialization.data(withJSONObject: taskParams)
        let string = String(data: data, encoding: .utf8)

        if name == "StrongholdProtocol" {
            _ = try await handle.appendTask(type: .StrongholdProtocol, params: string ?? "")
        } else {
            _ = try await handle.appendTask(type: .Custom, params: string ?? "")
        }

        try await startPrepared(handle)
    }
}

// MARK: - Prevent Sleep

extension MAAViewModel {
    func switchAwakeGuard(_ newValue: Status) {
        switch newValue {
        case .busy, .pending:
            wakeupSystem()
            enableAwake()
        case .idle:
            disableAwake()
        }
    }

    // wakes the system from asleep
    private func wakeupSystem() {
        guard wakeupAssertionID == nil else { return }
        var assertionID: IOPMAssertionID = 0
        let name = "MAA is starting up, waking up the system"
        let result = IOPMAssertionDeclareUserActivity(name as CFString, kIOPMUserActiveLocal, &assertionID)
        if result == kIOReturnSuccess {
            wakeupAssertionID = assertionID
        }
    }

    // keeps the system from sleeping during tasks
    private func enableAwake() {
        guard awakeAssertionID == nil else { return }
        var assertionID: IOPMAssertionID = 0
        let name = "MAA is running; sleep is diabled."
        let properties =
            [
                kIOPMAssertionTypeKey: kIOPMAssertionTypeNoDisplaySleep as CFString,
                kIOPMAssertionNameKey: name as CFString,
                kIOPMAssertionLevelKey: UInt32(kIOPMAssertionLevelOn),
            ] as [String: Any]
        let result = IOPMAssertionCreateWithProperties(properties as CFDictionary, &assertionID)
        if result == kIOReturnSuccess {
            awakeAssertionID = assertionID
        }
    }

    private nonisolated static func releaseAssertion(_ assertionID: IOPMAssertionID?) {
        if let assertionID {
            let result = IOPMAssertionRelease(assertionID)
            if result != kIOReturnSuccess {
                // TODO: Replace with OSLog
                print("Failed to release PM assertion (\(result))")
            }
        }
    }

    private func disableAwake() {
        Self.releaseAssertion(awakeAssertionID)
        Self.releaseAssertion(wakeupAssertionID)
        self.awakeAssertionID = nil
        self.wakeupAssertionID = nil
    }
}

// MARK: - MaaTools Client

extension MAAViewModel {
    func startGame(client: MAAClientChannel) async -> Bool {
        guard !manualPlay else { return false }
        let appBundle = URL(fileURLWithPath: "/Users")
            .appendingPathComponent(NSUserName())
            .appendingPathComponent("Library")
            .appendingPathComponent("Containers")
            .appendingPathComponent("io.playcover.PlayCover")
            .appendingPathComponent("Applications")
            .appendingPathComponent(client.appBundleID)
            .appendingPathExtension("app")

        do {
            try await NSWorkspace.shared.openApplication(at: appBundle, configuration: .init())
            let client = await MaaToolClient(address: connectionAddress)
            return client != nil
        } catch {
            let nsError = error as NSError
            if nsError.domain == NSCocoaErrorDomain, nsError.code == 260 {
                await logError("无法找到游戏文件: \(client.appBundleID)")
            }
            return false
        }
    }

    func stopGame() async throws {
        let permit = try ManualPlayGate.shared.permit()
        guard let client = await MaaToolClient(address: connectionAddress) else { return }
        try ManualPlayGate.shared.validate(permit)
        try await client.terminate()
    }
}

extension MAAViewModel {
    private func observeStop(_ message: MaaMessage, from handle: MAAHandle) async {
        let id: Int32? = try? message.details["taskid"]
        let what: String? = try? message.details["what"]
        if let failure = lastFailedRecordID {
            let status: String?
            switch message.code {
            case .TaskChainStart:
                let task: String = (try? message.details["taskchain"]) ?? ""
                status = "다음 작업 시작 · " + task
            case .AllTasksCompleted: status = "작업 큐 종료"
            case .TaskChainStopped: status = "작업 큐 중지"
            default: status = nil
            }
            if let status {
                do { try stopHistory.noteQueue(after: failure, status: status) }
                catch { logWarn(verbatim: "후속 작업 기록을 저장하지 못했습니다. " + error.localizedDescription) }
                lastFailedRecordID = nil
            }
        }
        if message.code == .TaskChainStart, let id {
            observedTaskID = id
            observedTaskName = (try? message.details["taskchain"]) ?? ""
            recordedNormalTaskID = nil
            observedStopReason = nil
            lastCompletedStep = nil
            return
        }
        guard let activeID = observedTaskID else { return }
        if let reason = message.coreStopReason {
            requestedStopSource = "MAA 본체"
            observedStopReason = reason
        }
        if message.code == .AllTasksCompleted {
            observedTaskID = nil
            return
        }
        guard id == activeID || (id == nil && message.code == .TaskChainStopped) else { return }
        switch message.code {
        case .SubTaskCompleted:
            if let step = Self.completedRecognitionStep(message) { lastCompletedStep = step }
        case .SubTaskExtraInfo where what == "RA4SettlementConfirmed" || what == "RA4SettlementUnconfirmed":
            requestedStopSource = "정산 후 종료"
            observedStopReason = what == "RA4SettlementConfirmed" ? "RA-4 정산 확인" : "RA-4 정산 미확인"
        case .TaskChainError:
            let reason: String = (try? message.details["details"]["error"]) ?? "작업 실패"
            await finishObservedStop(id: activeID, handle: handle, reason: reason, source: "MAA 본체", taskFailed: true)
        case .TaskChainStopped:
            await finishObservedStop(id: activeID, handle: handle, reason: observedStopReason ?? "작업 중지",
                                     source: requestedStopSource ?? "요청 주체 미확인")
        default:
            break
        }
    }

    static func completedRecognitionStep(_ message: MaaMessage) -> String? {
        guard message.code == .SubTaskCompleted,
              let task: String = try? message.details["details"]["task"],
              let algorithm: String = try? message.details["details"]["algorithm"],
              algorithm != "JustReturn" else { return nil }
        return task
    }

    private func finishObservedStop(id: Int32, handle: MAAHandle, reason: String, source: String, taskFailed: Bool = false) async {
        guard observedTaskID == id else { return }
        observedTaskID = nil
        requestedStopSource = nil
        let task = observedTaskName
        let step = lastCompletedStep
        let recognition = await readStopRecognition(id: id, handle: handle)
        if let record = recordStop(task: task, source: source, reason: reason, lastStep: step,
                                   recognition: recognition, taskFailed: taskFailed) {
            recordedNormalTaskID = id
            if taskFailed { lastFailedRecordID = record }
        }
    }

    func readStopRecognition(id: Int32, handle: MAAHandle) async -> StopRecognition? {
        do { return try await handle.recognitionEvidence(taskID: id) }
        catch {
            logWarn(verbatim: "마지막 인식 화면을 읽지 못했습니다. " + error.localizedDescription)
            return nil
        }
    }

    @discardableResult
    func recordStop(task: String, source: String, reason: String, lastStep: String?, recognition: StopRecognition?,
                    taskFailed: Bool = false) -> UUID? {
        let record = StopRecord(task: task, source: source, reason: reason, lastStep: lastStep, recognition: recognition,
                                queueAfterFailure: taskFailed ? "다른 작업이 이어질 수 있습니다." : nil)
        do {
            try stopHistory.append(record)
            let title = taskFailed ? "작업 실패" : "정지됨"
            logStore?.appendLog(.init(date: record.date, content: "\(title) · \(task) · \(reason)",
                                      color: taskFailed ? .error : .info, stopRecordID: record.id))
            return record.id
        } catch {
            logError(verbatim: "중지 기록을 저장하지 못했습니다. " + error.localizedDescription)
            return nil
        }
    }
}
