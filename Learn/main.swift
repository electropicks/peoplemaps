import Foundation
import PeoplemapsCore
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

// peoplemaps-learn: measures the app's time estimates against pulled trip logs (Docs/LEARNING.md). It reads the plain trip files
// `npm run pull-logs` leaves on the owner's Mac, runs each extractor over each trip, keeps the rows in a SQLite file beside
// them, and prints how far the estimates are off. It changes nothing in the app. Real logs and the store stay out of the repository.
//   peoplemaps-learn ingest FOLDER [--prune] [--graph FILE]...   read trip-*.jsonl and rec-*.jsonl under FOLDER
//   peoplemaps-learn report [--json]                             how estimates compare, in totals only
//   peoplemaps-learn forget (--contributor ID | --trip NAME) [--logs FOLDER]
//                                                                drop a sender's or a trip's rows, and with --logs its raw files too
// Common: --store FILE (default ~/atrium/peoplemaps/learn/observations.sqlite), --criteria FILE (default: built in).
// --prune also drops trips whose file is no longer under FOLDER, so rows go when their raw trip goes.

func fail(_ message: String) -> Never { FileHandle.standardError.write(Data((message + "\n").utf8)); exit(1) }

var args = Array(CommandLine.arguments.dropFirst())
@MainActor func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    let value = args[i + 1]
    args.removeSubrange(i...i + 1)
    return value
}
@MainActor func flag(_ name: String) -> Bool { args.firstIndex(of: name).map { args.remove(at: $0); return true } ?? false }

let home = FileManager.default.homeDirectoryForCurrentUser
let storeURL = option("--store").map { URL(fileURLWithPath: $0) } ?? home.appendingPathComponent("atrium/peoplemaps/learn/observations.sqlite")
var criteria = Criteria()
if let path = option("--criteria") {
    guard let data = FileManager.default.contents(atPath: path), let read = try? JSONDecoder().decode(Criteria.self, from: data) else { fail("can't read criteria at \(path)") }
    criteria = read
}

// MARK: Store

@MainActor final class Store {
    nonisolated(unsafe) private var db: OpaquePointer?
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(_ url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard sqlite3_open(url.path, &db) == SQLITE_OK else { fail("can't open \(url.path)") }
        run("""
            CREATE TABLE IF NOT EXISTS trips (sha TEXT PRIMARY KEY, name TEXT NOT NULL, kind TEXT NOT NULL, start REAL NOT NULL, mode TEXT,
                contributor TEXT, data_version TEXT, has_graph INTEGER NOT NULL, fixes INTEGER NOT NULL);
            CREATE TABLE IF NOT EXISTS runs (trip TEXT NOT NULL, extractor TEXT NOT NULL, version INTEGER NOT NULL, criteria INTEGER NOT NULL,
                has_graph INTEGER NOT NULL, PRIMARY KEY (trip, extractor));
            CREATE TABLE IF NOT EXISTS observations (trip TEXT NOT NULL, extractor TEXT NOT NULL, t REAL NOT NULL, data TEXT NOT NULL);
            CREATE INDEX IF NOT EXISTS observations_by ON observations(extractor, trip);
            """)
    }
    deinit { sqlite3_close(db) }

    func run(_ sql: String) { if sqlite3_exec(db, sql, nil, nil, nil) != SQLITE_OK { fail("sqlite: \(String(cString: sqlite3_errmsg(db)))") } }

    @discardableResult
    func query(_ sql: String, _ values: [Any?] = [], row: ((OpaquePointer) -> Void)? = nil) -> Int {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { fail("sqlite: \(String(cString: sqlite3_errmsg(db)))") }
        defer { sqlite3_finalize(statement) }
        for (i, value) in values.enumerated() {
            let at = Int32(i + 1)
            switch value {
            case let v as String: sqlite3_bind_text(statement, at, v, -1, transient)
            case let v as Int: sqlite3_bind_int64(statement, at, Int64(v))
            case let v as Double: sqlite3_bind_double(statement, at, v)
            case let v as Bool: sqlite3_bind_int64(statement, at, v ? 1 : 0)
            default: sqlite3_bind_null(statement, at)
            }
        }
        while sqlite3_step(statement) == SQLITE_ROW { row?(statement) }
        return Int(sqlite3_changes(db))
    }

    func text(_ row: OpaquePointer, _ column: Int32) -> String { sqlite3_column_text(row, column).map { String(cString: $0) } ?? "" }

