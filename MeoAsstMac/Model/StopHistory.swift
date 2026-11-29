import Foundation
import Observation

struct StopRecognition: Codable, Equatable {
    struct Metadata: Codable, Equatable {
        let taskID: Int32
        let matched: String
        let ocr: [String]
    }

    let metadata: Metadata
    let jpeg: Data

    init(packet: Data, taskID: Int32) throws {
        guard let separator = packet.firstIndex(of: 10) else { throw CocoaError(.fileReadCorruptFile) }
        metadata = try JSONDecoder().decode(Metadata.self, from: packet[..<separator])
        jpeg = Data(packet[packet.index(after: separator)...])
        guard metadata.taskID == taskID, jpeg.starts(with: [0xff, 0xd8]) else {
            throw CocoaError(.fileReadCorruptFile)
        }
    }
}

struct StopRecord: Codable, Identifiable {
    var id = UUID()
    var date = Date()
    let task: String
    let source: String
    let reason: String
    let lastStep: String?
    let recognition: StopRecognition?
    var queueAfterFailure: String? = nil
}

@Observable @MainActor final class StopHistory {
    private(set) var records = [StopRecord]()
    private(set) var readError: String?
    private let file: URL

    init(directory: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]) {
        file = directory.appendingPathComponent("LocalStopHistory/records.json")
        do {
            records = Array(try JSONDecoder().decode([StopRecord].self, from: Data(contentsOf: file)).prefix(5))
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
            return
        } catch {
            readError = error.localizedDescription
        }
    }

    func append(_ record: StopRecord) throws {
        guard readError == nil else { throw CocoaError(.fileReadCorruptFile) }
        try save([record] + records.prefix(4))
    }

    func noteQueue(after failure: UUID, status: String) throws {
        guard let index = records.firstIndex(where: { $0.id == failure && $0.queueAfterFailure != nil }) else { return }
        var next = records
        next[index].queueAfterFailure = status
        try save(next)
    }

    private func save(_ next: [StopRecord]) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(next).write(to: file, options: .atomic)
        records = next
    }
}
