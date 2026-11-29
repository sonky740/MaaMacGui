import Foundation

@main struct CheckStopHistory {
    @MainActor static func main() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = StopHistory(directory: directory)
        precondition(history.records.isEmpty && history.readError == nil)
        let packet = Data(#"{"taskID":13,"matched":"","ocr":["다음 날","C"]}"#.utf8) + [10, 255, 216, 255, 217]
        let evidence = try StopRecognition(packet: packet, taskID: 13)
        precondition(evidence.metadata.ocr == ["다음 날", "C"])
        precondition((try? StopRecognition(packet: packet, taskID: 12)) == nil)
        precondition((try? StopRecognition(packet: Data(), taskID: 13)) == nil)
        for i in 0...6 {
            try history.append(StopRecord(task: "Reclamation", source: "사용자", reason: String(i),
                                          lastStep: nil, recognition: i == 6 ? evidence : nil, queueAfterFailure: i == 6 ? "실패" : nil))
        }
        let newest = history.records[0].id
        try history.noteQueue(after: newest, status: "다음 작업 시작 · Fight")
        try history.noteQueue(after: UUID(), status: "무시")
        let reopened = StopHistory(directory: directory)
        precondition(reopened.records.first?.id == newest && reopened.records[0].queueAfterFailure == "다음 작업 시작 · Fight")
        precondition(reopened.records.map(\.reason) == ["6", "5", "4", "3", "2"])
        precondition(reopened.records[0].recognition == evidence && reopened.records[1].recognition == nil)
        let file = directory.appendingPathComponent("LocalStopHistory/records.json")
        let corrupt = Data("corrupt".utf8)
        try corrupt.write(to: file)
        let broken = StopHistory(directory: directory)
        precondition(broken.readError != nil)
        precondition((try? broken.append(reopened.records[0])) == nil)
        let unchanged = try Data(contentsOf: file)
        precondition(unchanged == corrupt)
        print("PASS local stop history: task identity, Korean OCR, optional frame, last five, restart, corrupt archive")
    }
}