    func forget(trip sha: String) {
        for table in ["observations", "runs"] { query("DELETE FROM \(table) WHERE trip = ?", [sha]) }
        query("DELETE FROM trips WHERE sha = ?", [sha])
    }

    /// Every row of one extractor, as decoded JSON objects.
    func rows(_ extractor: String) -> [[String: Any]] {
        var all: [[String: Any]] = []
        query("SELECT data FROM observations WHERE extractor = ?", [extractor]) { row in
            if let object = try? JSONSerialization.jsonObject(with: Data(self.text(row, 0).utf8)) as? [String: Any] { all.append(object) }
        }
        return all
    }
}

// MARK: Commands

@MainActor func ingest(_ folder: URL, prune: Bool, graphFiles: [String]) {
    var graphs: [LearnGraph] = []
    for path in graphFiles {
        guard let graph = try? StreetGraph.load(URL(fileURLWithPath: path)) else { fail("can't read the graph at \(path)") }
        graphs.append(LearnGraph(graph))
    }
    if let bundled = try? StreetGraph.bundled() { graphs.append(LearnGraph(bundled)) }

    let matchers = graphs.map(RoadMatcher.init)

    let store = Store(storeURL)
    let files = (FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? [])
        .filter { ($0.lastPathComponent.hasPrefix("trip-") || $0.lastPathComponent.hasPrefix("rec-")) && $0.pathExtension == "jsonl" }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    var seen = Set<String>(), fresh = 0, rows = 0, unreadable = 0
    store.run("BEGIN")
    for url in files {
        guard let sha = try? Sha256.hex(of: url) else { unreadable += 1; continue }
        guard !seen.contains(sha) else { continue }   // the same trip pulled twice
        seen.insert(sha)
        var done: [String: (version: Int, criteria: Int, graph: Bool)] = [:]
        store.query("SELECT extractor, version, criteria, has_graph FROM runs WHERE trip = ?", [sha]) { row in
            done[store.text(row, 0)] = (Int(sqlite3_column_int64(row, 1)), Int(sqlite3_column_int64(row, 2)), sqlite3_column_int64(row, 3) != 0)
        }
        // Skip the parse when every extractor already ran at this version, under these criteria, with a graph.
        if Extractors.all.allSatisfy({ e in done[e.name].map { $0.version == e.version && $0.criteria == criteria.version && $0.graph } ?? false }) { continue }
        guard let log = TripLog.read(url) else { unreadable += 1; continue }
        let trip = MatchedTrip(log, graphs: graphs, criteria: criteria)
        // A recording has no route: it is read as the drives it matches, on the graph that covers most of it.
        let drives = zip(graphs, matchers).map { graph, matcher in matcher.drives(in: log, criteria: criteria).map { MatchedTrip($0, graphs: [graph], criteria: criteria) } }
            .max { a, b in a.reduce(0) { $0 + $1.fixes.count } < b.reduce(0) { $0 + $1.fixes.count } } ?? []
        let hasGraph = trip.edges.contains { $0 != nil } || !drives.isEmpty
        store.query("INSERT OR REPLACE INTO trips VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
                    [sha, log.name, log.header == nil ? "recording" : "trip", log.start, log.header?.mode.rawValue, log.contributor, log.dataVersion, hasGraph, trip.fixes.count])
        var ran = false
        for extractor in Extractors.all {
            if let d = done[extractor.name], d.version == extractor.version, d.criteria == criteria.version, d.graph == hasGraph { continue }
            store.query("DELETE FROM observations WHERE trip = ? AND extractor = ?", [sha, extractor.name])
            // Stops come from the whole recording, so those between drives are kept.
            let sources = drives.isEmpty || extractor.name == "stop" ? [trip] : drives
            for o in sources.flatMap({ extractor.observations(from: $0, criteria: criteria) }) {
                guard let data = try? encoder.encode(o.values) else { continue }
                store.query("INSERT INTO observations VALUES (?, ?, ?, ?)", [sha, extractor.name, o.t, String(decoding: data, as: UTF8.self)])
                rows += 1
            }
            store.query("INSERT OR REPLACE INTO runs VALUES (?, ?, ?, ?, ?)", [sha, extractor.name, extractor.version, criteria.version, hasGraph])
            ran = true
        }
        if ran { fresh += 1 }
    }
    var gone = 0
    if prune {
        var known: [String] = []
        store.query("SELECT sha FROM trips") { known.append(store.text($0, 0)) }
        for sha in known where !seen.contains(sha) { store.forget(trip: sha); gone += 1 }
    }
    store.run("COMMIT")
    print("\(files.count) files under \(folder.path): \(fresh) read, \(rows) rows written" + (unreadable > 0 ? ", \(unreadable) unreadable" : "") + (prune ? ", \(gone) dropped" : ""))
}

