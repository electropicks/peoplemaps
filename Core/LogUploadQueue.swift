import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The queue behind "Send trip logs automatically" (Docs/REPORTS.md 4.9): finished detailed-log files, sealed on disk and waiting
/// for the app to hand them to a background upload. It has no network code. The caller makes each request, reports how it ended,
/// and keeps the batches so Delete sent logs reaches them. Nothing is queued unless the caller says the switch is on.
public struct LogUploadQueue: Sendable {
    /// A file that has waited this long is given up: it stays in the log on the phone and is not queued again.
    public static let dropAfter: TimeInterval = 14 * 86_400
    /// Files queued within a day share one batch, so Delete sent logs has one secret a day to keep.
    public static let batchLifetime: TimeInterval = 86_400
    static let firstDelay: TimeInterval = 300, longestDelay: TimeInterval = 6 * 3600

    public struct Entry: Codable, Equatable, Sendable {
        /// The log file's name, `trip-….jsonl`.
        public var name: String
        /// Of the plain file, to know it again.
        public var sha256: String
        /// Of the sealed bytes, the request's `X-Content-SHA256`.
        public var sealedSHA256: String
        public var bytes: Int
        public var batch: SentLogBatch
        public var queuedAt: Date
        public var attempts = 0
        public var notBefore: Date
        /// The key on the server and the sealed file's place in the queue folder; also the upload task's description.
        public var path: String { "\(batch.id)/\(name).enc" }
    }

    public struct State: Codable, Equatable, Sendable {
        public var entries: [Entry] = []
        /// Plain hashes that are done with: sent, given up, or not to be sent again. The last 2,000.
        public var settled: [String] = []
        public var batch: SentLogBatch?
        public var lastSent: Date?
        public init() {}
    }

    public enum Outcome: Equatable, Sendable {
        case sent(Entry)
        /// Still queued, for a later try.
        case retry(Entry)
        /// The server turned the token away: the caller discards it. Still queued.
        case needsToken(Entry)
        /// Given up; the log file on the phone is untouched.
        case dropped(Entry)
    }

    public let folder: URL
    public init(folder: URL) { self.folder = folder }

    private var stateURL: URL { folder.appendingPathComponent("queue.json") }
    public func sealedURL(_ entry: Entry) -> URL { folder.appendingPathComponent(entry.path) }

