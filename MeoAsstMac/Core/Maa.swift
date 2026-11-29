//
//  Maa.swift
//  MeoAsstMac
//
//  Created by hguandl on 9/10/2022.
//

import CoreGraphics
import Foundation
import JBirdCore
import MaaCore
import OSLog

private let logger = Logger(subsystem: "plus.maa.swift", category: "MAAHandle")

actor MAAProvider {
    static let shared = MAAProvider()
    private init() {}

    func loadResource(path: String) throws {
        guard AsstLoadResource(path).isTrue else {
            throw MaaCoreError.loadResourceFailed
        }
    }

    func setStaticOption(key: AsstStaticOptionKey, value: String) throws {
        guard AsstSetStaticOption(key, value).isTrue else {
            throw MaaCoreError.setStaticOptionFailed
        }
    }

    func setUserDirectory(path: String) throws {
        guard AsstSetUserDir(path).isTrue else {
            throw MaaCoreError.setUserDirectoryFailed
        }
    }

    func mapLevelCode(matching key: String) -> String? {
        let mapLevelKey = key.withCString {
            AsstGetMapLevelKey($0)
        }
        guard let code = mapLevelKey.code else {
            return nil
        }
        return String(cString: code)
    }

    func itemName(for id: String) -> String {
        let name = id.withCString {
            AsstGetItemName($0)
        }
        guard let name else { return "" }
        return String(cString: name)
    }
}

extension MAAProvider {
    func itemNames<S: Sequence<String>>(for ids: S) -> [String: String] {
        ids.reduce(into: [:]) { partialResult, id in
            partialResult[id] = itemName(for: id)
        }
    }
}

