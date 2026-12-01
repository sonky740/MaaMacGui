import Darwin
import Foundation

final class ManualPlayGate: @unchecked Sendable {
    static let shared = ManualPlayGate(directory: FileManager.default.urls(
        for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Unattended"),
                                       signals: Result { try UnattendedSignals.currentUser() })

    struct Blocked: LocalizedError {
        var errorDescription: String? { "직접 플레이로 전환하여 자동 실행을 중지했습니다." }
    }

    private let lock = NSLock()
    private let marker: URL
    private let signals: Result<UnattendedSignals, Error>?
    private var blocked: Bool
    private var generation: UInt64 = 0

    init(directory: URL, signals: Result<UnattendedSignals, Error>? = nil) {
        self.signals = signals
        marker = directory.appendingPathComponent("manual-play.lock")
        var metadata = stat()
        blocked = lstat(marker.path, &metadata) == 0 || errno != ENOENT
        if let signals {
            switch signals {
            case let .success(signals):
                blocked = blocked || lstat(signals.manualMarker.path, &metadata) == 0 || errno != ENOENT
            case .failure: blocked = true
            }
        }
    }

    var isEnabled: Bool { lock.withLock { blocked } }

    func permit() throws -> UInt64 {
        try lock.withLock {
            guard !blocked else { throw Blocked() }
            return generation
        }
    }

    func withPermit<T>(_ permit: UInt64, _ action: () throws -> T) throws -> T {
        try lock.withLock {
            guard !blocked, generation == permit else { throw Blocked() }
            return try action()
        }
    }

    func validate(_ permit: UInt64) throws {
        try withPermit(permit) {}
    }

    func enable() throws {
        try lock.withLock {
            // Invalidate work still waiting for resources or an asynchronous connect.
            blocked = true
            generation &+= 1
            let published = Result { try signals?.get().blockManualPlay() }
            try FileManager.default.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: marker, options: .atomic)
            _ = try published.get()
        }
    }

    func disable() throws {
        struct Intent: Decodable { let active: Bool }
        try lock.withLock {
            let intent = marker.deletingLastPathComponent().appendingPathComponent("session.json")
            do {
                let saved = try JSONDecoder().decode(Intent.self, from: Data(contentsOf: intent))
                guard !saved.active else {
                    throw NSError(domain: "MAA.ManualPlay", code: 1, userInfo: [NSLocalizedDescriptionKey:
                        "이전 자동 운용을 중지하지 못했습니다. 직접 플레이를 유지합니다."])
                }
            } catch CocoaError.fileReadNoSuchFile { }
            // A failed write when enabling can leave only the in-memory gate.
            if unlink(marker.path) != 0 && errno != ENOENT { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            if let external = try signals?.get().manualMarker,
               unlink(external.path) != 0 && errno != ENOENT { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            blocked = false
        }
    }
}
