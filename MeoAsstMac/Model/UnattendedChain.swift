import Darwin
import Foundation

// A single Core handle may still deliver messages from a previous operation.
struct UnattendedChain {
    enum Event {
        case disconnect, protectedScreen, stopped, error, completed, queueFinished, activity
    }

    enum Decision: Equatable {
        case wait, activity, retryConnection, block, stop, finish(Bool)
    }

    let taskID: Int32
    private var result: Bool?

    init(taskID: Int32) { self.taskID = taskID }

    mutating func receive(_ event: Event, id: Int32?) -> Decision {
        if event == .disconnect { return .retryConnection }
        guard id == taskID else { return .wait }
        switch event {
        case .disconnect: return .retryConnection
        case .protectedScreen: return .block
        case .stopped: return .stop
        case .error: result = false
        case .completed:
            if result == nil { result = true }
        case .queueFinished: return .finish(result == true)
        case .activity: return .activity
        }
        return .wait
    }
}

enum UnattendedMode: String, Codable {
    case mizuki = "Mizuki"
    case ra4 = "RA4"
}

enum UnattendedFailure: String, Error {
    case protectedScreen, unknownScreen, configuration, startup, connection, noProgress, retryLimit
    var retryable: Bool { [.startup, .connection, .noProgress].contains(self) }
}

struct UnattendedIntent<Row: Codable & Equatable>: Codable {
    var version = 1
    var id = UUID()
    var active = true
    let mode: UnattendedMode
    let row: Row
    let profile: String
    let address: String
    var attempts = 0
    var starts = 0
    var progressID = UUID()
    var lastMilestone: String?
    var settlementStop: Bool?
    var wakeSignalVersion: Int?

    mutating func recordProgress(task: String, completed: Bool, what: String, stageName: String?) -> Bool {
        let milestone: String
        switch (mode, what, task) {
        case (.mizuki, "StageInfo", _) where stageName?.isEmpty == false: milestone = "battle:" + (stageName ?? "")
        case (.mizuki, "RoguelikeSettlement", _): milestone = "settlement"
        case (.mizuki, _, "GetDropLeave") where completed: milestone = "rewards"
        case (.ra4, _, "RA4-DeployGatheringBasePrompt") where completed: milestone = "construction"
        case (.ra4, _, "RA4-ContinueAfterSettlement") where completed: milestone = "settlement"
        default: return false
        }
        guard milestone != lastMilestone else { return false }
        lastMilestone = milestone
        progressID = UUID()
        attempts = 0
        return true
    }

    func matches(row current: Row?, mode supported: UnattendedMode?, profile currentProfile: String, address currentAddress: String) -> Bool {
        version == 1 && active && mode == supported && row == current && profile == currentProfile
            && address == currentAddress && (0...2).contains(attempts) && starts >= 0
    }

    mutating func chargeRetry() -> Bool {
        guard active, (0..<2).contains(attempts) else { return false }
        attempts += 1
        return true
    }

    func shouldDisarm(systemLogout: Bool) -> Bool { active && !systemLogout }
}

struct UnattendedSignals {
    struct Wake: Codable {
        var version = 1
        let id: UUID
        let progressID: UUID
        let mode: UnattendedMode
        var active = true
    }

    let directory: URL

    static func currentUser() throws -> Self {
        // Foundation returns the sandbox container even for the current account's named home.
        var entry = passwd()
        var result: UnsafeMutablePointer<passwd>?
        var buffer = [CChar](repeating: 0, count: max(16384, sysconf(_SC_GETPW_R_SIZE_MAX)))
        let home = try buffer.withUnsafeMutableBufferPointer { bytes -> String in
            guard let base = bytes.baseAddress else { throw CocoaError(.fileReadUnknown) }
            let status = getpwuid_r(getuid(), &entry, base, bytes.count, &result)
            guard status == 0, result != nil, let path = entry.pw_dir else { throw CocoaError(.fileReadUnknown) }
            return String(cString: path)
        }
        return Self(directory: URL(fileURLWithPath: home, isDirectory: true)
            .appendingPathComponent("Library/Application Support/MAA-unattended-signals", isDirectory: true))
    }

