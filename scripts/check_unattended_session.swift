import Foundation

@main
struct CheckUnattendedSession {
    @MainActor static func main() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let holds = SettlementTimerHolds(file: dir.appendingPathComponent("holds.json"))
        try holds.set(true, profile: "A")
        try holds.set(true, profile: "B")
        try holds.set(false, profile: "B")
        let restoredHolds = try SettlementTimerHolds(file: holds.file).profiles()
        precondition(restoredHolds == ["A"])
        try Data("broken".utf8).write(to: holds.file)
        do { _ = try holds.profiles(); fatalError("invalid hold decoded") } catch {}
        var chain = UnattendedChain(taskID: 7)
        precondition(chain.receive(.completed, id: 5) == .wait)
        precondition(chain.receive(.queueFinished, id: 5) == .wait)
        precondition(chain.receive(.protectedScreen, id: 5) == .wait)
        precondition(chain.receive(.activity, id: 7) == .activity)
        precondition(chain.receive(.error, id: 7) == .wait)
        precondition(chain.receive(.completed, id: 7) == .wait)
        precondition(chain.receive(.queueFinished, id: 7) == .finish(false))
        chain = UnattendedChain(taskID: 9)
        precondition(chain.receive(.queueFinished, id: 9) == .finish(false))
        precondition(chain.receive(.completed, id: 9) == .wait)
        precondition(chain.receive(.queueFinished, id: 9) == .finish(true))
        precondition(chain.receive(.disconnect, id: nil) == .retryConnection)
        precondition(chain.receive(.stopped, id: 9) == .stop)
        precondition(chain.receive(.protectedScreen, id: 9) == .block)
        var intent = UnattendedIntent(mode: .mizuki, row: "selected-row", profile: "Default", address: "127.0.0.1:5555")
        func matches(_ saved: UnattendedIntent<String>, row: String?, mode: UnattendedMode?) -> Bool {
            saved.matches(row: row, mode: mode, profile: "Default", address: "127.0.0.1:5555")
        }
        precondition(intent.chargeRetry() && intent.attempts == 1)
        let restored = try JSONDecoder().decode(UnattendedIntent<String>.self, from: JSONEncoder().encode(intent))
        precondition(restored.id == intent.id && restored.attempts == 1)
        precondition(matches(restored, row: "selected-row", mode: .mizuki))
        precondition(!matches(restored, row: "changed-row", mode: .mizuki))
        precondition(!matches(restored, row: "selected-row", mode: .ra4))
        precondition(!matches(restored, row: nil, mode: nil))
        precondition(intent.chargeRetry() && !intent.chargeRetry())
        precondition(intent.shouldDisarm(systemLogout: false) && !intent.shouldDisarm(systemLogout: true))
        intent.active = false
        precondition(!matches(intent, row: "selected-row", mode: .mizuki))

        let signals = UnattendedSignals(directory: dir.appendingPathComponent("signals"))
        let wakeFile = signals.directory.appendingPathComponent("wake.json")
        func canRestore(_ value: UnattendedIntent<String>) throws -> Bool { try signals.permits(value) }
        var waking = UnattendedIntent(mode: .mizuki, row: "private-row", profile: "private-profile", address: "private-address")
        let canMigrate = try canRestore(waking)
        precondition(canMigrate)
        waking.active = false
        do {
            try signals.save(waking, manualPlay: false) { throw CocoaError(.fileWriteUnknown) }
            fatalError("lost early legacy stop")
        } catch CocoaError.fileWriteUnknown {}
        waking.active = true
        let revokedLegacy = try canRestore(waking)
        precondition(!revokedLegacy)
        try signals.disarm()
        waking.wakeSignalVersion = 1
        let missing = try canRestore(waking)
        precondition(!missing)
        do {
            try signals.save(waking, manualPlay: false) { throw CocoaError(.fileWriteUnknown) }
            fatalError("published before private save")
        } catch CocoaError.fileWriteUnknown {}
        precondition(!FileManager.default.fileExists(atPath: wakeFile.path))
        try signals.save(waking, manualPlay: false) {}
        let payload = try JSONSerialization.jsonObject(with: Data(contentsOf: wakeFile)) as! [String: Any]
        precondition(Set(payload.keys) == ["id", "mode", "progressID", "version", "active"])
        let matchesWake = try canRestore(waking)
        precondition(matchesWake)
        var different = waking
        different.id = UUID()
        let mismatched = try canRestore(different)
        precondition(!mismatched)
        waking.settlementStop = true
        do {
            try signals.save(waking, manualPlay: false) {
                precondition(!FileManager.default.fileExists(atPath: wakeFile.path))
                throw CocoaError(.fileWriteUnknown)
            }
            fatalError("ignored private write failure")
        } catch CocoaError.fileWriteUnknown {}
        waking.settlementStop = false
        let afterInterruptedStop = try canRestore(waking)
        precondition(!afterInterruptedStop)
        try signals.save(waking, manualPlay: true) {}
        precondition(!FileManager.default.fileExists(atPath: wakeFile.path))
        try signals.save(waking, manualPlay: false) {}
        waking.active = false
        try signals.save(waking, manualPlay: false) {}
        precondition(!FileManager.default.fileExists(atPath: wakeFile.path))

