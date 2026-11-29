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
