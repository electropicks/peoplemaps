import Foundation
#if canImport(SQLite3)
import SQLite3
#else
import CSQLite
#endif

/// Offline search over the bundled index of OpenStreetMap places and street addresses plus Overture Maps
/// businesses, built by Scripts/build_search.py. Ranked by text match, then category weight (landmarks and
/// parks over shops, addresses last), then distance from a supplied point. Falls back to typo correction
/// when nothing matches.
public final class SearchIndex: @unchecked Sendable {
    /// Entries in the index: named places plus addresses.
    public let count: Int
    /// "OpenStreetMap, Oct 2026": the source and date of the OSM extract. Each `Place.source` names its own row's
    /// source ("Overture (Foursquare), Oct 2026" for a business from Overture, dated by the release).
    public let source: String
    /// "osm-2026-10-29": the OSM extract's date, for problem reports; "osm-unknown" when the index has none.
    public let dataVersion: String
    private let overtureDate: String?
    /// The row columns to select; indexes built before the per-row `source` column are all OpenStreetMap.
    private let columns: String
    private let db: OpaquePointer
    private let lock = NSLock()
    /// The importer's per-mode graph nodes; ignored when the index was built against another graph.
    private let snapsMatchGraph: Bool
    private var vocabulary: [(term: String, docs: Int)]?
    private var last: (key: String, results: [Place])?

    /// The bundled index, opened without the decoded graph (`graphNodes` is the header's node count), inflated once into `directory` (Caches by default) and reused on later launches.
    public static func bundled(graphNodes: Int? = nil, directory: URL? = nil) throws -> SearchIndex {
        // A downloaded region carries its index already inflated.
        if let inflated = RegionSelection.file("seattle-search.sqlite") { return try SearchIndex(opening: inflated, graphNodeCount: graphNodes) }
        guard let url = Bundle.dataFile("seattle-search.sqlite", "gz") else { throw RoutingError.missingData }
        let folder = try directory ?? FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        // Only the 8-byte trailer is read to name the file; the gzip is read in full only on a launch that has to inflate it.
        let reader = try FileHandle(forReadingFrom: url)
        defer { try? reader.close() }
        let size = try reader.seekToEnd()
        guard size >= 18 else { throw RoutingError.missingData }
        try reader.seek(toOffset: size - 8)
        let trailer = try reader.read(upToCount: 8) ?? Data()
        return try SearchIndex(trailer: trailer, inflate: { (try? Data(contentsOf: url))?.gunzipped() }, graphNodeCount: graphNodes, directory: folder)
    }

    public convenience init(gzipped: Data, graphNodeCount: Int?, directory: URL) throws {
        guard gzipped.count >= 18 else { throw RoutingError.missingData }
        try self.init(trailer: gzipped.suffix(8), inflate: { gzipped.gunzipped() }, graphNodeCount: graphNodeCount, directory: directory)
    }