        try FileManager.default.createDirectory(at: wakeFile, withIntermediateDirectories: false)
        var savedStop = false
        do {
            try signals.save(waking, manualPlay: false) { savedStop = true }
            fatalError("ignored inaccessible wake file")
        } catch is POSIXError {}
        precondition(savedStop)

        var ra = UnattendedIntent(mode: .ra4, row: "ra", profile: "Default", address: "127.0.0.1:5555")
        precondition(ra.recordProgress(task: "RA4-DeployGatheringBasePrompt", completed: true, what: "", stageName: nil))
        precondition(ra.chargeRetry())
        let progress = ra.progressID
        for _ in 0..<20 {
            for node in ["RA4-StartConstruction", "RA4-DeployGatheringBasePrompt", "RA4-FinishConstruction"] {
                precondition(!ra.recordProgress(task: node, completed: true, what: "", stageName: nil))
            }
        }
        precondition(ra.attempts == 1 && ra.progressID == progress)
        precondition(ra.recordProgress(task: "RA4-ContinueAfterSettlement", completed: true, what: "", stageName: nil))
        precondition(ra.attempts == 0 && ra.progressID != progress)
        var mizuki = restored
        precondition(!mizuki.recordProgress(task: "", completed: false, what: "RoguelikeCombatEnd", stageName: nil))
        precondition(mizuki.recordProgress(task: "", completed: false, what: "StageInfo", stageName: "巢穴"))
        precondition(!mizuki.recordProgress(task: "", completed: false, what: "StageInfo", stageName: "巢穴"))

        var hostOpens = 0
        var connections = 0
        try await UnattendedPreparation.connect(hostRunning: false, openHost: { hostOpens += 1 }, connectADB: {
            connections += 1
            if connections == 1 { throw UnattendedFailure.connection }
        }, retry: { true })
        precondition(hostOpens == 1 && connections == 2)
        do {
            try await UnattendedPreparation.connect(hostRunning: true, openHost: { fatalError() },
                connectADB: { throw UnattendedFailure.connection }, retry: { false })
            fatalError("accepted broken connection")
        } catch UnattendedFailure.connection {}

