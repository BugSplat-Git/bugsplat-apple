import Foundation

/// Lifecycle callbacks for the reports the SDK uploads from inside the app: the iOS/tvOS
/// "send report?" prompt and every `send`/`postPendingReports` drain. All methods are optional
/// and run on the main queue.
///
/// The macOS crash dialog runs out of process in `BugSplatReporter.app` after the app has
/// already died, so it cannot call back into the app; nothing here fires for it.
@objc(BugSplatDelegate)
public protocol BugSplatDelegate: AnyObject {
    /// About to show the in-app prompt for `count` reports from a previous session.
    @objc optional func bugSplatWillShowReportPrompt(reportCount count: Int)

    /// The user chose "Don't Send"; the pending reports were discarded.
    @objc optional func bugSplatDidCancelSendingReports()

    /// The user chose "Always Send"; future reports upload without a prompt.
    @objc optional func bugSplatWillSendReportsAlways()

    /// A report was accepted by the server. `infoURL` is the support-response page when one is
    /// configured for the crash group.
    @objc optional func bugSplatDidSendReport(crashId: Int64, infoURL: URL?, folder: URL)

    /// An upload failed. Retryable failures are retried on a later launch.
    @objc optional func bugSplatDidFailToSendReport(_ error: Error, folder: URL)

    /// Asked before the SDK sends a crash or hang report left by an earlier session. Return `false`
    /// and the report is deleted: nothing is uploaded and no prompt shows it. Not implementing
    /// this sends every report.
    ///
    /// Asked on iOS and tvOS at the launch after the crash (set the delegate before `start`), and
    /// on every platform by `BugSplat.postPendingReports()`; again before each retry of a report
    /// whose upload failed, so count crashes by `reportID`. Not asked for `BugSplat.send(_:)`,
    /// feedback, `postError` or `postException`, which the app sends itself, nor for crashes on
    /// macOS under the `.dialog` and `.quiet` policies, which `BugSplatReporter.app` sends right
    /// after the app has died; use `.manual` and call `postPendingReports()` at launch to decide
    /// those. Runs on a background thread.
    @objc optional func bugSplatShouldSendCrashReport(_ crashInfo: BugSplatCrashInfo) -> Bool
}
