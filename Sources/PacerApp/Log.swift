import os

/// Unified logging categories. Never log credentials, tokens or response bodies.
enum Log {
    static let app = Logger(subsystem: "com.wooyeong.pacer", category: "app")
    static let scheduler = Logger(subsystem: "com.wooyeong.pacer", category: "scheduler")
    static let notifier = Logger(subsystem: "com.wooyeong.pacer", category: "notifier")
}