        for mode in [UnattendedMode.mizuki, .ra4] {
            var starts: [Bool] = []
            var ready = false
            try await UnattendedPreparation.prepare(mode: mode, foreground: { false }, probe: { $0 == mode.rawValue && ready },
                startGame: { starts.append($0); ready = true; return true }, waitForBattle: { fatalError() })
            precondition(starts == [true])
            try await UnattendedPreparation.prepare(mode: mode, foreground: { true }, probe: { $0 == mode.rawValue },
                startGame: { _ in fatalError("started an active game") }, waitForBattle: { fatalError() })
            ready = false
            try await UnattendedPreparation.prepare(mode: mode, foreground: { true },
                probe: { $0 == "Battle" || ($0 == mode.rawValue && ready) },
                startGame: { _ in fatalError("started during battle") }, waitForBattle: { ready = true })
            var sample = 0
            func observeBattle(_ screens: [String], cancelAt: Int? = nil) async throws {
                sample = 0
                try await UnattendedPreparation.prepare(mode: mode, foreground: { true }, probe: { name in
                    if screens[sample] == "Protected" { throw UnattendedFailure.protectedScreen }
                    return screens[sample] == name
                }, startGame: { _ in fatalError("sent input during battle transition") }, waitForBattle: {
                    sample += 1
                    if sample == cancelAt { throw CancellationError() }
                    precondition(screens.indices.contains(sample), "waited past the last sample")
                })
            }
            try await observeBattle(["Battle", "Unknown", "Unknown", mode.rawValue])
            precondition(sample == 3)
            try await observeBattle(["Battle", "Unknown", "Battle", "Unknown", "Unknown", mode.rawValue])
            precondition(sample == 5)
            do {
                try await observeBattle(["Battle", "Unknown", "Unknown", "Title"])
                fatalError("accepted an unconfirmed battle transition")
            } catch UnattendedFailure.unknownScreen { precondition(sample == 3) }
            do {
                try await observeBattle(["Battle", "Unknown", "Protected"])
                fatalError("accepted a protected battle transition")
            } catch UnattendedFailure.protectedScreen { precondition(sample == 2) }
            do {
                try await observeBattle(["Battle", "Unknown"], cancelAt: 2)
                fatalError("ignored cancellation during a battle transition")
            } catch is CancellationError { precondition(sample == 2) }
            do {
                try await UnattendedPreparation.prepare(mode: mode, foreground: { true }, probe: { _ in false },
                    startGame: { _ in fatalError("unknown screen input") }, waitForBattle: { fatalError() })
                fatalError("accepted unknown screen")
            } catch UnattendedFailure.unknownScreen {}
            do {
                try await UnattendedPreparation.prepare(mode: mode, foreground: { false }, probe: { _ in false },
                    startGame: { _ in false }, waitForBattle: { fatalError() })
                fatalError("accepted startup failure")
            } catch UnattendedFailure.startup {}
            do {
                try await UnattendedPreparation.prepare(mode: mode, foreground: { true },
                    probe: { _ in throw UnattendedFailure.protectedScreen },
                    startGame: { _ in fatalError("protected screen input") }, waitForBattle: { fatalError() })
                fatalError("accepted protected screen")
            } catch UnattendedFailure.protectedScreen {}
        }
        print("Unattended callback, intent, connection and mode preparation scenarios passed")
        // Optional private incident log, replayed locally without game input.
        if CommandLine.arguments.count == 3, let mode = UnattendedMode(rawValue: CommandLine.arguments[1]) {
            let raw = try String(contentsOfFile: CommandLine.arguments[2], encoding: .utf8)
            var run = UnattendedIntent(mode: mode, row: "replay", profile: "Default", address: "127.0.0.1:5555")
            var recognized = 0
            var inspected = 0
            for line in raw.split(separator: "\n") {
                guard let marker = line.range(of: "append_callback | "),
                      let start = line[marker.upperBound...].firstIndex(of: "{") else { continue }
                let kind = line[marker.upperBound..<start].trimmingCharacters(in: .whitespaces)
                guard ["SubTaskCompleted", "SubTaskExtraInfo"].contains(kind),
                      let obj = try? JSONSerialization.jsonObject(with: Data(line[start...].utf8)) as? [String: Any],
                      obj["taskchain"] as? String == (mode == .mizuki ? "Roguelike" : "Reclamation") else { continue }
                let detail = obj["details"] as? [String: Any] ?? [:]
                let node = (detail["task"] as? String)?.components(separatedBy: "@").last ?? ""
                inspected += 1
                if run.recordProgress(task: node, completed: kind == "SubTaskCompleted",
                                      what: obj["what"] as? String ?? "", stageName: detail["name"] as? String) {
                    recognized += 1
                }
            }
            precondition(recognized > 1 && recognized < inspected)
            print("\(mode.rawValue) progress transitions: \(recognized) / \(inspected) callbacks")
        }
    }
}
