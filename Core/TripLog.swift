import Foundation

/// A detailed-log file read back (Docs/REPORTS.md section 11): a guided trip with its header, or a manual recording, and its
/// fixes and events in time order. A torn last line, from a crash, is skipped.
public struct TripLog: Sendable {
    public var name: String
    public var header: DriveLog.Header?
    public var recording: DriveLog.RecordingHeader?
    public var fixes: [DriveLog.Fix] = []
    public var events: [DriveLog.Event] = []

    public static func read(_ url: URL) -> TripLog? {
        (try? String(contentsOf: url, encoding: .utf8)).flatMap { parse($0, name: url.lastPathComponent) }
    }

    /// Nil when the text has no header line.
    public static func parse(_ text: String, name: String) -> TripLog? {
        struct Kind: Decodable { var kind: String; var recording: String? }
        let decoder = JSONDecoder()
        var log = TripLog(name: name)
        for line in text.split(separator: "\n") {
            let data = Data(line.utf8)
            guard let kind = try? decoder.decode(Kind.self, from: data) else { continue }
            switch kind.kind {
            case "header" where kind.recording != nil: log.recording = try? decoder.decode(DriveLog.RecordingHeader.self, from: data)
            case "header": log.header = try? decoder.decode(DriveLog.Header.self, from: data)
            case "fix": if let fix = try? decoder.decode(DriveLog.Fix.self, from: data) { log.fixes.append(fix) }
            case "event": if let event = try? decoder.decode(DriveLog.Event.self, from: data) { log.events.append(event) }
            default: break
            }
        }
        guard log.header != nil || log.recording != nil else { return nil }
        log.fixes.sort { $0.t < $1.t }
        log.events.sort { $0.t < $1.t }
        return log
    }

    public var start: Double { header?.start ?? recording?.start ?? 0 }
    public var contributor: String? { header?.contributor ?? recording?.contributor }
    public var dataVersion: String { header?.dataVersion ?? recording?.dataVersion ?? "unknown" }
    public func event(_ name: String) -> DriveLog.Event? { events.last { $0.name == name } }

    /// The route in force over time: the one the trip started with, then each reroute's.
    public var routes: [(since: Double, route: DriveLog.RouteRecord)] {
        guard let header else { return [] }
        var all: [(Double, DriveLog.RouteRecord)] = []
        if let first = header.routes.first(where: { $0.label == header.startedWith }) ?? header.routes.first { all.append((header.start, first)) }
        for event in events where event.name == "reroute" {
            guard let value = event.data?["route"], let data = try? JSONEncoder().encode(value),
                  let route = try? JSONDecoder().decode(DriveLog.RouteRecord.self, from: data) else { continue }
            all.append((event.t, route))
        }
        return all
    }
}
