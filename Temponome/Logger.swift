import Foundation
import OSLog

extension Logger {
    private static let subsystem: String = Bundle.main.bundleIdentifier!

    static let app = Logger(subsystem: subsystem, category: "app")
    static let ui = Logger(subsystem: subsystem, category: "ui")
    static let capture = Logger(subsystem: subsystem, category: "capture")
    static let recorder = Logger(subsystem: subsystem, category: "recorder")
    static let detector = Logger(subsystem: subsystem, category: "detector")
}