    private convenience init(trailer: Data, inflate: () -> Data?, graphNodeCount: Int?, directory: URL) throws {
        // The gzip trailer's CRC-32 and size name the inflated file, so a new build never reuses a stale one.
        guard trailer.count == 8 else { throw RoutingError.missingData }
        let key = trailer.map { String(format: "%02x", $0) }.joined()
        let file = directory.appendingPathComponent("seattle-search-\(key).sqlite")
        if !FileManager.default.fileExists(atPath: file.path) {
            guard let sqlite = inflate() else { throw RoutingError.missingData }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try sqlite.write(to: file, options: .atomic)
            for old in (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
            where old.lastPathComponent.hasPrefix("seattle-search-") && old.lastPathComponent != file.lastPathComponent {
                try? FileManager.default.removeItem(at: old)
            }
        }
        try self.init(opening: file, graphNodeCount: graphNodeCount)
    }

    /// Opens an inflated index file read-only.
    private init(opening file: URL, graphNodeCount: Int?) throws {
        var handle: OpaquePointer?
        let uri = "file:\(file.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? file.path)?immutable=1"
        guard sqlite3_open_v2(uri, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let handle else {
            sqlite3_close(handle); throw RoutingError.missingData
        }
        db = handle
        var meta: [String: String] = [:]
        Self.rows(db, "SELECT key, value FROM meta", []) { meta[Self.text($0, 0) ?? ""] = Self.text($0, 1) }
        var total = 0
        Self.rows(db, "SELECT count(*) FROM entries", []) { total = Int(sqlite3_column_int64($0, 0)) }
        guard meta["schemaVersion"] == "1", total > 0 else { sqlite3_close(db); throw RoutingError.missingData }
        count = total
        snapsMatchGraph = graphNodeCount.map { String($0) == meta["graphNodes"] } ?? false
        source = [meta["source"], Self.monthYear(meta["sourceDate"])].compactMap { $0 }.joined(separator: ", ")
        overtureDate = Self.monthYear(meta["overtureDate"])
        dataVersion = "osm-" + (meta["sourceDate"] ?? "unknown")
        var hasSource = false
        Self.rows(db, "SELECT 1 FROM pragma_table_info('entries') WHERE name = 'source'", []) { _ in hasSource = true }
        columns = "osm, kind, name, category, address, lat, lon, walk, bike, drive, " + (hasSource ? "source" : "NULL")
    }

    deinit { sqlite3_close(db) }

    /// Lowercased, accents and apostrophes removed, "&" spelled "and", other punctuation to spaces.
    /// Must match `fold` in Scripts/build_search.py, which normalises the indexed text the same way.
    public static func normalize(_ text: String) -> String {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).lowercased()
            .replacingOccurrences(of: "['’`]", with: "", options: .regularExpression)
            .replacingOccurrences(of: "&", with: " and ")
        return folded.split(whereSeparator: { !($0.isLetter || $0.isNumber) }).joined(separator: " ")
    }

    /// Up to `limit` matches for text typed so far. Every word is a prefix ("fre ave" finds "Fremont Avenue"); a place named
    /// exactly what was typed ranks first ("fremont" is the neighbourhood before "Fremont Brewing").
    /// A leading house number ("3400 fremont ave n", "3400 fremont #2") ranks that exact address first, or the
    /// nearest numbers on that street when the exact one isn't mapped.
    public func search(_ query: String, near: Coordinate? = nil, limit: Int = 60) -> [Place] {
        lock.lock(); defer { lock.unlock() }
        // Views ask again on every redraw while the text is unchanged, so the last answer is kept.
        let key = "\(query)|\(near?.lat ?? 0)|\(near?.lon ?? 0)|\(limit)"
        if let last, last.key == key { return last.results }
        let began = DispatchTime.now().uptimeNanoseconds
        let results = lookUp(query, near: near, limit: limit)
        AppEvents.shared.log(.search, "search", coalesce: true, ["ms": Double(DispatchTime.now().uptimeNanoseconds - began) / 1e6, "results": Double(results.count)])
        last = (key, results)
        return results
    }

    private func lookUp(_ query: String, near: Coordinate?, limit: Int) -> [Place] {
        let (text, unit) = Self.splitUnit(query)
        var tokens = Self.normalize(text).split(separator: " ").map(String.init)
        guard !tokens.isEmpty else { return [] }
        var results = run(tokens, unit: unit, near: near, limit: limit)
        let byCategory = categoryMatches(tokens, near: near, limit: limit)
        if results.isEmpty, byCategory.isEmpty {
            if let pasted = postalAddress(query, near: near, limit: limit) { return pasted }
            if let corrected = correct(tokens), corrected != tokens {
                tokens = corrected
                results = run(tokens, unit: unit, near: near, limit: limit)
            }
        } else if byCategory.isEmpty, Self.isHouseNumber(tokens[0]), !results.contains(where: { $0.kind == .address }),
                  let pasted = postalAddress(query, exact: true, near: near, limit: limit) {
            // "400 E Pine St, Seattle" finds a place there with Seattle in its name; the address itself still leads.
            let ids = Set(pasted.map(\.id))
            results = Array((pasted + results.filter { !ids.contains($0.id) }).prefix(limit))
        }
        guard !byCategory.isEmpty else { return results }
        // Category words ("gas station") list their places after the name matches, ahead of text found only in a
        // category or address ("gas" in "gastroenterology").
        let named = results.filter { place in
            let words = Self.normalize(place.name).split(separator: " ")
            return tokens.allSatisfy { token in words.contains { $0.hasPrefix(token) } }
        }
        let ids = Set(named.map(\.id)), rest = results.filter { !ids.contains($0.id) }
        let categoryIDs = Set(byCategory.map(\.id))
        return Array((named + byCategory.filter { !ids.contains($0.id) } + rest.filter { !categoryIDs.contains($0.id) }).prefix(limit))
    }

    /// Category words people type, as the index categories they mean. `glob` patterns match whole categories
    /// ("*_restaurant" is every cuisine). Keys are `normalize`d; a plural is tried without its "s".
    private static let categoryWords: [(words: [String], categories: [String], glob: [String])] = [
        (["gas", "gas station", "gasoline", "petrol", "fuel"], ["fuel"], []),
        (["coffee", "coffee shop", "coffeeshop", "cafe", "espresso"], ["cafe", "coffee"], []),
        (["grocery", "groceries", "grocery store", "supermarket"], ["supermarket", "grocery", "greengrocer"], []),
        (["convenience store", "corner store"], ["convenience"], []),
        (["pharmacy", "drugstore", "drug store", "chemist"], ["pharmacy", "drugstore", "chemist"], []),
        (["park", "playground"], ["park", "dog_park", "playground", "skate_park"], []),
        (["restaurant", "food", "dinner", "lunch"], ["restaurant", "fast_food", "food_court", "diner"], ["*_restaurant"]),
        (["bar", "pub", "brewery"], ["bar", "pub", "brewery", "tapas_bar"], []),
        (["bakery"], ["bakery", "pastry"], []),
        (["bank", "atm"], ["bank", "atm"], []),
        (["hospital", "emergency room", "urgent care"], ["hospital", "emergency_department", "urgent_care_clinic", "emergency_or_urgent_care_facility"], []),
        (["ev charging", "ev charger", "charging station", "charger"], ["charging_station", "ev_charging_station"], []),
        (["bookstore", "book store", "books"], ["books", "bookstore", "used_bookstore"], []),
        (["bike shop", "bicycle shop", "bike store"], ["bicycle", "bike_store"], []),
        (["hardware", "hardware store"], ["hardware", "hardware_store", "doityourself", "hardware_home_and_garden_store"], []),
        (["liquor store", "bottle shop"], ["liquor_store", "beer_wine_spirits_store", "alcohol"], []),
        (["hotel", "lodging"], ["hotel", "motel", "guest_house"], []),
        (["gym", "fitness"], ["fitness_centre", "sports_centre", "boxing_gym", "rock_climbing_gym"], []),
        (["laundromat", "laundry"], ["laundry"], []),
        (["post office"], ["post_office"], []),
        (["library"], ["library"], []),
        (["parking", "parking lot"], ["parking"], []),
    ]

    /// Places whose category the whole query names ("gas station" is `fuel`), best category weight first, then nearest.
    private func categoryMatches(_ tokens: [String], near: Coordinate?, limit: Int) -> [Place] {
        let phrase = tokens.joined(separator: " ")
        let singular = phrase.hasSuffix("s") ? String(phrase.dropLast()) : phrase
        let entries = Self.categoryWords.filter { $0.words.contains(phrase) || $0.words.contains(singular) }
        guard !entries.isEmpty else { return [] }
        return places(in: entries, near: near, limit: limit)
    }

    private func places(in entries: [(words: [String], categories: [String], glob: [String])], near: Coordinate?, limit: Int) -> [Place] {
        let exact = entries.flatMap(\.categories), glob = entries.flatMap(\.glob), n = exact.count + glob.count
        let terms = (exact.isEmpty ? [] : ["category IN (\(exact.map { _ in "?" }.joined(separator: ",")))"]) + glob.map { _ in "category GLOB ?" }
        let k = near.map { pow(cos($0.lat * .pi / 180), 2) } ?? 0
        let values: [Value] = (exact + glob).map { .text($0) } + [.double(near?.lat ?? 0), .double(near?.lon ?? 0), .double(k), .int(limit)]
        var found: [Place] = []
        Self.rows(db, """
            SELECT \(columns) FROM entries WHERE kind = 'place' AND (\(terms.joined(separator: " OR ")))
            ORDER BY weight DESC, (lat - ?\(n + 1)) * (lat - ?\(n + 1)) + (lon - ?\(n + 2)) * (lon - ?\(n + 2)) * ?\(n + 3), id
            LIMIT ?\(n + 4)
            """, values) { found.append(place($0)) }
        return found
    }

    // MARK: Closest matches

    /// What to offer when `search` finds nothing, so a place the data lacks is not a dead end.
    public struct Closest: Equatable, Sendable {
        public var places: [Place] = []
        /// The category word found in the text ("pharmacy") when `places` lists that category, and the
        /// neighbourhood named in it ("Capitol Hill") when they are ranked from its centre.
        public var category: String?
        public var area: String?
    }

    /// For text `search` has no answer to: the neighbourhood and category word in it are set aside ("Kelley-Ross
    /// Capitol Hill pharmacy" names Capitol Hill and pharmacies), the words left are searched alone (a name the index
    /// spells without its neighbourhood), or all but one of them when there are three or more, and then the places of
    /// that category follow, nearest the neighbourhood, else `near`. Empty when the text names neither and no words
    /// match, and for an address, which never gets a guess.
    public func closest(_ query: String, near: Coordinate? = nil, limit: Int = 6) -> Closest {
        lock.lock(); defer { lock.unlock() }
        var words = Self.normalize(query).split(separator: " ").map(String.init)
        guard !words.isEmpty, !Self.isHouseNumber(words[0]) else { return Closest() }
        var found = Closest(), anchor = near
        /// Removes the first run of `words` equal to `phrase`.
        func take(_ phrase: [String]) -> Bool {
            guard !phrase.isEmpty, words.count >= phrase.count,
                  let at = (0...words.count - phrase.count).first(where: { Array(words[$0..<$0 + phrase.count]) == phrase }) else { return false }
            words.removeSubrange(at..<at + phrase.count); return true
        }
        for area in Neighbourhoods.table where take(Self.normalize(area.name).split(separator: " ").map(String.init)) {
            found.area = area.name; anchor = Coordinate(lat: area.lat, lon: area.lon); break
        }
        _ = take(["seattle"])
        var entries: [(words: [String], categories: [String], glob: [String])] = []
        // The longest phrase first, so "coffee shop" is not left as "shop".
        let phrases = Self.categoryWords.flatMap { entry in entry.words.map { (word: $0, entry: entry) } }.sorted { $0.word.count > $1.word.count }
        for (word, entry) in phrases {
            let phrase = word.split(separator: " ").map(String.init)
            if take(phrase) || take(Array(phrase.dropLast()) + [phrase[phrase.count - 1] + "s"]) { found.category = word; entries = [entry]; break }
        }
        let unchanged = found.area == nil && found.category == nil
        var named: [Place] = []
        if !words.isEmpty, !unchanged { named = run(words, unit: nil, near: anchor, limit: limit) }
        if named.isEmpty, words.count >= 3 {
            for skipped in words.indices.reversed() {
                var rest = words; rest.remove(at: skipped)
                for place in run(rest, unit: nil, near: anchor, limit: limit) where !named.contains(where: { $0.id == place.id }) { named.append(place) }
            }
        }
        let ids = Set(named.map(\.id))
        let inCategory = entries.isEmpty ? [] : places(in: entries, near: anchor, limit: limit).filter { !ids.contains($0.id) }
        if inCategory.isEmpty { found.category = nil }
        found.places = Array((named.prefix(inCategory.isEmpty ? limit : limit / 2) + inCategory).prefix(limit))
        if found.places.isEmpty { return Closest() }
        return found
    }

    /// Every named place, for `PlaceMarkers`. A full scan, so call it once and off the main thread.
    public func markerCandidates() -> [PlaceMarker] {
        lock.lock(); defer { lock.unlock() }
        var found: [PlaceMarker] = []
        Self.rows(db, "SELECT osm, name, category, lat, lon, weight FROM entries WHERE kind = 'place'", []) {
            found.append(PlaceMarker(id: Self.text($0, 0) ?? "", name: Self.text($0, 1) ?? "", raw: Self.text($0, 2) ?? "",
                                     lat: sqlite3_column_double($0, 3), lon: sqlite3_column_double($0, 4), weight: Int(sqlite3_column_int($0, 5))))
        }
        return found
    }

    /// The indexed entry for an OSM ID ("relation/1047789"), which carries the newest address; nil when not indexed.
    public func place(id: String) -> Place? {
        lock.lock(); defer { lock.unlock() }
        var found: Place?
        Self.rows(db, "SELECT \(columns) FROM entries WHERE osm = ?1 AND kind = 'place' LIMIT 1", [.text(id)]) { found = place($0) }
        return found
    }

    /// The place with its address from the index when it has none (graph places come from the routing extract,
    /// which has no addresses). Dropped pins and the current location are not indexed and come back unchanged.
    public func withAddress(_ place: Place) -> Place {
        guard place.address == nil, let address = self.place(id: place.id)?.address else { return place }
        var place = place; place.address = address; return place
    }

    /// The indexed street address nearest to `c` within `meters`, or nil. Labels a place the map has no address for
    /// ("Near 410 Terry Avenue North"), so it carries no snap nodes. At one spot, the building's own address wins
    /// over one of its units.
    public func nearestAddress(to c: Coordinate, within meters: Double = 40) -> Place? {
        lock.lock(); defer { lock.unlock() }
        // A box a little larger than the circle, then the exact distance.
        let dLat = meters / 111_000, dLon = meters / (111_000 * max(0.01, cos(c.lat * .pi / 180)))
        var best: (distance: Double, unit: Bool, place: Place)?
        Self.rows(db, """
            SELECT osm, name, lat, lon, unit IS NOT NULL FROM entries
            WHERE kind = 'address' AND lat BETWEEN ?1 AND ?2 AND lon BETWEEN ?3 AND ?4 ORDER BY id
            """, [.double(c.lat - dLat), .double(c.lat + dLat), .double(c.lon - dLon), .double(c.lon + dLon)]) { row in
            let found = Place(id: Self.text(row, 0) ?? "", name: Self.text(row, 1) ?? "", lat: sqlite3_column_double(row, 2),
                              lon: sqlite3_column_double(row, 3), category: "address", kind: .address, source: source)
            let distance = c.distance(to: found.coordinate), unit = sqlite3_column_int(row, 4) != 0
            guard distance <= meters else { return }
            if let best, (best.distance, best.unit ? 1 : 0) <= (distance, unit ? 1 : 0) { return }
            best = (distance, unit, found)
        }
        return best?.place
    }

    /// The indexed named place nearest to `c` within `meters`, or nil.
    public func nearestPlace(to c: Coordinate, within meters: Double = 50) -> Place? {
        lock.lock(); defer { lock.unlock() }
        let dLat = meters / 111_000, dLon = meters / (111_000 * max(0.01, cos(c.lat * .pi / 180)))
        var best: (distance: Double, place: Place)?
        Self.rows(db, "SELECT \(columns) FROM entries WHERE kind = 'place' AND lat BETWEEN ?1 AND ?2 AND lon BETWEEN ?3 AND ?4 ORDER BY id",
                  [.double(c.lat - dLat), .double(c.lat + dLat), .double(c.lon - dLon), .double(c.lon + dLon)]) { row in
            let found = place(row), distance = c.distance(to: found.coordinate)
            if distance <= meters, best == nil || distance < best!.distance { best = (distance, found) }
        }
        return best?.place
    }

    /// A long-press pin named for what is genuinely close: the nearest address or place within 50 m. Within 15 m
    /// it takes that name; farther it reads "Near ...", since the pin is not the thing itself. Else it stays
    /// "Dropped pin".
    public func droppedPin(at c: Coordinate, within meters: Double = 50) -> Place {
        let pin = Place.droppedPin(at: c)
        let hit = [nearestAddress(to: c, within: meters), nearestPlace(to: c, within: meters)].compactMap { $0 }
            .min { c.distance(to: $0.coordinate) < c.distance(to: $1.coordinate) }
        guard let hit else { return pin }
        let name = hit.kind == .address ? hit.name : hit.shortName
        return Place(id: pin.id, name: c.distance(to: hit.coordinate) <= 15 ? name : "Near \(name)", lat: pin.lat, lon: pin.lon, category: Place.pinCategory)
    }

    // MARK: Pasted addresses

    /// A whole postal address, as other apps copy it ("400 E Pine St\nSte 100\nSeattle, WA 98122\nUnited States"), which
    /// matches nothing as typed: the index has streets and house numbers, not cities, ZIP codes or countries. Tries each
    /// reading from `addressReadings` and keeps the first with that exact house number, else the first with any match
    /// (the nearest numbers on that street; not when `exact`), with a typo in the street corrected. Nil when the text has no address.
    private func postalAddress(_ query: String, exact: Bool = false, near: Coordinate?, limit: Int) -> [Place]? {
        let (text, unit) = Self.splitUnit(query, anywhere: true)
        let tokens = Self.normalize(text).split(separator: " ").map(String.init)
        for corrected in [false, true] where !(corrected && exact) {
            guard let tokens = corrected ? correct(tokens) : tokens else { continue }
            let readings = Self.addressReadings(tokens)
            guard let reading = readings.first(where: { hasAddress(number: $0[0], street: Array($0.dropFirst())) })
                ?? (exact ? nil : readings.first(where: { !run($0, unit: unit, near: near, limit: 1).isEmpty })) else { continue }
            return run(reading, unit: unit, near: near, limit: limit)
        }
        return nil
    }

    /// The readings of a pasted address worth trying, best first: from each house number on (a name may come before
    /// it), without the country, ZIP code and state, then without up to three more closing words (the city), never
    /// down to fewer than a number and two words of street. The text as typed is left out.
    static func addressReadings(_ tokens: [String]) -> [[String]] {
        var tail = tokens
        for country in [["united", "states", "of", "america"], ["united", "states"], ["usa"], ["us"]] where tail.count > country.count && tail.suffix(country.count) == country[...] {
            tail.removeLast(country.count); break
        }
        func digits(_ token: String, _ n: Int) -> Bool { token.count == n && token.allSatisfy(\.isNumber) }
        if tail.count > 2, digits(tail[tail.count - 1], 4), digits(tail[tail.count - 2], 5) { tail.removeLast(2) }
        else if tail.count > 1, digits(tail[tail.count - 1], 5) { tail.removeLast() }
        if tail.count > 1, ["wa", "washington"].contains(tail[tail.count - 1]) { tail.removeLast() }
        var readings: [[String]] = []
        for start in tail.indices where isHouseNumber(tail[start]) {
            let whole = Array(tail[start...])
            for dropped in 0...3 where whole.count - dropped >= 3 {
                let reading = Array(whole.dropLast(dropped))
                if reading != tokens { readings.append(reading) }
            }
        }
        return readings
    }

    private static func isHouseNumber(_ token: String) -> Bool {
        token.first!.isNumber && token.count <= 6 && token.allSatisfy { $0.isNumber || $0.isLetter }
    }

    private func hasAddress(number: String, street: [String]) -> Bool {
        var found = false
        Self.rows(db, "SELECT 1 FROM entries WHERE number = ?1 COLLATE NOCASE AND id IN (SELECT rowid FROM fts WHERE fts MATCH ?2) LIMIT 1",
                  [.text(number), .text("{name alias}: (" + street.map { "\"\($0)\"*" }.joined(separator: " AND ") + ")")]) { _ in found = true }
        return found
    }

    private func run(_ tokens: [String], unit: String?, near: Coordinate?, limit: Int) -> [Place] {
        let prefixes = tokens.map { "\"\($0)\"*" }.joined(separator: " AND ")
        let startsWith = "{name}: ^ \"\(tokens.joined(separator: " "))\"*"
        let inName = "{name alias}: (\(prefixes))"
        var number: String?, street = prefixes
        if tokens.count > 1, Self.isHouseNumber(tokens[0]) {
            number = tokens[0]
            street = "{name alias}: (" + tokens.dropFirst().map { "\"\($0)\"*" }.joined(separator: " AND ") + ")"
        }
        var nearest: [Place] = []
        if let number, let n = Int(number.prefix(while: \.isNumber)) {
            var exact = false
            Self.rows(db, "SELECT 1 FROM entries WHERE number = ?1 COLLATE NOCASE AND id IN (SELECT rowid FROM fts WHERE fts MATCH ?2) LIMIT 1",
                      [.text(number), .text(street)]) { _ in exact = true }
            if !exact {
                Self.rows(db, """
                    SELECT \(columns) FROM entries WHERE kind = 'address' AND number GLOB '[0-9]*'
                    AND id IN (SELECT rowid FROM fts WHERE fts MATCH ?1)
                    ORDER BY abs(CAST(number AS INTEGER) - ?2), unit IS NOT NULL, id LIMIT 3
                    """, [.text(street), .int(n)]) { nearest.append(place($0)) }
            }
        }
        var ranked: [Place] = []
        let k = near.map { pow(cos($0.lat * .pi / 180), 2) } ?? 0
        Self.rows(db, """
            SELECT \(columns) FROM entries WHERE id IN (SELECT rowid FROM fts WHERE fts MATCH ?3)
            ORDER BY CASE
                WHEN ?4 IS NOT NULL AND number = ?4 COLLATE NOCASE AND id IN (SELECT rowid FROM fts WHERE fts MATCH ?5) THEN 0
                WHEN kind = 'place' AND name = ?11 COLLATE NOCASE THEN 1
                WHEN id IN (SELECT rowid FROM fts WHERE fts MATCH ?1) THEN 2
                WHEN id IN (SELECT rowid FROM fts WHERE fts MATCH ?2) THEN 3
                ELSE 4 END,
              ?6 IS NOT NULL AND unit IS NOT ?6, weight DESC, kind = 'address' AND unit IS NOT NULL,
              (lat - ?7) * (lat - ?7) + (lon - ?8) * (lon - ?8) * ?9, id
            LIMIT ?10
            """, [.text(startsWith), .text(inName), .text(prefixes), number.map { .text($0) } ?? .null, .text(street),
                  unit.map { .text($0) } ?? .null, .double(near?.lat ?? 0), .double(near?.lon ?? 0), .double(k), .int(limit),
                  .text(tokens.joined(separator: " "))]) {
            ranked.append(place($0))
        }
        let ids = Set(nearest.map(\.id))
        return Array((nearest + ranked.filter { !ids.contains($0.id) }).prefix(limit))
    }

    // MARK: Typos

    /// Each word with no prefix match replaced by the closest indexed word (Damerau–Levenshtein, at most 1 edit
    /// for words up to 5 letters, else 2; the more common word wins a tie). Nil when no word could be fixed.
    private func correct(_ tokens: [String]) -> [String]? {
        if vocabulary == nil {
            var terms: [(String, Int)] = []
            Self.exec(db, "CREATE VIRTUAL TABLE IF NOT EXISTS temp.vocab USING fts5vocab(main, fts, row)")
            Self.rows(db, "SELECT term, doc FROM temp.vocab WHERE term GLOB '[a-z]*'", []) {
                terms.append((Self.text($0, 0) ?? "", Int(sqlite3_column_int64($0, 1))))
            }
            vocabulary = terms
        }
        guard let vocabulary, !vocabulary.isEmpty else { return nil }
        var changed = false
        let fixed = tokens.enumerated().map { index, token -> String in
            guard token.count >= 3, !token.first!.isNumber else { return token }
            var hit = false
            Self.rows(db, "SELECT 1 FROM fts WHERE fts MATCH ?1 LIMIT 1", [.text("\"\(token)\"*")]) { _ in hit = true }
            if hit { return token }
            let word = Array(token), budget = token.count <= 5 ? 1 : 2, last = index == tokens.count - 1
            var best: (distance: Int, docs: Int, term: String)?
            for (term, docs) in vocabulary where abs(term.count - word.count) <= budget || (last && term.count > word.count) {
                var candidate = Array(term), d = Self.editDistance(word, candidate, limit: budget)
                // The last word may still be half typed: compare it with the start of longer words too. The whole word wins only
                // when it is closer ("wrks" is one letter from "works", two from "work").
                if last, candidate.count > word.count {
                    let start = Array(candidate.prefix(word.count)), toStart = Self.editDistance(word, start, limit: budget)
                    if toStart <= d { candidate = start; d = toStart }
                }
                guard d <= budget else { continue }
                if best == nil || d < best!.distance || (d == best!.distance && docs > best!.docs) { best = (d, docs, String(candidate)) }
            }
            guard let best else { return token }
            changed = true
            return best.term
        }
        return changed ? fixed : nil
    }

    static func editDistance(_ a: [Character], _ b: [Character], limit: Int) -> Int {
        if abs(a.count - b.count) > limit { return limit + 1 }
        if a.isEmpty || b.isEmpty { return max(a.count, b.count) }
        var previous2 = [Int](repeating: 0, count: b.count + 1), previous = Array(0...b.count), current = previous
        for i in 1...a.count {
            current[0] = i
            var rowMin = i
            for j in 1...b.count {
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
                if i > 1, j > 1, a[i - 1] == b[j - 2], a[i - 2] == b[j - 1] { current[j] = min(current[j], previous2[j - 2] + 1) }
                rowMin = min(rowMin, current[j])
            }
            if rowMin > limit { return limit + 1 }
            (previous2, previous, current) = (previous, current, previous2)
        }
        return previous[b.count]
    }

    // MARK: Parsing and rows

    /// "3400 Fremont Ave N #2" or "... unit 2" → ("3400 Fremont Ave N", "2"). `anywhere` also takes a unit from the
    /// middle of a pasted address ("400 E Pine St Ste 100, Seattle" → ("400 E Pine St , Seattle", "100")); there the
    /// unit must hold a digit or be a letter or two, so a word after "apt" or "ste" is left alone.
    static func splitUnit(_ query: String, anywhere: Bool = false) -> (String, String?) {
        let pattern = #"(?:#|\b(?:unit|apt|apartment|suite|ste)(?:\.|\s|(?=\d)))\s*([A-Za-z0-9-]+)"# + (anywhere ? #"(?![A-Za-z0-9])"# : #"\s*$"#)
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: query, range: NSRange(query.startIndex..., in: query)),
              let whole = Range(match.range, in: query), let unit = Range(match.range(at: 1), in: query) else { return (query, nil) }
        if anywhere, whole.upperBound < query.endIndex, !query[unit].contains(where: \.isNumber), query[unit].count > 2 { return (query, nil) }
        return (String(query[..<whole.lowerBound]) + " " + String(query[whole.upperBound...]), String(query[unit]).uppercased())
    }

