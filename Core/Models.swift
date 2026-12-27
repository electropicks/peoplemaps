import Foundation

public enum TravelMode: String, Codable, CaseIterable, Sendable, Identifiable {
    case walk, bike, drive
    public var id: String { rawValue }
    public var title: String { switch self { case .walk: "Walk"; case .bike: "Cycle"; case .drive: "Drive" } }
    public var icon: String { switch self { case .walk: "figure.walk"; case .bike: "bicycle"; case .drive: "car.fill" } }
}

public struct Coordinate: Hashable, Sendable {
    public let lat: Double
    public let lon: Double
    public init(lat: Double, lon: Double) { self.lat = lat; self.lon = lon }
    public func distance(to other: Coordinate) -> Double {
        let x = (other.lon - lon) * .pi / 180 * cos((lat + other.lat) * .pi / 360)
        let y = (other.lat - lat) * .pi / 180
        return hypot(x, y) * 6_371_000
    }
}

public struct Place: Codable, Hashable, Sendable, Identifiable {
    /// A named place (park, café, shop, building) or a street address.
    public enum Kind: String, Codable, Sendable { case place, address }
    public let id: String
    public let name: String
    public let lat: Double
    public let lon: Double
    /// OSM-style category ("park", "cafe", "restaurant"); "address" for street addresses.
    public let category: String
    public var kind: Kind = .place
    /// Street address of a named place, when the map has one.
    public var address: String?
    /// Where the entry comes from, with its date: "OpenStreetMap, Oct 2026".
    public var source: String?
    /// Graph node the router may start or end at for each mode, chosen by the importer. Not encoded: valid only for one graph build.
    public var snap: [TravelMode: Int] = [:]
    public var coordinate: Coordinate { .init(lat: lat, lon: lon) }
    public var shortName: String {
        name.replacingOccurrences(of: "The Seattle Public Library - ", with: "")
            .replacingOccurrences(of: " Branch", with: " Library")
    }
    public init(id: String, name: String, lat: Double, lon: Double, category: String, kind: Kind = .place,
                address: String? = nil, source: String? = nil, snap: [TravelMode: Int] = [:]) {
        self.id = id; self.name = name; self.lat = lat; self.lon = lon; self.category = category
        self.kind = kind; self.address = address; self.source = source; self.snap = snap
    }
    enum CodingKeys: CodingKey { case id, name, lat, lon, category, kind, address, source }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try c.decode(String.self, forKey: .id), name: try c.decode(String.self, forKey: .name),
                  lat: try c.decode(Double.self, forKey: .lat), lon: try c.decode(Double.self, forKey: .lon),
                  category: try c.decode(String.self, forKey: .category), kind: try c.decodeIfPresent(Kind.self, forKey: .kind) ?? .place,
                  address: try c.decodeIfPresent(String.self, forKey: .address), source: try c.decodeIfPresent(String.self, forKey: .source))
    }
}

public struct GraphNode: Decodable, Sendable {
    public let osm: Int64
    public let lat: Double
    public let lon: Double
    /// Metres above sea level from the bundled USGS ground model; interpolated on bridges and in tunnels.
    public let z: Double
    public let signal: Bool
    public let pedestrianSignal: Bool
    public var coordinate: Coordinate { .init(lat: lat, lon: lon) }
    public init(osm: Int64, lat: Double, lon: Double, z: Double = 0, signal: Bool = false, pedestrianSignal: Bool = false) {
        self.osm = osm; self.lat = lat; self.lon = lon; self.z = z; self.signal = signal; self.pedestrianSignal = pedestrianSignal
    }
    enum CodingKeys: CodingKey { case osm, lat, lon, z, signal, pedestrianSignal }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(osm: try c.decode(Int64.self, forKey: .osm), lat: try c.decode(Double.self, forKey: .lat),
                  lon: try c.decode(Double.self, forKey: .lon), z: try c.decode(Double.self, forKey: .z),
                  signal: try c.decodeIfPresent(Bool.self, forKey: .signal) ?? false,
                  pedestrianSignal: try c.decodeIfPresent(Bool.self, forKey: .pedestrianSignal) ?? false)
    }
}

/// The traffic control a directed approach meets at the end of its edge.
public enum TrafficControl: String, Codable, Sendable { case signal, stop, allstop, yield }

/// The busiest road class involved: local streets, arterials, and busy arterials (4+ lanes or 35+ mph).
public enum RoadClass: String, Codable, Sendable, Comparable {
    case local, arterial, busy
    public static func < (a: Self, b: Self) -> Bool { a.rank < b.rank }
    private var rank: Int { switch self { case .local: 0; case .arterial: 1; case .busy: 2 } }
}

public struct Crossing: Codable, Sendable, Equatable {
    /// signal, marked or unmarked; nil when the map doesn't say.
    public let control: String?
    /// The road being crossed; nil when it couldn't be matched.
    public let road: RoadClass?
    public init(control: String?, road: RoadClass?) { self.control = control; self.road = road }
}

