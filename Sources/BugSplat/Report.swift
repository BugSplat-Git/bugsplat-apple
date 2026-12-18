import Foundation
import BugSplatNative

extension BugSplat {
    /// A structured report you build yourself: for caught errors, script runtimes, engines and
    /// managed code. Serialized to BugSplat's XML report schema or its JSON mirror and posted
    /// through the same store and uploader as a crash (report type 21).
    public final class Report {
        private var handle: OpaquePointer?

        public init(format: ReportFormat = .json) {
            handle = bugsplat_report_new(cenum(format.rawValue))
        }

        deinit {
            if let handle { bugsplat_report_free(handle) }
        }

        /// Defaults to the running platform and OS; set to describe another runtime.
        public func setPlatform(_ platform: String, os: String) {
            bugsplat_report_set_platform(handle, platform, os)
        }

        public func setException(code: String, explanation: String) {
            bugsplat_report_set_exception(handle, code, explanation)
        }

        public func addModule(name: String, path: String? = nil, baseAddress: UInt64 = 0, size: UInt64 = 0,
                              fileVersion: String? = nil, productVersion: String? = nil) {
            bugsplat_report_add_module(handle, name, path, baseAddress, size, fileVersion, productVersion)
        }

        /// Returns the thread index to pass to `addFrame`.
        @discardableResult
        public func addThread(id: String, isCrashing: Bool) -> Int32 {
            bugsplat_report_add_thread(handle, id, isCrashing ? 1 : 0)
        }

        public func addFrame(thread: Int32, function: String?, file: String? = nil, line: Int32 = 0,
                             module: String? = nil, address: UInt64 = 0) {
            bugsplat_report_add_frame(handle, thread, function, file, line, module, address)
        }

        public func addRegister(name: String, value: String) {
            bugsplat_report_add_register(handle, name, value)
        }

        public func addAttachment(_ url: URL) {
            bugsplat_report_add_attachment(handle, url.path)
        }

        /// An attribute for this report only, over the session attribute of the same name. Up to 64.
        public func setAttribute(_ name: String, value: String) throws {
            try BugSplatError.check(bugsplat_report_set_attribute(handle, name, value))
        }

        /// Stores and uploads the report according to the upload policy (blocking). The report
        /// cannot be posted twice.
        public func postSync() throws -> UploadResult {
            guard let h = handle else { throw BugSplatError(code: .invalidArgument) }
            handle = nil
            defer { bugsplat_report_free(h) }
            return try UploadResult.capture { out in bugsplat_report_post(h, out) }
        }

        public func post() async throws -> UploadResult {
            try await BugSplat.offMain { try self.postSync() }
        }
    }
}

// MARK: - Convenience constructors

extension BugSplat.Report {
    /// A report for a caught Swift `Error`, with the current thread's call stack.
    public convenience init(error: Error, format: ReportFormat = .json, callStack: [String] = Thread.callStackSymbols) {
        self.init(format: format)
        let nsError = error as NSError
        let code = nsError.domain.isEmpty ? String(reflecting: type(of: error)) : "\(nsError.domain) \(nsError.code)"
        setException(code: code, explanation: error.localizedDescription)
        addCallStack(callStack, threadName: Thread.isMainThread ? "main" : (Thread.current.name ?? "thread"))
    }

    /// A report for an `NSException` caught in Objective-C code.
    public convenience init(exception: NSException, format: ReportFormat = .json) {
        self.init(format: format)
        setException(code: exception.name.rawValue, explanation: exception.reason ?? exception.name.rawValue)
        addCallStack(exception.callStackSymbols, threadName: "main")
    }

    /// Adds `Thread.callStackSymbols`-style lines as the crashing thread. Frames from this
    /// framework itself are dropped so the top frame is the caller's.
    public func addCallStack(_ symbols: [String], threadName: String = "main") {
        let frames = CallStackSymbols.parse(symbols)
        let thread = addThread(id: threadName, isCrashing: true)
        var seenCaller = false
        var modules = Set<String>()
        for frame in frames {
            if !seenCaller && frame.module == "BugSplat" { continue }
            seenCaller = true
            addFrame(thread: thread, function: frame.symbol, module: frame.module, address: frame.address)
            if modules.insert(frame.module).inserted { addModule(name: frame.module) }
        }
    }
}

// MARK: - Non-fatal reports (4.x postError / postException)

extension BugSplat {
    /// Reports a caught error with the calling thread's stack, without crashing. The error's domain
    /// and code (or its type) become the report's exception and its `localizedDescription` the
    /// explanation. `attributes` are sent with this report only, over the session attributes;
    /// `attachments` are copied into it. Uploads under the session's upload policy, like any
    /// structured report (BugSplat report type 21).
    public static func postError(_ error: Error, attributes: [String: String] = [:], attachments: [URL] = [],
                                 callStack: [String] = Thread.callStackSymbols) async throws -> UploadResult {
        let report = try Report.nonFatal(error: error, attributes: attributes, attachments: attachments, callStack: callStack)
        return try await report.post()
    }

    /// Reports a caught `NSException` with the stack it was raised on, without crashing.
    public static func postException(_ exception: NSException, attributes: [String: String] = [:],
                                     attachments: [URL] = []) async throws -> UploadResult {
        let report = try Report.nonFatal(exception: exception, attributes: attributes, attachments: attachments)
        return try await report.post()
    }