    private func place(_ row: OpaquePointer) -> Place {
        var snap: [TravelMode: Int] = [:]
        if snapsMatchGraph {
            for (column, mode) in [(7, TravelMode.walk), (8, .bike), (9, .drive)] where sqlite3_column_type(row, Int32(column)) != SQLITE_NULL {
                snap[mode] = Int(sqlite3_column_int64(row, Int32(column)))
            }
        }
        let kind = Place.Kind(rawValue: Self.text(row, 1) ?? "") ?? .place
        return Place(id: Self.text(row, 0) ?? "", name: Self.text(row, 2) ?? "", lat: sqlite3_column_double(row, 5),
                     lon: sqlite3_column_double(row, 6), category: Self.text(row, 3) ?? kind.rawValue, kind: kind,
                     address: Self.text(row, 4), source: label(Self.text(row, 10)), snap: snap)
    }

    /// "Overture · Foursquare" → "Overture (Foursquare), Oct 2026"; nothing, or "OpenStreetMap", → the extract's own source.
    private func label(_ rowSource: String?) -> String {
        guard let rowSource, rowSource.hasPrefix("Overture") else { return source }
        let dataset = rowSource.components(separatedBy: " · ").dropFirst().first
        return [dataset.map { "Overture (\($0))" } ?? "Overture", overtureDate].compactMap { $0 }.joined(separator: ", ")
    }