@MainActor func median(_ values: [Double]) -> Double {
    let s = values.sorted()
    return s.isEmpty ? .nan : s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
}
@MainActor func num(_ row: [String: Any], _ key: String) -> Double { (row[key] as? NSNumber)?.doubleValue ?? .nan }
@MainActor func word(_ row: [String: Any], _ key: String) -> String { row[key] as? String ?? "?" }
@MainActor func yes(_ row: [String: Any], _ key: String) -> Bool { (row[key] as? NSNumber)?.boolValue ?? false }
@MainActor func grouped(_ rows: [[String: Any]], by key: ([String: Any]) -> String) -> [(String, [[String: Any]])] {
    Dictionary(grouping: rows, by: key).sorted { $0.key < $1.key }
}

@MainActor func report(json: Bool) {
    let store = Store(storeURL)
    var trips = 0, recordings = 0, days = Set<Int>(), withGraph = 0
    store.query("SELECT kind, start, has_graph FROM trips") { row in
        if store.text(row, 0) == "trip" { trips += 1 } else { recordings += 1 }
        withGraph += Int(sqlite3_column_int64(row, 2))
        days.insert(Int(sqlite3_column_double(row, 1) / 86_400))
    }
    let few = criteria.minSamples
    var out: [String: Any] = ["trips": trips, "recordings": recordings, "days": days.count, "tripsWithGraph": withGraph, "criteria": criteria.version]
    var lines = ["PeopleMaps estimates against real trips: \(trips) trip\(trips == 1 ? "" : "s"), \(recordings) recording\(recordings == 1 ? "" : "s"), \(days.count) day\(days.count == 1 ? "" : "s") (criteria v\(criteria.version))",
                 "Every figure is a total over trips. Groups with fewer than \(few) rows show their count only.", ""]
    func figure(_ n: Int, _ text: @autoclosure () -> String) -> String { n >= few ? text() : "too few yet" }
    func percent(_ x: Double) -> String { String(format: "%+.0f%%", x * 100) }

    lines.append("Whole trips that arrived with no reroute or errand: time taken against the estimate")
    var whole: [[String: Any]] = []
    for (mode, rows) in grouped(store.rows("trip_eta").filter { yes($0, "usable") }, by: { word($0, "mode") }) {
        let errors = rows.map { (num($0, "actual") - num($0, "estimate")) / num($0, "estimate") }
        let bias = median(errors), spread = median(errors.map(abs))
        whole.append(["mode": mode, "n": rows.count, "medianError": bias, "medianAbsoluteError": spread])
        lines.append("  \(mode.padding(toLength: 6, withPad: " ", startingAt: 0)) n=\(rows.count)  " + figure(rows.count, "median error \(percent(bias)), median size of error \(percent(spread).dropFirst())"))
    }
    if whole.isEmpty { lines.append("  none yet") }
    out["wholeTrips"] = whole

    lines += ["", "Every drive, recordings matched to roads included: time taken / time estimated for the roads driven"]
    var drives: [[String: Any]] = []
    for (mode, rows) in grouped(store.rows("drive_time"), by: { word($0, "mode") }) {
        let taken = rows.reduce(0) { $0 + num($1, "seconds") }, estimated = rows.reduce(0) { $0 + num($1, "estimate") }
        let km = rows.reduce(0) { $0 + num($1, "meters") } / 1000, spread = median(rows.map { abs(num($0, "seconds") / num($0, "estimate") - 1) })
        drives.append(["mode": mode, "n": rows.count, "km": km, "ratio": taken / estimated, "medianAbsoluteError": spread])
        lines.append("  \(mode.padding(toLength: 6, withPad: " ", startingAt: 0)) n=\(rows.count)  " + figure(rows.count, String(format: "%.1f km, ratio %.2f, median size of error %.0f%%", km, taken / estimated, spread * 100)))
    }
    if drives.isEmpty { lines.append("  none yet") }
    out["drives"] = drives

    lines += ["", "Road segments driven end to end: time taken / time estimated, by kind of road"]
    var edges: [[String: Any]] = []
    for (key, rows) in grouped(store.rows("edge_time"), by: { "\(word($0, "mode")) \(word($0, "highway"))" }) {
        let taken = rows.reduce(0) { $0 + num($1, "seconds") }, estimated = rows.reduce(0) { $0 + num($1, "estimate") }
        let km = rows.reduce(0) { $0 + num($1, "meters") } / 1000
        let ratio = estimated > 0 ? taken / estimated : .nan
        edges.append(["group": key, "n": rows.count, "km": km, "ratio": ratio])
        lines.append("  \(key.padding(toLength: 24, withPad: " ", startingAt: 0)) n=\(rows.count)  " + figure(rows.count, String(format: "%.1f km, ratio %.2f", km, ratio)))
    }
    if edges.isEmpty { lines.append("  none yet") }
    out["edges"] = edges

    lines += ["", "Junctions: seconds lost on the approach (average, as the model charges one), against what the time model charges"]
    var junctions: [[String: Any]] = []
    for (key, rows) in grouped(store.rows("junction_delay"), by: { "\(word($0, "mode")) \(word($0, "control")) \(word($0, "movement"))" }) {
        // An average: half the greens cost nothing, so a median would hide every red.
        let lost = rows.reduce(0) { $0 + num($1, "excess") } / Double(rows.count), model = rows.reduce(0) { $0 + num($1, "estimate") } / Double(rows.count)
        junctions.append(["group": key, "n": rows.count, "meanLost": lost, "meanModel": model])
        lines.append("  \(key.padding(toLength: 24, withPad: " ", startingAt: 0)) n=\(rows.count)  " + figure(rows.count, String(format: "lost %.1f s, model %.1f s", lost, model)))
    }
    if junctions.isEmpty { lines.append(withGraph == 0 && trips + recordings > 0 ? "  none: nothing matched a graph given with --graph" : "  none yet") }
    out["junctions"] = junctions

    let stops = store.rows("stop").filter { !yes($0, "atEnd") }
    let traffic = stops.filter { !yes($0, "errand") }
    let seconds = traffic.reduce(0) { $0 + num($1, "seconds") }
    out["stops"] = ["n": traffic.count, "seconds": seconds, "errands": stops.count - traffic.count]
    lines += ["", "Stops of \(Int(criteria.minStopSeconds)) s or more on the way: \(traffic.count), \(Int((seconds / 60).rounded())) min in all (\(stops.count - traffic.count) errands left out)"]

    if json {
        let data = (try? JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted, .sortedKeys])) ?? Data()
        print(String(decoding: data, as: UTF8.self))
    } else {
        print(lines.joined(separator: "\n"))
    }
}