    var manualMarker: URL { directory.appendingPathComponent("manual-play.lock") }
    func blockManualPlay() throws {
        try ensureDirectory()
        try Data().write(to: manualMarker, options: .atomic)
    }

    private var wake: URL { directory.appendingPathComponent("wake.json") }

    func disarm(then persist: () throws -> Void = {}) throws {
        let status = unlink(wake.path)
        let error = errno
        // An unavailable host directory must not keep the private session active.
        try persist()
        if status != 0 && error != ENOENT { throw POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO) }
    }

    func permits<Row>(_ session: UnattendedIntent<Row>) throws -> Bool {
        guard session.wakeSignalVersion == nil || session.wakeSignalVersion == 1 else { return false }
        do {
            let saved = try JSONDecoder().decode(Wake.self, from: Data(contentsOf: wake))
            return saved.active && saved.version == 1 && saved.id == session.id && saved.mode == session.mode
        } catch CocoaError.fileReadNoSuchFile { return session.wakeSignalVersion == nil }
    }

    private func ensureDirectory() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    func write<T: Encodable>(_ value: T, to name: String) throws {
        try ensureDirectory()
        try JSONEncoder().encode(value).write(to: directory.appendingPathComponent(name), options: .atomic)
    }

    func save<Row>(_ session: UnattendedIntent<Row>, manualPlay: Bool, persist: () throws -> Void) throws {
        let mayWake = session.active && session.settlementStop != true && !manualPlay
        // A stop must survive a crash between the public signal and the private session write.
        guard mayWake else {
            if session.wakeSignalVersion == nil {
                // Legacy sessions interpret a missing wake file as first-time migration.
                let revoked = Wake(id: session.id, progressID: session.progressID, mode: session.mode, active: false)
                let published = Result { try write(revoked, to: "wake.json") }
                try persist()
                try published.get()
            } else {
                try disarm(then: persist)
            }
            return
        }
        try persist()
        try write(Wake(id: session.id, progressID: session.progressID, mode: session.mode), to: "wake.json")
    }
}

@MainActor
enum UnattendedPreparation {
    static func connect(hostRunning: Bool, openHost: () async throws -> Void, connectADB: () async throws -> Void,
                        retry: () async throws -> Bool) async throws {
        if !hostRunning { try await openHost() }
        while true {
            try Task.checkCancellation()
            do { try await connectADB(); return }
            catch is CancellationError { throw CancellationError() }
            catch UnattendedFailure.configuration { throw UnattendedFailure.configuration }
            catch {
                if try await !retry() { throw UnattendedFailure.connection }
            }
        }
    }

    static func prepare(mode: UnattendedMode, foreground: () async throws -> Bool,
                        probe: (String) async throws -> Bool,
                        startGame: (Bool) async throws -> Bool,
                        waitForBattle: () async throws -> Void) async throws {
        let gameVisible = try await foreground()
        // A native read-only probe also verifies that the core supports guarded input.
        var ready = try await probe(mode.rawValue)
        if gameVisible && !ready, try await probe("Battle") {
            var consecutiveUnknown = 0
            for _ in 0..<180 {
                try await waitForBattle()
                ready = try await probe(mode.rawValue)
                if ready { break }
                if try await probe("Battle") {
                    consecutiveUnknown = 0
                } else {
                    // Battle results can take two more 10-second samples to reach the target.
                    consecutiveUnknown += 1
                    if consecutiveUnknown == 3 { break }
                }
            }
            guard ready else { throw UnattendedFailure.unknownScreen }
        }
        if !gameVisible || !ready {
            if gameVisible, try await !probe("Title") { throw UnattendedFailure.unknownScreen }
            guard try await startGame(!gameVisible) else { throw UnattendedFailure.startup }
            guard try await probe(mode.rawValue) else { throw UnattendedFailure.unknownScreen }
        }
    }
}

struct SettlementTimerHolds {
    let file: URL

    func profiles() throws -> Set<String> {
        do { return try JSONDecoder().decode(Set<String>.self, from: Data(contentsOf: file)) }
        catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError { return [] }
    }

    func set(_ held: Bool, profile: String) throws {
        var values = try profiles()
        guard values.contains(profile) != held else { return }
        if held { values.insert(profile) } else { values.remove(profile) }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(values).write(to: file, options: .atomic)
    }
}