    public func load() -> State {
        (try? Data(contentsOf: stateURL)).flatMap { try? Self.decoder.decode(State.self, from: $0) } ?? State()
    }
    private func save(_ state: State) {
        var state = state
        state.settled = Array(state.settled.suffix(2000))
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        #if canImport(Darwin)
        var marked = folder, values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? marked.setResourceValues(values)
        #endif
        try? Self.encoder.encode(state).write(to: stateURL, options: .atomic)
    }
    private static let encoder: JSONEncoder = { let e = JSONEncoder(); e.dateEncodingStrategy = .secondsSince1970; e.outputFormatting = [.sortedKeys]; return e }()
    private static let decoder: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .secondsSince1970; return d }()

    // MARK: What may be queued

    /// The detailed-log files that will not change again: trips and recordings other than those being written, and app-use files
    /// of days before today. The usage log is not among them.
    public static func finished(_ urls: [URL], writing: Set<String> = [], now: Date = Date(), timeZone: TimeZone = .current) -> [URL] {
        let today = DriveLog.useFileName(day: now, timeZone: timeZone)
        return urls.filter { url in
            let name = url.lastPathComponent
            if name.hasPrefix("trip-") || name.hasPrefix("rec-") { return !writing.contains(name) }
            return name.hasPrefix("use-") && name < today
        }
    }

    /// Seals each file that is new and puts it in the queue. `alreadySent` holds the hashes Send to PeopleMaps sent by hand. A file
    /// too large for the server is settled without queueing. Returns the new entries.
    @discardableResult
    public func enqueue(_ urls: [URL], alreadySent: Set<String> = [], seal: LogSeal.Seal, now: Date = Date(), maxBytes: Int = LogUploader.maxBytes) -> [Entry] {
        var state = load()
        let known = Set(state.settled).union(alreadySent).union(state.entries.map(\.sha256))
        let fresh = LogFile.unsent(urls, sent: known)
        guard !fresh.isEmpty else { return [] }
        var batch = state.batch.flatMap { now.timeIntervalSince($0.sentAt) < Self.batchLifetime ? $0 : nil } ?? SentLogBatch(sentAt: now)
        // A day's batch never holds two files of one name: the server keys them by name.
        if state.entries.contains(where: { e in e.batch.id == batch.id && fresh.contains { $0.name == e.name } }) { batch = SentLogBatch(sentAt: now) }
        state.batch = batch
        var added: [Entry] = []
        for file in fresh {
            guard file.bytes <= maxBytes else { state.settled.append(file.sha256); continue }
            guard let plain = try? Data(contentsOf: file.url), Sha256.hexOf(plain) == file.sha256, let box = try? seal(plain, file.name) else { continue }
            let entry = Entry(name: file.name, sha256: file.sha256, sealedSHA256: Sha256.hexOf(box), bytes: box.count, batch: batch, queuedAt: now, notBefore: now)
            let url = sealedURL(entry)
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try box.write(to: url, options: .atomic)
            } catch { continue }
            state.entries.append(entry); added.append(entry)
        }
        save(state)
        return added
    }

    // MARK: Sending

    /// The entries whose turn has come, oldest first, after giving up those that waited past `dropAfter`.
    public func due(now: Date = Date()) -> [Entry] {
        var state = load()
        let old = state.entries.filter { now.timeIntervalSince($0.queuedAt) > Self.dropAfter }
        if !old.isEmpty {
            for entry in old { remove(entry, from: &state, settle: true) }
            save(state)
        }
        return state.entries.filter { $0.notBefore <= now }.sorted { $0.queuedAt < $1.queuedAt }
    }

    /// The upload of one entry, for `uploadTask(with:fromFile:)` with `sealedURL(entry)`.
    public static func request(_ entry: Entry, base: URL = WorkerSource.defaultBase, token: String, cellular: Bool) -> URLRequest {
        var request = URLRequest(url: base.appendingPathComponent("v1/logs/\(entry.path)"))
        request.httpMethod = "PUT"
        request.allowsCellularAccess = cellular
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue(entry.sealedSHA256, forHTTPHeaderField: "X-Content-SHA256")
        request.setValue(Sha256.hexOf(Data(entry.batch.secret.utf8)), forHTTPHeaderField: "X-Delete-SHA256")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }

    /// Records how an upload ended: `status` is the server's answer, nil when the request never got one. Nil for a path not queued.
    @discardableResult
    public func finish(path: String, status: Int?, retryAfter: Int? = nil, now: Date = Date()) -> Outcome? {
        var state = load()
        guard let i = state.entries.firstIndex(where: { $0.path == path }) else { return nil }
        var entry = state.entries[i]
        let outcome: Outcome
        switch status {
        case 200, 201:
            remove(entry, from: &state, settle: true)
            state.lastSent = now
            outcome = .sent(entry)
        case 400, 404, 409, 413:
            // The server will never take this file as it is.
            remove(entry, from: &state, settle: true)
            outcome = .dropped(entry)
        case 401:
            // The first refusal is most often an expired token, so the next try may come at once.
            entry.notBefore = now.addingTimeInterval(entry.attempts == 0 ? 0 : Self.delay(entry.attempts))
            entry.attempts += 1
            state.entries[i] = entry
            outcome = .needsToken(entry)
        default:
            entry.notBefore = now.addingTimeInterval(max(Self.delay(entry.attempts), TimeInterval(retryAfter ?? 0)))
            entry.attempts += 1
            state.entries[i] = entry
            outcome = .retry(entry)
        }
        save(state)
        return outcome
    }

    static func delay(_ attempts: Int) -> TimeInterval { min(longestDelay, firstDelay * pow(2, Double(min(attempts, 16)))) }

    private func remove(_ entry: Entry, from state: inout State, settle: Bool) {
        state.entries.removeAll { $0.path == entry.path }
        if settle { state.settled.append(entry.sha256) }
        let url = sealedURL(entry)
        try? FileManager.default.removeItem(at: url)
        let batchFolder = url.deletingLastPathComponent()
        if (try? FileManager.default.contentsOfDirectory(atPath: batchFolder.path))?.isEmpty == true { try? FileManager.default.removeItem(at: batchFolder) }
    }

    // MARK: Stopping

    /// Files with these contents are never queued: what Delete sent logs took off the server must not go back by itself.
    public func settle(_ hashes: [String]) {
        guard !hashes.isEmpty else { return }
        var state = load()
        state.settled.append(contentsOf: hashes)
        save(state)
    }

    /// The switch was turned off: forgets what waits and deletes the sealed copies. What was settled stays settled.
    public func cancelAll() {
        var state = load()
        for entry in state.entries { remove(entry, from: &state, settle: false) }
        state.batch = nil
        save(state)
    }
}
