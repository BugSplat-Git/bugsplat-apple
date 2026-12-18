import XCTest
@testable import BugSplat

/// What a 4.x app looks for in 10.0: feedback by group, postError/postException, the
/// should-send hook and useBSDSignalHandlers.
final class ParityTests: XCTestCase {
    override func tearDown() {
        BugSplat.delegate = nil
        super.tearDown()
    }

    func testObjectiveCSelectorsKeep4xNames() {
        for selector in [
            "postFeedback:description:attachments:completion:",
            "postError:completion:",
            "postError:attributes:attachments:completion:",
            "postException:completion:",
            "postException:attributes:attachments:completion:",
            "postExceptionWithName:reason:attributes:attachments:completion:",
        ] {
            XCTAssertTrue(BugSplat.responds(to: NSSelectorFromString(selector)), selector)
        }
        let hook = NSSelectorFromString("bugSplatShouldSendCrashReport:")
        XCTAssertTrue(protocol_getMethodDescription(BugSplatDelegate.self, hook, false, true).name == hook)
    }

    func testFeedbackBeforeStartIsNotStarted() {
        guard !BugSplat.isStarted else { return }
        XCTAssertThrowsError(try BugSplat.postFeedbackSync(group: "Bug", description: "first tap ignored")) {
            XCTAssertEqual(($0 as? BugSplatError)?.code, .notStarted)
        }
    }

    func testPostErrorBeforeStartCompletesWithNotStarted() {
        guard !BugSplat.isStarted else { return }
        let done = expectation(description: "completion")
        BugSplat.postError(NSError(domain: "Checkout", code: 7), attributes: ["screen": "Pay"], attachments: nil) { result, error in
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertNil(result)
            XCTAssertEqual((error as? BugSplatError)?.code, .notStarted)
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
    }

    func testPostExceptionBeforeStartThrowsNotStarted() async {
        guard !BugSplat.isStarted else { return }
        let exception = NSException(name: .invalidArgumentException, reason: "bad index")
        do {
            _ = try await BugSplat.postException(exception, attributes: ["a": "b"])
            XCTFail("expected notStarted")
        } catch {
            XCTAssertEqual((error as? BugSplatError)?.code, .notStarted)
        }
    }

    func testAnEmptyAttributeNameFailsBeforeAnythingIsQueued() {
        let done = expectation(description: "completion")
        BugSplat.postException(name: "ImageDecodeFailure", reason: "unsupported pixel format", attributes: ["": "x"], attachments: nil) { result, error in
            XCTAssertNil(result)
            XCTAssertEqual((error as? BugSplatError)?.code, .invalidArgument)
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
    }

    func testAReportTakesUpTo64AttributesOfItsOwnBesidesTheNonFatalTags() throws {
        let fits = Dictionary(uniqueKeysWithValues: (0..<59).map { ("a\($0)", "v") })
        XCTAssertNoThrow(try BugSplat.Report.nonFatal(name: "n", reason: nil, attributes: fits, attachments: [], callStack: []))
        let tooMany = Dictionary(uniqueKeysWithValues: (0..<64).map { ("a\($0)", "v") })
        XCTAssertThrowsError(try BugSplat.Report.nonFatal(name: "n", reason: nil, attributes: tooMany, attachments: [], callStack: [])) {
            XCTAssertEqual(($0 as? BugSplatError)?.code, .limitExceeded)
        }
    }

    func testCrashInfoIsOnlyForCrashesAndHangs() throws {
        let hang = try XCTUnwrap(BugSplatCrashInfo(Self.report(kind: "hang")))
        XCTAssertEqual(hang.type, .hang)
        XCTAssertEqual(hang.reportID, "r-hang")
        XCTAssertEqual(hang.applicationName, "HelloCrash")
        XCTAssertEqual(hang.applicationVersion, "1.0.0")
        XCTAssertEqual(hang.signalOrExceptionCode, "SIGSEGV")
        XCTAssertEqual(hang.retryCount, 2)
        XCTAssertNotNil(hang.crashDate)
        XCTAssertEqual(BugSplatCrashInfo(Self.report(kind: "crash"))?.type, .crash)
        for kind in ["feedback", "structured", "capture", "nonsense"] {
            XCTAssertNil(BugSplatCrashInfo(Self.report(kind: kind)), kind)
        }
    }

    func testDeclinedCrashesAreDiscardedAndOtherReportsAreNotAsked() {
        let delegate = Decider { $0.type == .hang }
        BugSplat.delegate = delegate
        let reports = ["crash", "hang", "feedback", "structured"].map(Self.report(kind:))
        var discarded: [String] = []
        let approved = PendingReportDrain.approved(reports) { discarded.append($0.kind.rawValue) }
        XCTAssertEqual(approved.map(\.kind), [.hang, .feedback, .structured])
        XCTAssertEqual(discarded, ["crash"])
        XCTAssertEqual(delegate.asked, ["r-crash", "r-hang"])
    }

    func testWithoutTheHookEveryReportIsSent() {
        let reports = ["crash", "hang"].map(Self.report(kind:))
        XCTAssertEqual(PendingReportDrain.approved(reports) { _ in XCTFail("nothing is discarded") }, reports)
        let silent = Silent()
        BugSplat.delegate = silent
        XCTAssertEqual(PendingReportDrain.approved(reports) { _ in XCTFail("nothing is discarded") }, reports)
    }

    func testTheNativeHookAsksTheDelegate() {
        let delegate = Decider { _ in false }
        BugSplat.delegate = delegate
        let crash = Self.report(kind: "crash")
        XCTAssertEqual(BugSplat.nativeShouldSend(crash.folder.path, crash.json, nil), 0)
        let feedback = Self.report(kind: "feedback")
        XCTAssertEqual(BugSplat.nativeShouldSend(feedback.folder.path, feedback.json, nil), 1)
        XCTAssertEqual(BugSplat.nativeShouldSend(crash.folder.path, "not json", nil), 1)
        XCTAssertEqual(delegate.asked, ["r-crash"])
    }

    #if !os(iOS)
    func testBSDSignalHandlersBridgeFromObjectiveC() {
        XCTAssertTrue(BugSplatConfiguration().responds(to: NSSelectorFromString("setUseBSDSignalHandlers:")))
        let c = BugSplatConfiguration()
        XCTAssertFalse(c.options.useBSDSignalHandlers)
        c.useBSDSignalHandlers = true
        XCTAssertTrue(c.options.useBSDSignalHandlers)
    }
    #endif

    static func report(kind: String) -> PendingReport {
        let json = """
        {"reportKind":"\(kind)","appName":"HelloCrash","appVersion":"1.0.0","crashTime":"2026-12-17T10:00:00Z",
         "signalOrExceptionCode":"SIGSEGV","retryCount":2}
        """
        return PendingReport(folder: "/tmp/store/r-\(kind)", json: json)!
    }
}

private final class Decider: NSObject, BugSplatDelegate {
    let decide: (BugSplatCrashInfo) -> Bool
    var asked: [String] = []
    init(_ decide: @escaping (BugSplatCrashInfo) -> Bool) { self.decide = decide }
    func bugSplatShouldSendCrashReport(_ crashInfo: BugSplatCrashInfo) -> Bool {
        asked.append(crashInfo.reportID)
        return decide(crashInfo)
    }
}

private final class Silent: NSObject, BugSplatDelegate {}
