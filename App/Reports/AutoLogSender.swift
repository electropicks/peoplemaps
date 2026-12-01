import Foundation
import Observation
import PeoplemapsCore

/// "Send trip logs automatically" (Docs/REPORTS.md 4.9): off by default, and only with the detailed log on. Finished trips,
/// recordings and past days' app-use files are sealed into `LogUploadQueue` and handed to a background `URLSession`, which
/// sends them when iOS finds the moment. The files, the sealing and the Worker's route are those of Send to PeopleMaps.
@MainActor @Observable
final class AutoLogSender {
    static let shared = AutoLogSender()
    static let enabledKey = "autoSendLogs", cellularKey = "autoSendLogsCellular", contributorKey = "logContributorID"
    static let backgroundIdentifier = "electrocorp.peoplemaps.logs"
    /// Where Send to PeopleMaps keeps the detailed log's sent hashes and batches (`LogSender`): Delete sent logs reads them there.
    static let sentKey = "driveLogSentHashes"

    let queue = LogUploadQueue(folder: AppFiles.folder("log-upload-queue"))
    private(set) var waiting = 0
    private(set) var lastSent: Date?
    @ObservationIgnored private var working = false
    @ObservationIgnored private var backgroundCompletion: (() -> Void)?
    @ObservationIgnored private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.background(withIdentifier: Self.backgroundIdentifier)
        configuration.sessionSendsLaunchEvents = true
        configuration.isDiscretionary = false
        return URLSession(configuration: configuration, delegate: Delegate(), delegateQueue: nil)
    }()
    @ObservationIgnored private let authorizer = DownloadAuthorizer(
        client: AttestClient(baseURL: WorkerSource.defaultBase, service: DeviceCheckAttestService()), store: KeychainDownloadTokenStore())

    private static var defaults: UserDefaults { ExploreView.voiceStore }
    /// On only while the detailed log is: there is nothing else to send.
    static var enabled: Bool { defaults.bool(forKey: enabledKey) && DriveLogger.enabled }
    /// Where App Attest is missing (the Simulator) nothing can be sent, as for Send to PeopleMaps.
    static var deviceCanSend: Bool { DeviceCheckAttestService().isSupported }

    /// The random ID written into new log files while the switch is on, made on first use. Turning the switch off forgets it,
    /// so turning it on again starts a new one.
    static var contributor: String? {
        guard enabled else { return nil }
        if let id = defaults.string(forKey: contributorKey) { return id }
        let id = UUID().uuidString.lowercased()
        defaults.set(id, forKey: contributorKey)
        return id
    }

    /// "3 waiting to send", "Last sent today at 14:02", or nil when there is nothing to say yet.
    var status: String? {
        if waiting > 0 { return "\(waiting) waiting to send" }
        return lastSent.map { "Last sent \($0.formatted(.relative(presentation: .named)))" }
    }

    func refresh() {
        let state = queue.load()
        waiting = state.entries.count; lastSent = state.lastSent
    }

    /// Queues what has finished and starts what is due. Called when a trip or recording ends, when the app comes to the front and
    /// when the switch goes on. Does nothing with the switch off.
    func kick() {
        guard Self.enabled, Self.deviceCanSend, !working else { return refresh() }
        working = true
        let urls = DriveLogger.log.allFiles(), writing = Self.writing, queue = queue
        let sentByHand = Set(Self.defaults.stringArray(forKey: Self.sentKey) ?? [])
        let cellular = Self.defaults.bool(forKey: Self.cellularKey)
        Task {
            defer { working = false; refresh() }
            let due = await Task.detached(priority: .utility) {
                queue.enqueue(LogUploadQueue.finished(urls, writing: writing), alreadySent: sentByHand, seal: LogSeal.toOwner)
                return queue.due()
            }.value
            guard !due.isEmpty else { return }
            let running = Set(await session.allTasks.compactMap(\.taskDescription))
            let fresh = due.filter { !running.contains($0.path) }
            guard !fresh.isEmpty, Self.enabled, let token = try? await authorizer.token() else { return }
            for entry in fresh {
                let task = session.uploadTask(with: LogUploadQueue.request(entry, token: token, cellular: cellular), fromFile: queue.sealedURL(entry))
                task.taskDescription = entry.path
                task.resume()
            }
        }
    }

    /// The trip and recording files still being written, which are not queued.
    private static var writing: Set<String> {
        Set([DriveLogger.trip?.url.lastPathComponent, ManualRecorder.shared.openFileName].compactMap { $0 })
    }

    /// The switch went off, or the detailed log did: nothing waits, nothing in flight goes on, and the ID is forgotten.
    func turnedOff() {
        session.getAllTasks { $0.forEach { $0.cancel() } }
        queue.cancelAll()
        Self.defaults.removeObject(forKey: Self.contributorKey)
        refresh()
    }

    /// Delete sent logs took these off the server; they must not go back by themselves.
    func deletedFromServer(_ hashes: [String]) { queue.settle(hashes) }

    func setBackgroundCompletion(_ completion: @escaping () -> Void) {
        backgroundCompletion = completion
        _ = session   // recreating the session is what delivers the waiting events
    }

    fileprivate func finished(path: String, status: Int?, retryAfter: Int?, token: String?, cancelled: Bool) {
        guard !cancelled else { return }
        switch queue.finish(path: path, status: status, retryAfter: retryAfter) {
        case let .sent(entry)?:
            // Remembered where Send to PeopleMaps remembers, so it is not sent again by hand and Delete sent logs reaches it.
            let d = Self.defaults
            d.set(Array(((d.stringArray(forKey: Self.sentKey) ?? []) + [entry.sha256]).suffix(2000)), forKey: Self.sentKey)
            let key = Self.sentKey + ".batches"
            var batches = d.data(forKey: key).flatMap { try? JSONDecoder().decode([SentLogBatch].self, from: $0) } ?? []
            if !batches.contains(where: { $0.id == entry.batch.id }) {
                batches.append(entry.batch)
                d.set(try? JSONEncoder().encode(batches), forKey: key)
            }
        case .needsToken?:
            if let token { Task { await authorizer.rejected(token); kick() } }
        case .retry?, .dropped?, nil: break
        }
        refresh()
    }

    fileprivate func eventsFinished() {
        let completion = backgroundCompletion
        backgroundCompletion = nil
        completion?()
    }

    private final class Delegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            guard let path = task.taskDescription else { return }
            let http = task.response as? HTTPURLResponse
            let status = error == nil ? http?.statusCode : nil
            let retryAfter = http?.value(forHTTPHeaderField: "Retry-After").flatMap { Int($0) }
            let token = task.originalRequest?.value(forHTTPHeaderField: "Authorization").map { String($0.dropFirst("Bearer ".count)) }
            let cancelled = (error as? URLError)?.code == .cancelled
            Task { @MainActor in AutoLogSender.shared.finished(path: path, status: status, retryAfter: retryAfter, token: token, cancelled: cancelled) }
        }

        func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
            Task { @MainActor in AutoLogSender.shared.eventsFinished() }
        }
    }
}