/// One direction of travel along a segment. Built from the bundled graph's undirected segments.
public struct GraphEdge: Sendable {
    public var id: Int
    public var from: Int
    public var to: Int
    public var wayID: Int64
    public var coordinates: [Coordinate]
    public var meters: Double
    public var modes: [TravelMode]
    public var highway: String
    public var name: String
    public var surface: String?
    public var maxspeed: String?
    public var lanes: Int?
    /// Sidewalk status of a road: separate, yes, no; nil when unknown.
    public var sidewalk: String?
    public var parkedBothSides: Bool?
    public var movableBridge = false
    /// Which freeway a motorway or trunk edge is, from OSM `ref` ("I 5", "SR 520"); nil elsewhere and in graphs imported without it.
    public var ref: String?
    /// Estimated free-flow mph for a road with no usable `maxspeed` outside Seattle, from the importer's per-class table; nil inside
    /// Seattle, where the class defaults apply, and for roads with a limit. An estimate only: never shown as a posted limit.
    public var estimatedMph: Double?
    /// OSM `toll=yes`. Tolls are not priced, only mentioned.
    public var toll = false
    /// OSM footway kind (sidewalk, crossing, ...) for footway edges.
    public var footway: String?
    public var steps: Int?
    public var crossing: Crossing?
    /// For sidewalks: the class of the road they run beside.
    public var besideRoad: RoadClass?
    public var facility = "none"
    /// Metres of ascent and descent in this direction of travel.
    public var climb = 0.0
    public var descent = 0.0
    /// Percent grade over the last 30 m arriving at `to`, uphill positive; nil when the ground model is implausible.
    public var approachGrade: Double?
    public var control: TrafficControl?
    public var leftTurnLane: Bool?
    public var twoWayForDriving = false

    public init(id: Int, from: Int, to: Int, wayID: Int64, coordinates: [Coordinate], meters: Double, modes: [TravelMode],
                highway: String, name: String = "", surface: String? = nil, maxspeed: String? = nil, lanes: Int? = nil) {
        self.id = id; self.from = from; self.to = to; self.wayID = wayID; self.coordinates = coordinates; self.meters = meters
        self.modes = modes; self.highway = highway; self.name = name; self.surface = surface; self.maxspeed = maxspeed; self.lanes = lanes
    }

    public var isHighway: Bool { highway.hasPrefix("motorway") || highway.hasPrefix("trunk") }
    /// A true freeway: OSM motorway and its ramps. Trunk roads such as Aurora are highways but not freeways.
    public var isFreeway: Bool { highway.hasPrefix("motorway") }
    public var isArterial: Bool { ["primary", "secondary", "tertiary"].contains(highway.replacingOccurrences(of: "_link", with: "")) }
    public var isResidential: Bool { ["residential", "living_street"].contains(highway) }
    public var isRoad: Bool { isHighway || isArterial || ["residential", "unclassified", "living_street", "service"].contains(highway) }
    public var hasCycleTrackTag: Bool { ["cycleway", "track"].contains(facility) }
    public var isRough: Bool { ["gravel", "fine_gravel", "unpaved", "dirt", "ground", "cobblestone", "sett", "sand"].contains(surface ?? "") }
    /// Posted speed in mph, if mapped.
    public var speedLimitMph: Double? {
        guard let s = maxspeed, let value = Double(s.components(separatedBy: " ")[0]), value > 0 else { return nil }
        return s.contains("mph") ? value : value / 1.609_344
    }
    /// Road class for stress purposes; nil for paths and service roads.
    public var roadClass: RoadClass? {
        if isHighway { return .busy }
        if isArterial { return (lanes ?? 2) >= 4 || (speedLimitMph ?? estimatedMph ?? 0) >= 35 ? .busy : .arterial }
        return ["residential", "unclassified"].contains(highway) ? .local : nil
    }
}

public struct TurnRestriction: Decodable, Sendable {
    public let via: Int
    public let fromWay: Int64
    public let toWay: Int64
    public let kind: String
    public let mode: TravelMode
    public let osmID: Int64
    public init(via: Int, fromWay: Int64, toWay: Int64, kind: String, mode: TravelMode, osmID: Int64) {
        self.via = via; self.fromWay = fromWay; self.toWay = toWay; self.kind = kind; self.mode = mode; self.osmID = osmID
    }
}

public struct StreetGraph: Sendable {
    public let bounds: [Double]
    public let nodes: [GraphNode]
    public let edges: [GraphEdge]
    public let restrictions: [TurnRestriction]
    public let places: [Place]
    /// Where the map applies: the polygon the data ships with, else the bounding box.
    public let coverage: Coverage

    public init(bounds: [Double], nodes: [GraphNode], edges: [GraphEdge], restrictions: [TurnRestriction], places: [Place], coverage: Coverage? = nil) {
        self.bounds = bounds; self.nodes = nodes; self.edges = edges; self.restrictions = restrictions; self.places = places
        self.coverage = coverage ?? .box(bounds)
    }

