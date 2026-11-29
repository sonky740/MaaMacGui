//
//  MAALog.swift
//  MAA
//
//  Created by hguandl on 16/4/2023.
//

import Foundation
import SwiftUI

struct ScreencapWarning {
    enum Level: Int {
        case normal = 0, slow = 400, verySlow = 800
    }

    private var reported = Level.normal
    private var consecutiveNormal = 0

    mutating func observe(average: Int) -> Level? {
        let current: Level
        switch average {
        case Level.verySlow.rawValue...: current = .verySlow
        case Level.slow.rawValue...: current = .slow
        default: current = .normal
        }

        if current == .normal {
            guard reported != .normal else { return nil }
            consecutiveNormal += 1
            guard consecutiveNormal >= 3 else { return nil }
        } else {
            consecutiveNormal = 0
            guard current.rawValue > reported.rawValue else { return nil }
        }
        reported = current
        return current
    }
}

struct MAALog: Identifiable, Hashable {
    enum LogColor {
        case trace
        case info
        case rare
        case warning
        case error
    }

    let id = UUID()

    let date: Date
    let content: String
    let color: LogColor
    var stopRecordID: UUID? = nil
}

extension Date {
    private func maaLogFormatted(dateFormat: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = dateFormat
        return formatter.string(from: self)
    }

    var maaGuiLogFormat: String {
        maaLogFormatted(dateFormat: "MM-dd HH:mm:ss")
    }

    var maaFileLogFormat: String {
        maaLogFormatted(dateFormat: "yyyy-MM-dd HH:mm:ss")
    }
}

extension MAALog.LogColor {
    var textColor: Color {
        switch self {
        case .trace:
            return .primary
        case .info:
            return Color("log.color.info")
        case .rare:
            return .orange
        case .warning:
            return .purple
        case .error:
            return .red
        }
    }
}