@MainActor func forget(contributor: String?, name: String?, logs: URL?) {
    let store = Store(storeURL)
    var shas = Set<String>()
    if let contributor { store.query("SELECT sha FROM trips WHERE contributor = ?", [contributor]) { shas.insert(store.text($0, 0)) } }
    if let name { store.query("SELECT sha FROM trips WHERE name = ?", [name]) { shas.insert(store.text($0, 0)) } }
    store.run("BEGIN")
    shas.forEach(store.forget)
    store.run("COMMIT")
    var files = 0
    if let logs {
        // By contents, so a trip pulled twice goes from both folders.
        for case let url as URL in FileManager.default.enumerator(at: logs, includingPropertiesForKeys: nil) ?? .init() where url.pathExtension == "jsonl" {
            if let sha = try? Sha256.hex(of: url), shas.contains(sha), (try? FileManager.default.removeItem(at: url)) != nil { files += 1 }
        }
    }
    print("dropped \(shas.count) trips from the store" + (logs == nil ? "; their raw files are still in the logs folder (pass --logs FOLDER to delete them too)" : " and \(files) raw files"))
}

let usage = "usage: peoplemaps-learn ingest FOLDER [--prune] [--graph FILE]... | report [--json] | forget (--contributor ID | --trip NAME) [--logs FOLDER]  [--store FILE] [--criteria FILE]"
guard let command = args.first else { fail(usage) }
args.removeFirst()
switch command {
case "ingest":
    var graphs: [String] = []
    while let g = option("--graph") { graphs.append(g) }
    let prune = flag("--prune")
    guard args.count == 1 else { fail(usage) }
    ingest(URL(fileURLWithPath: args[0]), prune: prune, graphFiles: graphs)
case "report":
    let json = flag("--json")
    guard args.isEmpty else { fail(usage) }
    report(json: json)
case "forget":
    let contributor = option("--contributor"), name = option("--trip"), logs = option("--logs").map { URL(fileURLWithPath: $0) }
    guard args.isEmpty, contributor != nil || name != nil else { fail(usage) }
    forget(contributor: contributor, name: name, logs: logs)
default: fail(usage)
}