    private enum Value { case text(String), int(Int), double(Double), null }
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private static func rows(_ db: OpaquePointer, _ sql: String, _ values: [Value], _ body: (OpaquePointer) -> Void) {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return }
        defer { sqlite3_finalize(statement) }
        for (i, value) in values.enumerated() {
            let index = Int32(i + 1)
            switch value {
            case .text(let s): sqlite3_bind_text(statement, index, s, -1, transient)
            case .int(let n): sqlite3_bind_int64(statement, index, Int64(n))
            case .double(let d): sqlite3_bind_double(statement, index, d)
            case .null: sqlite3_bind_null(statement, index)
            }
        }
        while sqlite3_step(statement) == SQLITE_ROW { body(statement) }
    }

    private static func exec(_ db: OpaquePointer, _ sql: String) { sqlite3_exec(db, sql, nil, nil, nil) }

    private static func text(_ row: OpaquePointer, _ column: Int32) -> String? {
        sqlite3_column_text(row, column).map { String(cString: $0) }
    }

    private static func monthYear(_ date: String?) -> String? {
        guard let parts = date?.split(separator: "-"), parts.count >= 2, let month = Int(parts[1]), (1...12).contains(month) else { return nil }
        let names = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        return "\(names[month - 1]) \(parts[0])"
    }
}
