import Foundation
import BugSplatNative

/// Severity of a breadcrumbs event or log message.
@objc(BugSplatBreadcrumbLevel)
public enum BreadcrumbLevel: Int, Sendable {
    case debug = 0, info = 1, warning = 2, error = 3, fatal = 4
}

extension BugSplat {
    /// Breadcrumbs (experimental): the latest events and log messages, attached to every report
    /// as `breadcrumbs.bsb`. Off unless `Options.breadcrumbs` is set. `0` keeps a default
    /// (128 events, 256 log messages); together at most 2,047.
    public struct Breadcrumbs: Equatable, Sendable {
        public var eventSlots: Int
        public var logSlots: Int

        public init(eventSlots: Int = 0, logSlots: Int = 0) {
            self.eventSlots = eventSlots
            self.logSlots = logSlots
        }
    }

    // MARK: - Breadcrumbs (experimental)

    /// Records an event from the app's own code ("purchase started"). `data` is stored as a JSON
    /// object and dropped, not cut, when it does not fit. Any thread; also before `start`, where
    /// entries are kept if `start` turns breadcrumbs on. Throws `.unsupported` when they are off.
    @objc public static func addBreadcrumb(_ message: String, category: String? = nil,
                                           level: BreadcrumbLevel = .info, data: [String: String] = [:]) throws {
        let data = try json(data)
        try BugSplatError.check(bugsplat_add_breadcrumb_ex(category, cenum(level.rawValue), message, data))
    }

    /// Copies a message from the app's log. Log messages are kept apart from events so a noisy
    /// log never pushes events out. They are stored as they are: filter personal data first.
    @objc public static func addLogMessage(_ message: String, category: String? = nil,
                                           level: BreadcrumbLevel = .info, data: [String: String] = [:]) throws {
        let data = try json(data)
        try BugSplatError.check(bugsplat_add_log_line(category, cenum(level.rawValue), message, data))
    }

    /// The clock events and replay frames are stamped with, Unix microseconds UTC. Read it when
    /// a frame is captured and pass it to `addReplayFrame`.
    @objc public static var sessionClockMicroseconds: Int64 { bugsplat_session_clock_us() }

    // MARK: - Replay (experimental)

    /// Starts keeping the latest JPEG frames the app supplies, attached to every report as
    /// `replay.bsr`. The SDK does not capture the screen. `0` picks a default: 20 frames of up to
    /// 96 KiB, one a second. Calling it again starts a new recording. May wait for a report being
    /// written, so call it from a thread that can wait.
    @objc public static func beginReplay(frameCount: Int = 0, frameCapacity: Int = 0, interval: TimeInterval = 0,
                                         maxWidth: Int = 0, maxHeight: Int = 0) throws {
        let count = try uint32(frameCount), capacity = try uint32(frameCapacity)
        let ms = try uint32((interval * 1000).rounded()), w = try uint32(maxWidth), h = try uint32(maxHeight)
        try BugSplatError.check(bugsplat_replay_begin(count, capacity, ms, w, h))
    }

    /// Adds one encoded JPEG frame, replacing the oldest. `captureTime` is
    /// `sessionClockMicroseconds` read when the frame was captured; `0` means now. Throws
    /// `.limitExceeded` when the frame is larger than `frameCapacity` (re-encode it smaller or
    /// skip it) and `.notStarted` without an active recording.
    @objc public static func addReplayFrame(_ jpeg: Data, width: Int, height: Int, captureTime: Int64 = 0) throws {
        let w = try uint32(width), h = try uint32(height)
        try jpeg.withUnsafeBytes { buffer in
            try BugSplatError.check(bugsplat_replay_add_frame(buffer.baseAddress, buffer.count, w, h, captureTime))
        }
    }

    /// Stops the recording; reports no longer carry it.
    @objc public static func endReplay() {
        bugsplat_replay_end()
    }

    static let sdkName = "apple"

    private static func json(_ data: [String: String]) throws -> String? {
        if data.isEmpty { return nil }
        let bytes = try JSONSerialization.data(withJSONObject: data, options: [.sortedKeys])
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func uint32<T: BinaryInteger>(_ value: T) throws -> UInt32 {
        guard let v = UInt32(exactly: value) else { throw BugSplatError(code: .invalidArgument) }
        return v
    }

    private static func uint32(_ value: Double) throws -> UInt32 {
        guard let v = UInt32(exactly: value) else { throw BugSplatError(code: .invalidArgument) }
        return v
    }
}
