import Foundation

@main
enum ManualPlayTests {
    static func main() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let gate = ManualPlayGate(directory: dir)
        let pending = try gate.permit()
        try gate.withPermit(pending) {}
        try gate.enable()
        precondition(gate.isEnabled)
        precondition(ManualPlayGate(directory: dir).isEnabled)
        do { _ = try gate.permit(); fatalError("accepted new task") }
        catch is ManualPlayGate.Blocked {}
        do { try gate.withPermit(pending) { fatalError("started pending task") } }
        catch is ManualPlayGate.Blocked {}

        let intent = dir.appendingPathComponent("session.json")
        for saved in [#"{"active":true}"#, #"{}"#] {
            try Data(saved.utf8).write(to: intent)
            do { try gate.disable(); fatalError("released active or invalid intent") } catch {}
            precondition(ManualPlayGate(directory: dir).isEnabled)
        }
        try Data(#"{"active":false}"#.utf8).write(to: intent)
        try gate.disable()
        precondition(!ManualPlayGate(directory: dir).isEnabled)
        do { try gate.withPermit(pending) { fatalError("resumed prior task") } }
        catch is ManualPlayGate.Blocked {}
        try gate.withPermit(gate.permit()) {}

        try FileManager.default.removeItem(at: intent)
        try gate.enable()
        try gate.disable()
        precondition(!gate.isEnabled)
        let invalidDirectory = dir.appendingPathComponent("not-a-directory")
        let failingGate = ManualPlayGate(directory: invalidDirectory)
        try Data().write(to: invalidDirectory)
        do { try failingGate.enable(); fatalError("ignored marker write failure") } catch {}
        precondition(failingGate.isEnabled)
        precondition(ManualPlayGate(directory: invalidDirectory).isEnabled)
        try FileManager.default.removeItem(at: invalidDirectory)
        precondition(!ManualPlayGate(directory: invalidDirectory).isEnabled)
        try failingGate.enable()
        precondition(ManualPlayGate(directory: invalidDirectory).isEnabled)
        print("manual-play persistence, blocked starts, intent disarm, stale permits and failed writes passed")
    }
}