    public static func bundled() throws -> StreetGraph {
        guard let url = bundledURL else { throw RoutingError.missingData }
        let graph = try GraphBinary.decode(Data(contentsOf: url, options: .mappedIfSafe))
        try graph.validate()
        return graph
    }
    /// A graph file from disk, such as a downloaded region's.
    public static func load(_ url: URL) throws -> StreetGraph {
        let graph = try GraphBinary.decode(Data(contentsOf: url, options: .mappedIfSafe))
        try graph.validate()
        return graph
    }
    public static var mapURL: URL? { Bundle.dataFile("seattle-map", "pmtiles") }

    public func validate() throws {
        guard bounds.count == 4, !nodes.isEmpty,
              edges.enumerated().allSatisfy({ index, edge in
                  edge.id == index && nodes.indices.contains(edge.from) && nodes.indices.contains(edge.to)
                  && edge.meters.isFinite && edge.meters > 0 && edge.coordinates.count >= 2
              }), restrictions.allSatisfy({ nodes.indices.contains($0.via) }) else { throw RoutingError.missingData }
    }
    /// Ranked: name starts with the query, then a word of the name does, then the name contains it, then the category matches. Ties are alphabetical.
    public func search(_ query: String) -> [Place] {
        func fold(_ s: String) -> String { s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) }
        let q = fold(query.trimmingCharacters(in: .whitespacesAndNewlines))
        if q.isEmpty { return places }
        var ranked: [(rank: Int, name: String, place: Place)] = []
        for place in places {
            let name = fold(place.shortName)
            let rank: Int
            if name.hasPrefix(q) { rank = 0 }
            else if name.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains(where: { $0.hasPrefix(q) }) { rank = 1 }
            else if name.contains(q) { rank = 2 }
            else if fold(place.category).contains(q) { rank = 3 }
            else { continue }
            ranked.append((rank, name, place))
        }
        ranked.sort { ($0.rank, $0.name, $0.place.id) < ($1.rank, $1.name, $1.place.id) }
        return ranked.map(\.place)
    }
}

public struct RouteRequest: Hashable, Sendable {
    public let origin: Place
    public let destination: Place
    public let mode: TravelMode
    public let extraMinutes: Int
    /// What this person minds more or less; only the calmer search reads it.
    public let preferences: RoutePreferences
    /// Which way the person is already travelling at the origin, in degrees from north: a reroute on the move. The route then
    /// carries on along the street being driven or ridden rather than starting from the nearest node, which may be behind.
    /// Nil for a route from a standstill, and ignored for walking.
    public let heading: Double?
    /// With a heading: metres to carry straight on before the first turn, so it is not one too close to make or one just passed up (`CarryOn`).
    public let carryOnMeters: Double
    public init(origin: Place, destination: Place, mode: TravelMode, extraMinutes: Int, preferences: RoutePreferences? = nil, heading: Double? = nil, carryOnMeters: Double = 0) {
        self.origin = origin; self.destination = destination; self.mode = mode; self.extraMinutes = extraMinutes
        self.preferences = preferences ?? .default(for: mode); self.heading = heading; self.carryOnMeters = carryOnMeters
    }
}

public enum RoutingError: Error, LocalizedError, Equatable, Sendable {
    case missingData, outsideCoverage, startOutsideCoverage, samePlace, noConnection, invalidBudget
    public var errorDescription: String? {
        switch self {
        case .missingData: "The map data could not be loaded. Rebuild the app with its bundled data."
        case .outsideCoverage: RegionSelection.usesCounty ? "This place is outside the area PeopleMaps covers. \(RegionSelection.coverageSentence)" : "This place is outside the Seattle demo area. Choose a place from the offline list."
        case .startOutsideCoverage: RegionSelection.usesCounty ? "Your start is outside the area PeopleMaps covers. \(RegionSelection.coverageSentence)" : "Your start is outside the area PeopleMaps covers. Choose a start inside Seattle's offline map."
        case .samePlace: "Choose two different places to compare routes."
        case .noConnection: RegionSelection.usesCounty ? RegionSelection.noRoadRouteSentence : "No connected route was found in this extract. Try another nearby place or travel mode."
        case .invalidBudget: "Choose an extra-time budget from 0 to 20 minutes."
        }
    }
}

extension Bundle {
    /// A data file (graph, map layer, search index, coverage). The downloaded region the app launched with comes first (`RegionSelection`).
    /// Then a copy in the app's own bundle: the app's "Bundle fetched region" build phase puts a fetched region's files there
    /// (`Data/region/<name>/expected/`). Without one, and always under `swift test`, the Seattle test fixture in this package's resources is used.
    static func dataFile(_ name: String, _ ext: String) -> URL? {
        RegionSelection.file(name + "." + ext)
            ?? Bundle.main.url(forResource: name, withExtension: ext) ?? Bundle.module.url(forResource: name, withExtension: ext)
    }
}