actor MAAHandle {
    private nonisolated(unsafe) var handle: AsstHandle!
    private let inputPermit: UInt64

    nonisolated let messages: AsyncStream<MaaMessage>
    private let continuation: AsyncStream<MaaMessage>.Continuation
    private var pendingCalls = [AsstAsyncCallId: CheckedContinuation<JSON, Error>]()

    init(options: MAAInstanceOptions = [:]) async throws {
        inputPermit = try ManualPlayGate.shared.permit()
        (messages, continuation) = AsyncStream<MaaMessage>.makeStream()

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        handle = AsstCreateEx(
            { msg, details, context in
                let data = details.map { Data(bytes: $0, count: strlen($0)) } ?? Data()
                let handle = Unmanaged<MAAHandle>.fromOpaque(context!).takeUnretainedValue()
                handle.process(msg: msg, details: data)
            }, selfPtr)

        try apply(options: options)
    }

    /// 应用实例选项（触控模式、AdbLite 等）。可在实例创建后随时调用，核心在下次连接时生效。
    func apply(options: MAAInstanceOptions) throws {
        for (key, value) in options {
            let success = AsstSetInstanceOption(handle, key.rawValue, value)
            guard success.isTrue else {
                throw MaaCoreError.setInstanceOptionFailed
            }
        }
    }

    deinit {
        AsstDestroy(handle)
        pendingCalls.forEach { $1.resume(throwing: CancellationError()) }
        continuation.finish()
    }

    private nonisolated func process(msg: AsstId, details: Data) {
        let info: JSON
        do {
            info = try JSON(details)
        } catch {
            logger.error("Failed to parse details: \(error)")
            return
        }
        if msg == 4 {
            // AsyncCallInfo
            let callID: AsstAsyncCallId
            do {
                callID = try info["async_call_id"]
            } catch {
                logger.error("Invalid `async_call_id` in AsyncCallInfo: \(info)")
                return
            }
            Task {
                await resumeCall(for: callID, info: info)
            }
            return
        }
        continuation.yield(.init(code: Int(msg), details: info))
    }

    private func resumeCall(for id: AsstAsyncCallId, info: JSON) {
        guard let continuation = pendingCalls.removeValue(forKey: id) else {
            logger.error("No pending call with ID: \(id)")
            return
        }
        continuation.resume(returning: info)
    }

    private func expireCall(_ id: AsstAsyncCallId) {
        pendingCalls.removeValue(forKey: id)?.resume(throwing: MaaCoreError.asyncCallFailed)
    }

    private func waitFor(_ call: @autoclosure () throws -> AsstAsyncCallId, timeout: Duration? = nil) async throws -> JSON {
        try await withCheckedThrowingContinuation { continuation in
            let callID: AsstAsyncCallId
            do { callID = try call() }
            catch {
                continuation.resume(throwing: error)
                return
            }
            guard callID != 0 else {
                continuation.resume(throwing: MaaCoreError.asyncCallFailed)
                return
            }
            guard !pendingCalls.keys.contains(callID) else {
                fatalError("Duplicated pending calls")
            }
            pendingCalls[callID] = continuation
            if let timeout {
                Task { [weak self] in
                    try await Task.sleep(for: timeout)
                    await self?.expireCall(callID)
                }
            }
        }
    }

    func requestSettlementStop(taskID: Int32) -> Bool {
        AsstSetTaskParams(handle, taskID, #"{"stop_after_settlement":true}"#).isTrue
    }

    func appendTask(type: MAATaskType, params: String) throws -> Int32 {
        let taskID = AsstAppendTask(handle, type.rawValue, params)
        if taskID == 0 {
            throw MaaCoreError.appendTaskFailed
        } else {
            return taskID
        }
    }

    func connect(adbPath: String, address: String, profile: String, timeout: Duration? = nil) async throws {
        let info = try await waitFor(try ManualPlayGate.shared.withPermit(inputPermit) {
            AsstAsyncConnect(handle, adbPath, address, profile, 0)
        }, timeout: timeout)

        guard try info["details"]["ret"] else {
            throw MaaCoreError.connectFailed
        }
    }

    func start() throws {
        let started = try ManualPlayGate.shared.withPermit(inputPermit) { AsstStart(handle).isTrue }
        guard started else {
            throw MaaCoreError.startFailed
        }
    }

    func stop() throws {
        guard AsstStop(handle).isTrue else {
            throw MaaCoreError.stopFailed
        }
    }

    func getImage() throws -> CGImage {
        let size = 1280 * 720 * 3
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: size)

        if AsstGetImage(handle, buffer, AsstSize(size)) == AsstGetNullSize() {
            throw MaaCoreError.getImageFailed
        }

        let data = Data(bytesNoCopy: buffer, count: size, deallocator: .free)
        guard let provider = CGDataProvider(data: data as CFData),
            let image = CGImage(
                pngDataProviderSource: provider, decode: nil,
                shouldInterpolate: false, intent: .defaultIntent)
        else {
            throw MaaCoreError.getImageFailed
        }

        return image
    }

    func recognitionEvidence(taskID: Int32) throws -> StopRecognition? {
        var bytes = Data(count: 1024 * 1024)
        for _ in 0..<2 {
            let size = bytes.withUnsafeMutableBytes { buffer in
                AsstGetRecognitionEvidence(handle, taskID, buffer.baseAddress, AsstSize(buffer.count))
            }
            if size == 0 { return nil }
            guard size <= 16 * 1024 * 1024 else { throw MaaCoreError.getImageFailed }
            if size <= bytes.count {
                bytes.removeLast(bytes.count - Int(size))
                return try StopRecognition(packet: bytes, taskID: taskID)
            }
            bytes = Data(count: Int(size))
        }
        throw MaaCoreError.getImageFailed
    }

    func freshScreenHash() async throws -> Int {
        let info = try await waitFor(AsstAsyncScreencap(handle, 0), timeout: .seconds(10))
        guard try info["details"]["ret"] else { throw MaaCoreError.getImageFailed }
        var bytes = [UInt8](repeating: 0, count: 8 * 1024 * 1024)
        let count = bytes.withUnsafeMutableBytes { buffer in
            AsstGetImage(handle, buffer.baseAddress, AsstSize(buffer.count))
        }
        guard count > 0, count <= bytes.count else { throw MaaCoreError.getImageFailed }
        return bytes.prefix(Int(count)).hashValue
    }

    var connected: Bool {
        AsstConnected(handle).isTrue
    }

    var running: Bool {
        AsstRunning(handle).isTrue
    }
}

