import XCTest
import BugSplatNative
@testable import BugSplat

final class BreadcrumbsTests: XCTestCase {
    struct Entry: Equatable {
        var level: UInt8
        var category: String
        var message: String
        var data: String
    }

    func testDefaultsAreOff() {
        XCTAssertNil(BugSplat.Options().breadcrumbs)
        XCTAssertNil(BugSplatConfiguration().options.breadcrumbs)
        let c = BugSplatConfiguration()
        c.breadcrumbs = true
        c.breadcrumbLogSlots = 64
        XCTAssertEqual(c.options.breadcrumbs, .init(eventSlots: 0, logSlots: 64))
    }

    func testEnumsMatchTheABI() {
        XCTAssertEqual(BreadcrumbLevel.debug.rawValue, Int(BUGSPLAT_BREADCRUMB_DEBUG.rawValue))
        XCTAssertEqual(BreadcrumbLevel.fatal.rawValue, Int(BUGSPLAT_BREADCRUMB_FATAL.rawValue))
        XCTAssertEqual(Capability.breadcrumbs.rawValue, Int(BUGSPLAT_CAP_BREADCRUMBS.rawValue))
        XCTAssertEqual(Capability.replay.rawValue, Int(BUGSPLAT_CAP_REPLAY.rawValue))
    }

    func testNativeOptionsWithBreadcrumbs() {
        var o = BugSplat.Options()
        o.breadcrumbs = .init(eventSlots: 32, logSlots: 64)
        let native = o.makeNative(database: "fred", application: "App", version: "1.0")
        XCTAssertNotNil(native)
        bugsplat_options_free(native)
    }

    func testEventAndLogMessageReachTheNativeBlob() throws {
        guard !BugSplat.isStarted else { return }
        let id = UUID().uuidString
        try BugSplat.addBreadcrumb("event \(id)", category: "store", level: .warning, data: ["sku": "gems_100"])
        try BugSplat.addLogMessage("log \(id)", category: "net", level: .error)

        let blob = try XCTUnwrap(Self.snapshot())
        XCTAssertEqual(String(decoding: blob.prefix(8), as: UTF8.self), "BSCRUMBS")
        XCTAssertEqual(Self.u32(blob, 28), UInt32(blob.count))

        let events = Self.entries(blob, kind: 1)
        XCTAssertEqual(events.last, Entry(level: 2, category: "store", message: "event \(id)", data: #"{"sku":"gems_100"}"#))
        let logs = Self.entries(blob, kind: 2)
        XCTAssertEqual(logs.last, Entry(level: 3, category: "net", message: "log \(id)", data: ""))
    }

    func testRejectsBadArguments() {
        XCTAssertThrowsError(try BugSplat.addReplayFrame(Data(), width: 1, height: 1)) {
            XCTAssertNotNil($0 as? BugSplatError)
        }
        XCTAssertThrowsError(try BugSplat.beginReplay(frameCount: -1)) {
            XCTAssertEqual(($0 as? BugSplatError)?.code, .invalidArgument)
        }
    }

    func testReplayFramesReachTheNativeRing() throws {
        guard !BugSplat.isStarted else { return }
        defer { BugSplat.endReplay() }
        let frame = Data([0xFF, 0xD8, 0xFF, 0xE0] + Array("replay-\(UUID().uuidString)".utf8) + [0xFF, 0xD9])

        try BugSplat.beginReplay(frameCount: 4, frameCapacity: 4096, interval: 0.5, maxWidth: 320, maxHeight: 240)
        try BugSplat.addReplayFrame(frame, width: 320, height: 240, captureTime: BugSplat.sessionClockMicroseconds)

        let ring = try XCTUnwrap(Self.replaySnapshot())
        XCTAssertEqual(String(decoding: ring.prefix(8), as: UTF8.self), "BSREPLAY")
        XCTAssertEqual(Self.u32(ring, 16), 4)
        XCTAssertEqual(Self.u32(ring, 44), 500)
        XCTAssertNotNil(ring.range(of: frame))

        XCTAssertThrowsError(try BugSplat.addReplayFrame(Data(repeating: 0xAB, count: 8192), width: 1, height: 1)) {
            XCTAssertEqual(($0 as? BugSplatError)?.code, .limitExceeded)
        }

        BugSplat.endReplay()
        XCTAssertThrowsError(try BugSplat.addReplayFrame(frame, width: 320, height: 240)) {
            XCTAssertEqual(($0 as? BugSplatError)?.code, .notStarted)
        }
    }

    func testSessionClockIsUnixMicroseconds() {
        let now = Int64(Date().timeIntervalSince1970 * 1_000_000)
        XCTAssertLessThan(abs(BugSplat.sessionClockMicroseconds - now), 60_000_000)
    }

    // MARK: - BSB1 / BSR1 readers

    static func snapshot() -> Data? { copy(bugsplat_breadcrumbs_snapshot) }
    static func replaySnapshot() -> Data? { copy(bugsplat_replay_snapshot) }

    static func copy(_ snapshot: (UnsafeMutableRawPointer?, Int, UnsafeMutablePointer<Int>?) -> bugsplat_result) -> Data? {
        var size = 0
        _ = snapshot(nil, 0, &size)
        guard size > 0 else { return nil }
        var data = Data(count: size)
        let rc = data.withUnsafeMutableBytes { snapshot($0.baseAddress, size, &size) }
        return rc == BUGSPLAT_OK ? data.prefix(size) : nil
    }

    static func u16(_ d: Data, _ at: Int) -> UInt16 {
        d.withUnsafeBytes { UInt16(littleEndian: $0.loadUnaligned(fromByteOffset: at, as: UInt16.self)) }
    }

    static func u32(_ d: Data, _ at: Int) -> UInt32 {
        d.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: at, as: UInt32.self)) }
    }

    /// Committed entries of the lane of `kind`, oldest first.
    static func entries(_ d: Data, kind: UInt32) -> [Entry] {
        let headerSize = Int(u32(d, 20)), entrySize = Int(u32(d, 24))
        for i in 0..<Int(u32(d, 16)) {
            let lane = headerSize + entrySize * i
            guard u32(d, lane) == kind else { continue }
            let slotCount = Int(u32(d, lane + 4)), slotSize = Int(u32(d, lane + 8))
            let slots = Int(u32(d, lane + 12)), written = Int(u32(d, lane + 20))
            let first = max(1, written - slotCount + 1)
            guard written > 0 else { return [] }
            return (first...written).compactMap { k in
                let slot = slots + ((k - 1) % slotCount) * slotSize
                guard u32(d, slot) == UInt32(k * 2) else { return nil }
                let c = Int(u16(d, slot + 30)), m = Int(u16(d, slot + 32)), j = Int(u16(d, slot + 34))
                let text = d.startIndex + slot + 40
                func str(_ from: Int, _ n: Int) -> String { String(decoding: d[(text + from)..<(text + from + n)], as: UTF8.self) }
                return Entry(level: d[d.startIndex + slot + 28], category: str(0, c), message: str(c, m), data: str(c + m, j))
            }
        }
        return []
    }
}