    /// Reports a non-fatal event that is neither an `Error` nor an `NSException` (a failed
    /// precondition, an impossible state) with the calling thread's stack. Keep `name` stable and
    /// low-cardinality; put the detail of one occurrence in `reason` or `attributes`.
    public static func postException(name: String, reason: String? = nil, attributes: [String: String] = [:],
                                     attachments: [URL] = [], callStack: [String] = Thread.callStackSymbols) async throws -> UploadResult {
        let report = try Report.nonFatal(name: name, reason: reason, attributes: attributes, attachments: attachments, callStack: callStack)
        return try await report.post()
    }

    /// Objective-C: `[BugSplat postError:error attributes:nil attachments:nil completion:...]`.
    /// `completion` runs on the main queue.
    @objc(postError:attributes:attachments:completion:)
    public static func postError(_ error: Error, attributes: [String: String]?, attachments: [URL]?,
                                 completion: ((UploadResultObject?, Error?) -> Void)?) {
        let stack = Thread.callStackSymbols
        postNonFatal(completion) { try Report.nonFatal(error: error, attributes: attributes ?? [:], attachments: attachments ?? [], callStack: stack) }
    }

    @objc(postError:completion:)
    public static func postError(_ error: Error, completion: ((UploadResultObject?, Error?) -> Void)?) {
        let stack = Thread.callStackSymbols
        postNonFatal(completion) { try Report.nonFatal(error: error, attributes: [:], attachments: [], callStack: stack) }
    }

    /// Objective-C: call from the `@catch` block that handled the exception.
    @objc(postException:attributes:attachments:completion:)
    public static func postException(_ exception: NSException, attributes: [String: String]?, attachments: [URL]?,
                                     completion: ((UploadResultObject?, Error?) -> Void)?) {
        postNonFatal(completion) { try Report.nonFatal(exception: exception, attributes: attributes ?? [:], attachments: attachments ?? []) }
    }

    @objc(postException:completion:)
    public static func postException(_ exception: NSException, completion: ((UploadResultObject?, Error?) -> Void)?) {
        postNonFatal(completion) { try Report.nonFatal(exception: exception, attributes: [:], attachments: []) }
    }

    @objc(postExceptionWithName:reason:attributes:attachments:completion:)
    public static func postException(name: String, reason: String?, attributes: [String: String]?, attachments: [URL]?,
                                     completion: ((UploadResultObject?, Error?) -> Void)?) {
        let stack = Thread.callStackSymbols
        postNonFatal(completion) { try Report.nonFatal(name: name, reason: reason, attributes: attributes ?? [:], attachments: attachments ?? [], callStack: stack) }
    }

    /// Builds the report on the caller's thread, so a bad attribute fails before anything is queued.
    private static func postNonFatal(_ completion: ((UploadResultObject?, Error?) -> Void)?, _ build: () throws -> Report) {
        let report: Report
        do {
            report = try build()
        } catch {
            DispatchQueue.main.async { completion?(nil, error) }
            return
        }
        complete(completion ?? { _, _ in }) { try report.postSync() }
    }
}

extension BugSplat.Report {
    /// Attributes every `postError`/`postException` report carries, as in 4.x. Set after the
    /// caller's, so a dashboard filter on them can be trusted.
    enum NonFatal {
        static let flag = "bugsplat-nonfatal"
        static let name = "bugsplat-nonfatal-name"
        static let capturedAt = "bugsplat-nonfatal-captured-at"
        static let errorDomain = "bugsplat-nonfatal-error-domain"
        static let errorCode = "bugsplat-nonfatal-error-code"
    }

    static func nonFatal(error: Error, attributes: [String: String], attachments: [URL], callStack: [String]) throws -> BugSplat.Report {
        let report = BugSplat.Report(error: error, callStack: callStack)
        let nsError = error as NSError
        try report.addNonFatal(name: nsError.domain, attributes: attributes, attachments: attachments,
                               extra: [NonFatal.errorDomain: nsError.domain, NonFatal.errorCode: String(nsError.code)])
        return report
    }

    static func nonFatal(exception: NSException, attributes: [String: String], attachments: [URL]) throws -> BugSplat.Report {
        let report = BugSplat.Report(exception: exception)
        try report.addNonFatal(name: exception.name.rawValue, attributes: attributes, attachments: attachments)
        return report
    }

    static func nonFatal(name: String, reason: String?, attributes: [String: String], attachments: [URL], callStack: [String]) throws -> BugSplat.Report {
        let report = BugSplat.Report()
        report.setException(code: name, explanation: reason ?? name)
        report.addCallStack(callStack, threadName: Thread.isMainThread ? "main" : (Thread.current.name ?? "thread"))
        try report.addNonFatal(name: name, attributes: attributes, attachments: attachments)
        return report
    }

    private func addNonFatal(name: String, attributes: [String: String], attachments: [URL], extra: [String: String] = [:]) throws {
        for (key, value) in attributes.sorted(by: { $0.key < $1.key }) { try setAttribute(key, value: value) }
        let formatter = ISO8601DateFormatter()
        var tags = [NonFatal.flag: "true", NonFatal.name: name, NonFatal.capturedAt: formatter.string(from: Date())]
        tags.merge(extra) { $1 }
        for (key, value) in tags.sorted(by: { $0.key < $1.key }) { try setAttribute(key, value: value) }
        for url in attachments { addAttachment(url) }
    }
}