enum MAATaskType: String {
    case StartUp
    case UnattendedProbe
    case CloseDown
    case Fight
    case Recruit
    case Infrast
    case Mall
    case Award
    case SwitchTheme
    case Roguelike
    case Copilot
    case SSSCopilot
    case ParadoxCopilot
    case Depot
    case OperBox
    case OperProgress
    case Reclamation
    case StrongholdProtocol
    case Custom
    case VideoRecognition
}

enum MaaCoreError: Error {
    case loadResourceFailed
    case setStaticOptionFailed
    case setUserDirectoryFailed
    case setInstanceOptionFailed
    case appendTaskFailed
    case startFailed
    case stopFailed
    case connectFailed
    case getImageFailed
    case asyncCallFailed
}

enum MAAInstanceOptionKey: Int32 {
    case Invalid = 0
    case TouchMode = 2
    case DeploymentWithPause = 3
    case AdbLiteEnabled = 4
    case KillAdbOnExit = 5
    case LocalRecognitionEvidence = 1001
}

typealias MAAInstanceOptions = [MAAInstanceOptionKey: String]

extension Notification.Name {
    static let MAAPreventSystemSleepingChanged = Notification.Name("MAAPreventSystemSleepingChanged")
}

extension AsstBool {
    fileprivate var isTrue: Bool { self != 0 }
}

struct MAAResourceVersion: Codable {
    let activity: MAAResourceActivity
    let gacha: MAAResourceGacha
    let last_updated: String
}

struct MAAResourceActivity: Codable {
    let name: String
    let time: Date
}

struct MAAResourceGacha: Codable {
    let pool: String
    let time: Date
}

extension MAAResourceVersion {
    var title: String {
        if activity.time >= gacha.time {
            return activity.name
        } else {
            return gacha.pool
        }
    }
}

struct MAAStageActivity: Decodable, Hashable {
    let miniGame: [MiniGame]
    let resourceCollection: ResourceWindow?

    struct ResourceWindow: Decodable, Hashable {
        private let UtcStartTime: String?
        private let UtcExpireTime: String?
        private let TimeZone: Int?

        func contains(_ date: Date) -> Bool {
            guard let UtcStartTime, let UtcExpireTime,
                  let zone = Foundation.TimeZone(secondsFromGMT: (TimeZone ?? 0) * 3600) else { return false }
            let parser = DateFormatter()
            parser.locale = Locale(identifier: "en_US_POSIX")
            parser.timeZone = zone
            parser.dateFormat = "yyyy/MM/dd HH:mm:ss"
            guard let start = parser.date(from: UtcStartTime), let end = parser.date(from: UtcExpireTime) else { return false }
            return start <= date && date < end
        }
    }

    struct MiniGame: Decodable, Hashable {
        let Display: String?
        let DisplayKey: String?
        let Value: String
        let Tip: String?
        let TipKey: String?
        let MinimumRequired: String?
        private let UtcStartTime: String?
        private let UtcExpireTime: String?
        private let TimeZone: Double?
    }
}

extension MAAStageActivity.MiniGame {
    var startTime: Date {
        if let value = UtcStartTime, let date = try? dateParser?.parse(value) {
            return date
        } else {
            return .distantPast
        }
    }

    var expireTime: Date {
        if let value = UtcExpireTime, let date = try? dateParser?.parse(value) {
            return date
        } else {
            return .distantFuture
        }
    }

    private var dateParser: Date.ParseStrategy? {
        guard let TimeZone else { return nil }
        return .init(
            format:
                "\(year: .defaultDigits)/\(month: .twoDigits)/\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits)",
            timeZone: .init(secondsFromGMT: Int(TimeZone * 3600))!)
    }
}
