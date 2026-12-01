import XCTest
@testable import PeoplemapsCore

final class LogUploadQueueTests: XCTestCase {
    private var logs: URL!, queue: LogUploadQueue!
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    /// A stand-in seal the test can read back: the name, a colon, the bytes.
    private let seal: LogSeal.Seal = { plain, name in Data("\(name):".utf8) + plain }

    override func setUpWithError() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("log-queue-\(UUID().uuidString)", isDirectory: true)
        logs = root.appendingPathComponent("logs", isDirectory: true)
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        queue = LogUploadQueue(folder: root.appendingPathComponent("queue", isDirectory: true))
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: logs.deletingLastPathComponent()) }

    private func file(_ name: String, _ text: String) throws -> URL {
        let url = logs.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url
    }

    func testFinishedLeavesOutWhatIsBeingWrittenTodaysUseFileAndTheUsageLog() throws {
        let utc = TimeZone(identifier: "UTC")!
        let now = ISO8601DateFormatter().date(from: "2026-12-02T10:00:00Z")!
        let urls = try ["trip-20261201T221320Z-drive.jsonl", "trip-20261202T095000Z-bike.jsonl", "rec-20261201T080000Z.jsonl",
                        "use-2026-12-01.jsonl", "use-2026-12-02.jsonl", "usage-log.jsonl"].map { try file($0, "x\n") }
        let names = LogUploadQueue.finished(urls, writing: ["trip-20261202T095000Z-bike.jsonl"], now: now, timeZone: utc).map(\.lastPathComponent)
        XCTAssertEqual(names, ["trip-20261201T221320Z-drive.jsonl", "rec-20261201T080000Z.jsonl", "use-2026-12-01.jsonl"])
    }

    func testEnqueueSealsToDiskOncePerContents() throws {
        let trip = try file("trip-20261201T221320Z-drive.jsonl", "a\n")
        let sent = try file("use-2026-12-01.jsonl", "b\n")
        let added = queue.enqueue([trip, sent], alreadySent: [try Sha256.hex(of: sent)], seal: seal, now: t0)
        XCTAssertEqual(added.map(\.name), ["trip-20261201T221320Z-drive.jsonl"], "what was sent by hand is not queued")
        let entry = try XCTUnwrap(added.first)
        let box = try Data(contentsOf: queue.sealedURL(entry))
        XCTAssertEqual(box, Data("trip-20261201T221320Z-drive.jsonl:a\n".utf8), "the queue holds the sealed file, sealed under its name")
        XCTAssertEqual(entry.sealedSHA256, Sha256.hexOf(box))
        XCTAssertEqual(entry.bytes, box.count)
        XCTAssertTrue(queue.enqueue([trip, sent], alreadySent: [try Sha256.hex(of: sent)], seal: seal, now: t0).isEmpty, "queued once")
        XCTAssertEqual(queue.load().entries.count, 1)
    }

    func testFilesQueuedWithinADayShareABatch() throws {
        let a = queue.enqueue([try file("trip-20261201T221320Z-drive.jsonl", "a\n")], seal: seal, now: t0)
        let b = queue.enqueue([try file("trip-20261201T231320Z-drive.jsonl", "b\n")], seal: seal, now: t0.addingTimeInterval(3600))
        let c = queue.enqueue([try file("trip-20261203T001320Z-drive.jsonl", "c\n")], seal: seal, now: t0.addingTimeInterval(90_000))
        XCTAssertEqual(a.first?.batch, b.first?.batch)
        XCTAssertNotEqual(a.first?.batch.id, c.first?.batch.id)
    }

    func testTheRequestIsTheWorkersPut() throws {
        let entry = try XCTUnwrap(queue.enqueue([try file("rec-20261201T080000Z.jsonl", "a\n")], seal: seal, now: t0).first)
        let request = LogUploadQueue.request(entry, base: URL(string: "https://worker.example.test")!, token: "pmd_1", cellular: false)
        XCTAssertEqual(request.httpMethod, "PUT")
        XCTAssertEqual(request.url?.path, "/v1/logs/\(entry.batch.id)/rec-20261201T080000Z.jsonl.enc")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer pmd_1")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Content-SHA256"), entry.sealedSHA256)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Delete-SHA256"), Sha256.hexOf(Data(entry.batch.secret.utf8)), "only the secret's hash is sent")
        XCTAssertFalse(request.allowsCellularAccess)
    }

    func testSentRemovesTheSealedCopyAndIsNotQueuedAgain() throws {
        let trip = try file("trip-20261201T221320Z-drive.jsonl", "a\n")
        let entry = try XCTUnwrap(queue.enqueue([trip], seal: seal, now: t0).first)
        XCTAssertEqual(queue.finish(path: entry.path, status: 201, now: t0.addingTimeInterval(5)), .sent(entry))
        XCTAssertFalse(FileManager.default.fileExists(atPath: queue.sealedURL(entry).path))
        XCTAssertEqual(queue.load().lastSent, t0.addingTimeInterval(5))
        XCTAssertTrue(queue.enqueue([trip], seal: seal, now: t0.addingTimeInterval(10)).isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: trip.path), "the log on the phone stays")
        XCTAssertNil(queue.finish(path: entry.path, status: 201), "a path not queued")
    }

    func testFailuresBackOffAndA401MayRetryAtOnce() throws {
        let entry = try XCTUnwrap(queue.enqueue([try file("trip-20261201T221320Z-drive.jsonl", "a\n")], seal: seal, now: t0).first)
        guard case let .needsToken(first)? = queue.finish(path: entry.path, status: 401, now: t0) else { return XCTFail("expected needsToken") }
        XCTAssertEqual(first.notBefore, t0, "an expired token is the usual cause")
        XCTAssertEqual(queue.due(now: t0).map(\.path), [entry.path])
        guard case let .needsToken(second)? = queue.finish(path: entry.path, status: 401, now: t0) else { return XCTFail("expected needsToken") }
        XCTAssertEqual(second.notBefore, t0.addingTimeInterval(600), "a second refusal waits")
        guard case let .retry(third)? = queue.finish(path: entry.path, status: nil, now: t0) else { return XCTFail("expected retry") }
        XCTAssertEqual(third.notBefore, t0.addingTimeInterval(1200))
        guard case let .retry(busy)? = queue.finish(path: entry.path, status: 429, retryAfter: 40_000, now: t0) else { return XCTFail("expected retry") }
        XCTAssertEqual(busy.notBefore, t0.addingTimeInterval(40_000), "the server's Retry-After when it is longer")
        XCTAssertTrue(queue.due(now: t0.addingTimeInterval(39_999)).isEmpty)
        XCTAssertEqual(queue.due(now: t0.addingTimeInterval(40_000)).count, 1)
        XCTAssertEqual(LogUploadQueue.delay(40), 6 * 3600, "never longer than six hours")
    }

    func testARefusedFileIsDroppedAndSoIsOneThatWaitedTwoWeeks() throws {
        let a = try file("trip-20261201T221320Z-drive.jsonl", "a\n"), b = try file("trip-20261201T231320Z-drive.jsonl", "b\n")
        let entries = queue.enqueue([a, b], seal: seal, now: t0)
        XCTAssertEqual(queue.finish(path: entries[0].path, status: 409, now: t0), .dropped(entries[0]))
        XCTAssertEqual(queue.due(now: t0.addingTimeInterval(LogUploadQueue.dropAfter + 1)), [])
        XCTAssertEqual(queue.load().entries, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: queue.sealedURL(entries[1]).path))
        XCTAssertTrue(queue.enqueue([a, b], seal: seal, now: t0.addingTimeInterval(LogUploadQueue.dropAfter + 2)).isEmpty, "neither is queued again")
        XCTAssertTrue(FileManager.default.fileExists(atPath: b.path))
    }

    func testAFileTooLargeForTheServerIsNeverSealed() throws {
        let url = try file("trip-20261201T221320Z-drive.jsonl", String(repeating: "x", count: 64))
        XCTAssertTrue(queue.enqueue([url], seal: seal, now: t0, maxBytes: 63).isEmpty)
        XCTAssertEqual(queue.load().entries, [])
        XCTAssertTrue(queue.enqueue([url], seal: seal, now: t0).isEmpty, "and it is not tried again")
    }

    func testSettledHashesAreNotQueuedAndCancelAllForgetsWhatWaits() throws {
        let a = try file("trip-20261201T221320Z-drive.jsonl", "a\n"), b = try file("trip-20261201T231320Z-drive.jsonl", "b\n")
        queue.settle([try Sha256.hex(of: a)])
        let entries = queue.enqueue([a, b], seal: seal, now: t0)
        XCTAssertEqual(entries.map(\.name), ["trip-20261201T231320Z-drive.jsonl"], "what Delete sent logs removed does not go back by itself")
        queue.cancelAll()
        XCTAssertEqual(queue.load().entries, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: queue.sealedURL(entries[0]).path))
        XCTAssertEqual(queue.enqueue([a, b], seal: seal, now: t0).map(\.name), ["trip-20261201T231320Z-drive.jsonl"], "turned on again, what waited is queued again")
    }

    func testTheContributorIsOnlyInTheFileWhenGiven() throws {
        let log = DriveLog(folder: logs.appendingPathComponent("d", isDirectory: true))
        let day = ISO8601DateFormatter().date(from: "2026-12-02T10:00:00Z")!, utc = TimeZone(identifier: "UTC")!
        log.appendUse("search_opened", at: day, enabled: true, timeZone: utc, contributor: "c-1")
        log.appendUse("search_opened", at: day.addingTimeInterval(1), enabled: true, timeZone: utc, contributor: "c-1")
        let lines = try String(contentsOf: log.folder.appendingPathComponent("use-2026-12-02.jsonl"), encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, 3, "named once, on the day's first line")
        XCTAssertTrue(lines[0].contains("\"name\":\"contributor\"") && lines[0].contains("\"id\":\"c-1\""))
        let header = DriveLog.RecordingHeader(start: day, appVersion: "1", appBuild: "1", dataVersion: "d")
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(header), as: UTF8.self).contains("contributor"), "absent unless the switch is on")
    }
}
