import Foundation

/// What happens to reports left over from previous sessions once `start` succeeds.
///
/// macOS: nothing. Capture, dialog and upload ran out of process at crash time; anything still
/// pending is a retryable failure the native side owns, and the app can always call
/// `BugSplat.postPendingReports()` itself.
///
/// iOS/tvOS: capture is in process, so the previous session's reports are handled here at the
/// next launch: uploaded silently under `.quiet` (or once the user chose "Always Send"), left
/// alone under `.manual`, and offered through the in-app prompt under `.dialog`.
enum PendingReportDrain {
    static let alwaysSendKey = "com.bugsplat.alwaysSend"

    static var alwaysSend: Bool {
        get { UserDefaults.standard.bool(forKey: alwaysSendKey) }
        set { UserDefaults.standard.set(newValue, forKey: alwaysSendKey) }
    }

    static func runAfterStart(options: BugSplat.Options) {
        #if os(iOS) || os(tvOS)
        let pending = BugSplat.pendingReports()
        guard !pending.isEmpty else { return }
        switch options.uploadPolicy {
        case .manual:
            return
        case .quiet:
            sendAll(pending)
        case .dialog:
            if alwaysSend {
                sendAll(pending)
            } else if options.promptForPendingReports {
                BugSplat.uploadQueue.async {
                    let toAsk = approved(pending)
                    guard !toAsk.isEmpty else { return }
                    Task { @MainActor in ReportPrompt.present(toAsk) }
                }
            }
        }
        #else
        _ = options
        #endif
    }

    /// The reports the delegate's `bugSplatShouldSendCrashReport` lets through; the others are discarded.
    static func approved(_ reports: [PendingReport], discard: (PendingReport) -> Void = { try? BugSplat.discard($0) }) -> [PendingReport] {
        reports.filter { report in
            if shouldSend(report) { return true }
            discard(report)
            return false
        }
    }

    static func shouldSend(_ report: PendingReport) -> Bool {
        guard let info = BugSplatCrashInfo(report), let delegate = BugSplat.delegate else { return true }
        return delegate.bugSplatShouldSendCrashReport?(info) ?? true
    }

    /// Uploads the reports one after another on the upload queue; the delegate hears about each.
    /// `ask: false` for reports `approved` has already let through.
    static func sendAll(_ reports: [PendingReport], ask: Bool = true, user: String? = nil, email: String? = nil, description: String? = nil) {
        BugSplat.uploadQueue.async {
            for report in ask ? approved(reports) : reports {
                do {
                    _ = try BugSplat.sendSync(report, user: user, email: email, description: description)
                } catch {
                    BugSplat.notifyDelegate { $0.bugSplatDidFailToSendReport?(error, folder: report.folder) }
                }
            }
        }
    }

    static func discardAll(_ reports: [PendingReport]) {
        for report in reports { try? BugSplat.discard(report) }
        BugSplat.notifyDelegate { $0.bugSplatDidCancelSendingReports?() }
    }
}
