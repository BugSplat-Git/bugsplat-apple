import Foundation

/// What kind of report `BugSplatDelegate.bugSplatShouldSendCrashReport(_:)` is asked about.
@objc(BugSplatCrashInfoType)
public enum CrashInfoType: Int, Sendable {
    case crash = 0
    case hang = 1
}

/// Describes a report from an earlier session that BugSplat is about to send, read from what was
/// recorded when it was captured: it describes the session that crashed, not the current one.
@objc(BugSplatCrashInfo)
public final class BugSplatCrashInfo: NSObject {
    /// Everything recorded with the report.
    public let report: PendingReport

    @objc public let type: CrashInfoType

    /// Stays the same for every attempt to send this report, so a hook that counts crashes can
    /// count each report once.
    @objc public var reportID: String { report.id }

    @objc public var crashDate: Date? { report.crashTime }
    @objc public var applicationName: String { report.application }
    @objc public var applicationVersion: String { report.version }
    @objc public var signalOrExceptionCode: String? { report.signalOrExceptionCode }
    @objc public var attributes: [String: String] { report.attributes }
    /// Failed attempts so far; the hook is asked again before each one.
    @objc public var retryCount: Int { report.retryCount }

    /// `nil` for reports the hook is not asked about (feedback, captures, structured reports).
    init?(_ report: PendingReport) {
        switch report.kind {
        case .crash: type = .crash
        case .hang: type = .hang
        default: return nil
        }
        self.report = report
    }
}
