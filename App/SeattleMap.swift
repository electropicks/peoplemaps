import SwiftUI
import MapLibre
import PeoplemapsCore

/// How the map's camera behaves while guiding (`Docs/NAVIGATION.md`, "Camera and heading while guiding"). One button cycles
/// the three states a person picks (`cycle`); `free` is what a pan leaves behind.
struct GuidanceCamera: Equatable {
    enum Mode { case followCourseUp, followCompass, overview, free }
    private(set) var mode = Mode.followCourseUp
    /// The state a pan interrupted; the button and Re-centre return to it.
    private(set) var before = Mode.followCourseUp
    /// Following, zoomed, with the map turned: to the direction of travel or to the phone's compass.
    var isFollowing: Bool { mode == .followCourseUp || mode == .followCompass }
    /// Taps move on: travel direction, compass direction, whole route, and round again. From a free look a tap returns to
    /// the state before the pan.
    mutating func cycle() {
        switch mode {
        case .followCourseUp: mode = .followCompass
        case .followCompass: mode = .overview
        case .overview: mode = .followCourseUp
        case .free: mode = before
        }
    }
    /// The user panned or pinched: the map stays where they left it until the button or Re-centre.
    mutating func pan() { if mode != .free { before = mode }; mode = .free }
    mutating func recenter() { mode = before }
    /// The state the button shows: the current one, or the one a tap returns to from a free look.
    var shown: Mode { mode == .free ? before : mode }
}

/// What the map shows while guiding: only the route being followed, its destination and the user's puck.
struct Guidance: Equatable {
    let version: Int
    let coordinates: [Coordinate]
    let calmer: Bool
    let destination: Coordinate
    let user: Coordinate?
    /// The device's own fix, not snapped onto the route; the leader starts here. Nil falls back to `user`.
    var rawUser: Coordinate?
    /// The reroute gate has seen a good fix on the route: the leader is gone for the rest of this route.
    var reachedRoute = false
    /// Smoothed heading in degrees from north (GPS course when moving, compass when slow or stopped); nil until known.
    var heading: Double?
    /// The phone's compass, which the follow-compass camera turns the map to; nil when unknown.
    var compass: Double?
    /// The puck shows its heading wedge only while moving.
    var moving = false
    /// Metres of `coordinates` already driven, 0 on a fresh or rerouted line. The line is drawn in two parts at this point.
    var travelled = 0.0
    /// Where the upcoming maneuver happens; marked on the line so the next turn can be seen coming.
    var turn: Coordinate?
    var camera = GuidanceCamera()
    /// Space the guidance chrome covers; the puck is centred in the rest.
    var inset = UIEdgeInsets.zero
}

/// The compass heading on its own, so a tick re-runs `SeattleMap.updateUIView` and not the screen that owns the map.
@Observable @MainActor final class CompassHeading {
    var degrees: Double?
}

struct SeattleMap: UIViewRepresentable {
    let comparison: RouteComparison?
    let selectedCalmer: Bool
    /// A route is on its way: the camera stays where it is until there is something new to frame.
    var holdsStill = false
    let recenter: Int
    /// Bumped by Locate: frames the user at neighbourhood zoom, whatever else is on the map.
    var locate = 0
    /// The selected place: its pin, centred in the visible map.
    var selected: Place?
    /// Where the device is, when known and inside coverage: a blue dot, and what Home frames at neighbourhood zoom.
    var user: Coordinate?
    /// Which way the device faces, in degrees from north, when known outside guidance. Nil draws a plain dot: no direction is invented.
    var compass = CompassHeading()
    /// The compass is wanted: the map shows the user outside guidance.
    var showsHeading = false
    private var userHeading: Double? { showsHeading ? compass.degrees : nil }
    /// South-west and north-east corners of the area we cover, framed by Home when the user's location is unknown.
    var coverage: [Coordinate] = []
    /// A long-press on the map, at that spot.
    var onLongPress: (Coordinate) -> Void = { _ in }
    var guidance: Guidance?
    /// The user panned or pinched: following stops while guiding, and Locate is no longer centred otherwise.
    var onCameraGesture: () -> Void = {}
    /// Space covered by the panel and map buttons, kept clear when fitting routes.
    let padding: UIEdgeInsets
    /// The coloured place markers, once built; nil keeps the map free of them.
    var markerFeed: PlaceMarkerFeed?
    /// Browsing: markers show and a tap on one opens it. Off over a route or guidance.
    var showsPlaces = false
    var onPlaceTap: (String) -> Void = { _ in }
    /// Whether to say which markers are on screen each time the map stops, for VoiceOver.
    var reportsPlaces = false
    var onVisiblePlaces: ([VisiblePlace]) -> Void = { _ in }
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> MLNMapView {
        let map = MLNMapView(frame: .zero, styleURL: Bundle.main.url(forResource: "offline-style", withExtension: "json"))
        map.delegate = context.coordinator
        map.logoView.isHidden = true
        map.attributionButton.isHidden = true // Linked OSM attribution is always visible in SwiftUI map chrome.
        map.compassView.isHidden = true
        map.automaticallyAdjustsContentInset = false // Fitting uses explicit padding instead.
        map.showsUserLocation = false
        map.isRotateEnabled = false
        map.isPitchEnabled = false
        map.minimumZoomLevel = 11
        map.maximumZoomLevel = 18
        map.setCenter(CLLocationCoordinate2D(latitude: 47.649, longitude: -122.349), zoomLevel: 12, animated: false)
        map.addGestureRecognizer(UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.longPressed(_:))))
        // Waits out a double tap, which zooms. Runs alongside the map's own single tap, so a neighbourhood label can't swallow a marker's tap.
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped(_:)))
        tap.delegate = context.coordinator
        for other in map.gestureRecognizers ?? [] { if let double = other as? UITapGestureRecognizer, double.numberOfTapsRequired == 2 { tap.require(toFail: double) } }
        map.addGestureRecognizer(tap)
        context.coordinator.latest = self
        return map
    }
    func updateUIView(_ map: MLNMapView, context: Context) {
        context.coordinator.latest = self
        // Read here, where the environment is live, not later from a stored copy of this struct.
        context.coordinator.reduce = reduceMotion
        context.coordinator.increasedContrast = contrast == .increased
        context.coordinator.update(map)
    }

    // MapLibre delivers its view delegate callbacks on the UI thread; its ObjC protocol predates Swift concurrency.
    @MainActor final class Coordinator: NSObject, @preconcurrency MLNMapViewDelegate, UIGestureRecognizerDelegate {
        var latest: SeattleMap?
        /// Reduce Motion, copied from the environment on every update.
        var reduce = false
        /// Increase Contrast, copied the same way.
        var increasedContrast = false
        private var routeKey = ""
        private var recenterID = -1
        private var locateID = -1
        private var fittedPadding = UIEdgeInsets.zero
        private var styleReady = false
        private var appliedScheme: ColorScheme?
        private var traits = UITraitCollection(userInterfaceStyle: .light)
        private var labels: [MapLabel] = []
        private var shownLabels: [MapLabel] = []
        private var endpoints: [MLNPointAnnotation] = []
        private var pinAnnotations: [MLNPointAnnotation] = []
        private var pinKey = ""
        private var userDot: MapPuck?
        private var focusKey = ""
        private var guiding = false
        private var guidanceKey = ""
        private var guidanceMode = ""
        private var insetCatchUp: DispatchWorkItem?
        private var lastUser: Coordinate?
        private var lastRaw: Coordinate?
        private var lastReached = false
        private var lastHeading: Double?
        private var lastAimed: Double?
        private var guidanceAnnotations: [MLNPointAnnotation] = []
        private var puck: MapPuck?
        /// Puck-to-route gap under which no leader is drawn.
        private static let leaderMeters = RerouteGate.reachedMeters
        private var lastTurn: Coordinate?, turnKey = ""
        /// What the puck's wedge shows, re-applied when its view is rebuilt for a colour change.
        private var puckHeading: Double?
        private var cameraMode: GuidanceCamera.Mode?
        /// The first fit after launch cuts; later ones glide.
        private var hasFitted = false
        /// Following zooms back in after the overview or when guidance starts.
        private var followZoom = true
        private var lastFollow = Date.distantPast
        /// While the zoom-in runs, later positions retarget it instead of cutting it short.
        private var zoomUntil = Date.distantPast
        /// While a fly runs, follow ticks leave the camera alone: a new `setCamera` would cancel the flight.
        private var flyUntil = Date.distantPast
        /// Padding follows the sheet's live height, so a refit waits until it has stopped changing.
        private var paddingRefit: DispatchWorkItem?
        private var paddingSettled = false
        /// Where the passed/ahead split was last drawn, in metres along the line; -1 forces a redraw.
        private var splitAt = -1.0
        private var userDotHeading: Double?
        /// The marker source on the map, once the feed is ready, and what its layers were last set to.
        private var markerSource: MLNComputedShapeSource?
        private var markerArtKey = ""
        private var markersShown = false
        private var markerHidden: String?
        private var reportedPlaces = false
        private var placesWanted = false
        private static var markerLayers: [String] { PlaceMarkers.tiers.map { "places-\($0.zoom)" } }

        private static let baseLayers: [(id: String, color: UIColor)] = [
            ("water", .mapWater), ("parks", .mapPark), ("roads", .mapStreet), ("arterials", .mapArterial), ("paths", .mapPath),
        ]

        func mapViewDidBecomeIdle(_ map: MLNMapView) {
            AppEvents.shared.log(.map, "map idle", coalesce: true, ["zoom": map.zoomLevel])
            #if DEBUG
            MapDebug.shared.baseFeatures = map.visibleFeatures(in: map.bounds, styleLayerIdentifiers: ["water", "roads", "arterials"]).count
            MapDebug.shared.zoom = map.zoomLevel
            MapDebug.shared.heading = Int(map.direction.rounded()) % 360
            #endif
            reportVisiblePlaces(map)
            declutterLabels(map)
        }

        func mapView(_ mapView: MLNMapView, regionDidChangeAnimated animated: Bool) {
            #if DEBUG
            FrameMeter.shared.counting = false
            #endif
            declutterLabels(mapView)
        }
        func mapViewRegionIsChanging(_ mapView: MLNMapView) { declutterLabels(mapView) }
        func mapView(_ mapView: MLNMapView, didAdd annotationViews: [MLNAnnotationView]) { declutterLabels(mapView) }

        /// District names are annotation views, which the map's own collision pass doesn't see. Where two would print over each other
        /// (Wallingford and University District at the city view), the later one in `labels` gives way until zooming in separates them.
        private func declutterLabels(_ map: MLNMapView) {
            var taken: [CGRect] = []
            for label in shownLabels {
                guard let view = map.view(for: label) else { continue }
                let point = map.convert(label.coordinate, toPointTo: map)
                let box = CGRect(x: point.x - 46, y: point.y - 16, width: 92, height: 32)
                let hide = taken.contains { $0.intersects(box) }
                if !hide { taken.append(box) }
                view.alpha = hide ? 0 : 1
            }
        }

        func mapView(_ map: MLNMapView, didFinishLoading style: MLNStyle) {
            AppEvents.shared.log(.map, "map style loaded")
            guard let url = StreetGraph.mapURL, let tiles = URL(string: "pmtiles://" + url.absoluteString) else { return }
            let source = MLNVectorTileSource(identifier: "seattle", configurationURL: tiles)
            style.addSource(source)
            for (id, kind) in [("water", "water"), ("parks", "park")] {
                let layer = MLNFillStyleLayer(identifier: id, source: source)
                layer.sourceLayerIdentifier = kind
                style.addLayer(layer)
            }
            for (id, kind, width) in [("roads", "road", 2.0), ("arterials", "arterial", 2.7), ("paths", "path", 0.8)] {
                let layer = MLNLineStyleLayer(identifier: id, source: source)
                layer.sourceLayerIdentifier = kind
                // The same widths as before from z13; narrower when zoomed out, or downtown's grid merges into a block.
                layer.lineWidth = kind == "path" ? NSExpression(forConstantValue: width)
                    : NSExpression(format: "mgl_interpolate:withCurveType:parameters:stops:($zoomLevel, 'linear', nil, %@)", [10: width * 0.5, 13: width])
                layer.lineOpacity = NSExpression(forConstantValue: kind == "path" ? 0.7 : 1)
                style.addLayer(layer)
            }
            for (id, width) in [("fastest-casing", 8.0), ("fastest", 4.5), ("calmer-casing", 9.5), ("calmer", 5.5)] {
                let source = MLNShapeSource(identifier: id, shape: nil, options: nil)
                style.addSource(source)
                let layer = MLNLineStyleLayer(identifier: id, source: source)
                layer.lineWidth = NSExpression(forConstantValue: width)
                layer.lineJoin = NSExpression(forConstantValue: "round")
                layer.lineCap = NSExpression(forConstantValue: "round")
                layer.lineOpacityTransition = MLNTransition(duration: 0.25, delay: 0)
                // The fastest route is dotted: round dots two widths apart, in line widths.
                if id == "fastest" { layer.lineDashPattern = NSExpression(forConstantValue: [0.01, 2]) }
                style.addLayer(layer)
            }
            // The part of the followed route already driven: thinner and muted, above the route lines and below the leader.
            for (id, width) in [("passed-casing", 6.0), ("passed", 3.5)] {
                let source = MLNShapeSource(identifier: id, shape: nil, options: nil)
                style.addSource(source)
                let layer = MLNLineStyleLayer(identifier: id, source: source)
                layer.lineWidth = NSExpression(forConstantValue: width)
                layer.lineJoin = NSExpression(forConstantValue: "round")
                layer.lineCap = NSExpression(forConstantValue: "round")
                style.addLayer(layer)
            }
            // Dashed line from the puck to a route that starts some way off, in the route's colour.
            let leaderSource = MLNShapeSource(identifier: "leader", shape: nil, options: nil)
            style.addSource(leaderSource)
            let leader = MLNLineStyleLayer(identifier: "leader", source: leaderSource)
            leader.lineWidth = NSExpression(forConstantValue: 4.5)
            leader.lineDashPattern = NSExpression(forConstantValue: [1.5, 1.5])
            leader.lineOpacity = NSExpression(forConstantValue: 0.9)
            style.addLayer(leader)
            // The upcoming maneuver: a white dot ringed in the route's colour, on the line. Under the street names, so it never hides the one being turned onto.
            let turnSource = MLNShapeSource(identifier: "turn", shape: nil, options: nil)
            style.addSource(turnSource)
            let turn = MLNCircleStyleLayer(identifier: "turn", source: turnSource)
            turn.circleRadius = NSExpression(forConstantValue: 7)
            turn.circleColor = NSExpression(forConstantValue: UIColor.white)
            turn.circleStrokeWidth = NSExpression(forConstantValue: 3.5)
            turn.circlePitchAlignment = NSExpression(forConstantValue: "map")
            style.addLayer(turn)
            // Street names, along the line like printed maps, above the routes so a followed street keeps its name. Arterials
            // first: the topmost layer is placed first, so a main road wins a crowded corner. Markers go above these and keep them clear.
            for (kind, zoom, sizes) in [("path", 15.0, [15: 10, 18: 12]), ("road", 13.5, [13.5: 10, 16: 11.5, 18: 13]), ("arterial", 12.0, [12: 10.5, 15: 12, 18: 14])] {
                let layer = MLNSymbolStyleLayer(identifier: "street-labels-\(kind)", source: source)
                layer.sourceLayerIdentifier = "street_label"
                layer.predicate = NSPredicate(format: "class == %@", kind)
                layer.minimumZoomLevel = Float(zoom)
                layer.text = NSExpression(forKeyPath: "name")
                layer.textFontNames = NSExpression(forConstantValue: ["Open Sans Semibold"])
                layer.symbolPlacement = NSExpression(forConstantValue: "line")
                layer.symbolSpacing = NSExpression(forConstantValue: 250)
                layer.maximumTextAngle = NSExpression(forConstantValue: 40)
                layer.textPadding = NSExpression(forConstantValue: 2)
                layer.textLetterSpacing = NSExpression(forConstantValue: 0.02)
                layer.textFontSize = NSExpression(format: "mgl_interpolate:withCurveType:parameters:stops:($zoomLevel, 'linear', nil, %@)", sizes)
                layer.textHaloWidth = NSExpression(forConstantValue: 1.4)
                layer.textHaloBlur = NSExpression(forConstantValue: 0.3)
                style.addLayer(layer)
            }
            let places: [(String, Double, Double)] = [("BALLARD",47.668,-122.382),("FREMONT",47.652,-122.351),("WALLINGFORD",47.663,-122.335),("QUEEN ANNE",47.637,-122.360),("Lake Union",47.639,-122.335),("UNIVERSITY\nDISTRICT",47.665,-122.313)]
            labels = places.map { title, lat, lon in
                let annotation = MapLabel(); annotation.title = title
                annotation.coordinate = CLLocationCoordinate2D(latitude: lat, longitude: lon)
                return annotation
            }
            styleReady = true; routeKey = ""; appliedScheme = nil; update(map)
        }

        func update(_ map: MLNMapView) {
            guard styleReady, let latest, let style = map.style else { return }
            let c = latest.comparison
            if appliedScheme != latest.colorScheme {
                applyColors(latest.colorScheme, map: map, style: style)
            }
            updateMarkers(map, style: style)
            if let guidance = latest.guidance { updateGuidance(guidance, map: map, style: style); return }
            if guiding { endGuidance(map: map, style: style) }
            let key = "\(c?.fastest.id ?? "none")|\(c?.calmer?.id ?? "none")|\(latest.selectedCalmer)"
            let changed = key != routeKey
            if changed {
                let appearing = c != nil && !routeKey.hasPrefix(c!.fastest.id)
                for id in ["fastest-casing", "fastest"] { (style.source(withIdentifier: id) as? MLNShapeSource)?.shape = shape(c?.fastest) }
                for id in ["calmer-casing", "calmer"] { (style.source(withIdentifier: id) as? MLNShapeSource)?.shape = shape(c?.calmer) }
                let opacities = ["fastest": latest.selectedCalmer && c?.calmer != nil ? 0.85 : 1.0, "calmer": latest.selectedCalmer ? 1.0 : 0.4]
                // New routes fade in over the opacity transition; switching calmer and fastest crossfades the same way.
                raiseRoute(latest.selectedCalmer ? "calmer" : "fastest", style)
                if appearing { setRouteOpacity(style) { _ in 0 } }
                let apply: () -> Void = { [weak self] in self?.setRouteOpacity(style) { opacities[$0] ?? 1 } }
                if appearing { DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { apply() } } else { apply() }
                let clear = labels.filter { !crosses($0, routes: [c?.fastest, c?.calmer].compactMap { $0 }) }
                if clear != shownLabels { map.removeAnnotations(shownLabels); shownLabels = clear; map.addAnnotations(shownLabels) }
                map.removeAnnotations(endpoints); endpoints = []
                if let c {
                    let start = MapOrigin(), end = MapDestination()
                    start.coordinate = CLLocationCoordinate2D(latitude: c.snappedOrigin.lat, longitude: c.snappedOrigin.lon)
                    end.coordinate = CLLocationCoordinate2D(latitude: c.snappedDestination.lat, longitude: c.snappedDestination.lon)
                    // Starting from the user, their own dot already marks it, and a ring on top only hides it.
                    let fromUser = latest.user.map { abs($0.lat - c.snappedOrigin.lat) < 0.002 && abs($0.lon - c.snappedOrigin.lon) < 0.003 } ?? false
                    endpoints = fromUser ? [end] : [start, end]
                    map.addAnnotations(endpoints)
                }
            }
            let pk = pinKey(latest)
            if pk != pinKey {
                map.removeAnnotations(pinAnnotations)
                pinAnnotations = latest.selected.map { [MapPin(place: $0)] } ?? []
                map.addAnnotations(pinAnnotations)
                pinKey = pk
            }
            if userDot?.coordinate.latitude != latest.user?.lat || userDot?.coordinate.longitude != latest.user?.lon {
                if let userDot { map.removeAnnotation(userDot) }
                userDot = latest.user.map { user in
                    let dot = MapPuck(); dot.coordinate = CLLocationCoordinate2D(latitude: user.lat, longitude: user.lon); return dot
                }
                userDotHeading = latest.userHeading
                if let userDot { map.addAnnotation(userDot) }
            } else if let userDot, latest.userHeading != userDotHeading {
                userDotHeading = latest.userHeading
                (map.view(for: userDot) as? PuckView)?.show(heading: latest.userHeading, duration: Motion.camera(reduce, 0.25), fade: Motion.camera(reduce, 0.2))
            }
            #if DEBUG
            MapDebug.shared.marker = latest.user == nil ? "none" : latest.userHeading.map { "point \(Int($0.rounded()))" } ?? "ring"
            #endif
            // Home refits once when the user's location first becomes known, never on later fixes.
            // While a route is worked out nothing is in focus; the map stays put. It used to fly to the user, then to the route.
            let focus = latest.holdsStill ? focusKey : c != nil ? "route" : latest.selected?.id ?? (latest.user != nil ? "home-user" : "home")
            let focusChanged = focus != focusKey
            let paddingChanged = !latest.holdsStill && (abs(fittedPadding.bottom - latest.padding.bottom) > 1 || abs(fittedPadding.left - latest.padding.left) > 1)
            let recentered = recenterID >= 0 && recenterID != latest.recenter
            let located = locateID >= 0 && locateID != latest.locate && latest.user != nil
            // Padding tracks the sheet's live height, so it changes on every frame of a detent move or drag. Fitting on each
            // one restarted the camera animation 60 times a second; it refits once, after the sheet has stopped.
            let refit = paddingChanged && paddingSettled
            if paddingChanged && !refit && !(focusChanged || recentered || located || (changed && c != nil)) { schedulePaddingRefit(map) }
            if focusChanged || refit || recentered || located || (changed && c != nil) {
                paddingRefit?.cancel(); paddingSettled = false
                var points = located ? [] : (c?.fastest.coordinates ?? []) + (c?.calmer?.coordinates ?? [])
                if !located, points.isEmpty, let place = latest.selected {
                    // A neighbourhood-sized window around the place, so it lands in the middle of the visible map.
                    points = [Coordinate(lat: place.lat - 0.004, lon: place.lon - 0.006), Coordinate(lat: place.lat + 0.004, lon: place.lon + 0.006)]
                }
                if points.isEmpty, !recentered, let user = latest.user {
                    points = [Coordinate(lat: user.lat - 0.004, lon: user.lon - 0.006), Coordinate(lat: user.lat + 0.004, lon: user.lon + 0.006)]
                }
                if points.isEmpty { points = latest.coverage }
                if !points.isEmpty {
                    let sw = CLLocationCoordinate2D(latitude: points.map(\.lat).min()!, longitude: points.map(\.lon).min()!)
                    let ne = CLLocationCoordinate2D(latitude: points.map(\.lat).max()!, longitude: points.map(\.lon).max()!)
                    let pad = fitting(latest.padding, in: map.bounds.size)
                    // Always north up: guidance may have left the map turned, and nothing else would turn it back.
                    let northUp = map.camera; northUp.heading = 0
                    let camera = map.camera(northUp, fitting: MLNCoordinateBounds(sw: sw, ne: ne), edgePadding: pad)
                    // A padding-only refit is a small correction; a real change of focus may be a long way.
                    move(map, to: camera, duration: hasFitted ? 0.5 : 0, padding: pad, mayFly: !refit)
                    fittedPadding = latest.padding; hasFitted = true
                }
            }
            focusKey = focus
            routeKey = key; recenterID = latest.recenter; locateID = latest.locate
        }

        /// Adds the marker layers once the feed is ready, and keeps their art, visibility and selected place current.
        /// One symbol layer per zoom tier, so each tier fades in just before its zoom and no filter has to read the zoom. The fade
        /// is narrow, because a pinch can stop anywhere: a wide one leaves the whole tier sitting washed out.
        /// Thinning has already kept markers apart, so MapLibre runs no collision checks, which is what would make them flicker on a pan.
        private func updateMarkers(_ map: MLNMapView, style: MLNStyle) {
            guard let latest, let feed = latest.markerFeed else { return }
            if markerSource == nil, let above = style.layer(withIdentifier: "street-labels-arterial") ?? style.layer(withIdentifier: "paths") {
                let source = MLNComputedShapeSource(identifier: "places", dataSource: feed, options: [.minimumZoomLevel: 13, .maximumZoomLevel: 15])
                markerSource = source
                style.addSource(source)
                // Each is inserted directly above the base map, so the first tier, the most prominent places, ends up on top.
                for tier in PlaceMarkers.tiers {
                    let layer = MLNSymbolStyleLayer(identifier: "places-\(tier.zoom)", source: source)
                    layer.predicate = NSPredicate(format: "z == %d", tier.zoom)
                    let shown = PlaceMarkers.shown(tier.zoom)
                    layer.minimumZoomLevel = Float(shown - 0.12)
                    layer.iconImageName = NSExpression(forKeyPath: "img")
                    layer.iconAllowsOverlap = NSExpression(forConstantValue: true)
                    // Markers never hide each other, but street names placed after them keep clear of them.
                    layer.iconIgnoresPlacement = NSExpression(forConstantValue: false)
                    layer.iconScale = NSExpression(format: "mgl_interpolate:withCurveType:parameters:stops:($zoomLevel, 'linear', nil, %@)", [14: 0.75, 16: 0.92, 18: 1.0])
                    layer.iconOpacity = NSExpression(format: "mgl_interpolate:withCurveType:parameters:stops:($zoomLevel, 'linear', nil, %@)", [shown - 0.12: 0.0, shown: 1.0])
                    layer.isVisible = latest.showsPlaces
                    style.insertLayer(layer, above: above)
                }
                markersShown = latest.showsPlaces; markerHidden = nil; markerArtKey = ""
                #if DEBUG
                MapDebug.shared.placeMarkers = "\(feed.count) \(Int(feed.milliseconds.rounded()))ms"
                #endif
            }
            guard markerSource != nil else { return }
            let artKey = "\(latest.colorScheme)|\(increasedContrast)"
            if artKey != markerArtKey {
                markerArtKey = artKey
                // Replacing an image under its own name redraws the symbols in place.
                for art in feed.art { style.setImage(MarkerArt.image(art, traits: traits, contrast: increasedContrast), forName: art.name) }
            }
            if markersShown != latest.showsPlaces {
                markersShown = latest.showsPlaces
                for id in Self.markerLayers { style.layer(withIdentifier: id)?.isVisible = markersShown }
                if !markersShown { reportVisiblePlaces(map) }
            }
            // The map may not move again, as when VoiceOver starts or a route closes where it was. Symbols take a moment to draw.
            let wanted = latest.reportsPlaces && latest.showsPlaces
            if wanted != placesWanted {
                placesWanted = wanted
                if wanted { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self, weak map] in if let map { self?.reportVisiblePlaces(map) } } }
            }
            // The selected place has its own pin; its marker steps aside while it's up.
            if markerHidden != latest.selected?.id {
                markerHidden = latest.selected?.id
                for tier in PlaceMarkers.tiers {
                    (style.layer(withIdentifier: "places-\(tier.zoom)") as? MLNSymbolStyleLayer)?.predicate = markerHidden.map { NSPredicate(format: "z == %d AND pid != %@", tier.zoom, $0) } ?? NSPredicate(format: "z == %d", tier.zoom)
                }
            }
        }

        /// Up to 24 markers above the sheet, nearest the middle of the map first, in the order VoiceOver should meet them.
        private func reportVisiblePlaces(_ map: MLNMapView) {
            guard let latest else { return }
            var places: [VisiblePlace] = []
            if latest.reportsPlaces, latest.showsPlaces, markerSource != nil {
                let top = map.safeAreaInsets.top
                let clear = CGRect(x: 0, y: top, width: map.bounds.width, height: max(0, map.bounds.height - top - latest.padding.bottom + 40))
                let centre = CGPoint(x: clear.midX, y: clear.midY)
                var seen = Set<String>()
                for feature in map.visibleFeatures(in: clear, styleLayerIdentifiers: Set(Self.markerLayers)) {
                    guard let id = feature.attribute(forKey: "pid") as? String, seen.insert(id).inserted,
                          id != latest.selected?.id else { continue }
                    let point = map.convert(feature.coordinate, toPointTo: map)
                    guard clear.contains(point) else { continue }
                    places.append(VisiblePlace(id: id, name: feature.attribute(forKey: "name") as? String ?? "", kind: feature.attribute(forKey: "kind") as? String ?? "", point: point))
                }
                places.sort { hypot($0.point.x - centre.x, $0.point.y - centre.y) < hypot($1.point.x - centre.x, $1.point.y - centre.y) }
                places = Array(places.prefix(24))
            }
            guard !places.isEmpty || reportedPlaces else { return }
            reportedPlaces = !places.isEmpty
            publish(places)
        }

        /// Reports can start inside `updateUIView`, where SwiftUI state mustn't change.
        private func publish(_ places: [VisiblePlace]) {
            DispatchQueue.main.async { [weak self] in self?.latest?.onVisiblePlaces(places) }
        }

        /// A tap within reach of a marker opens the nearest one. Otherwise the tap does what it always did.
        @objc func tapped(_ gesture: UITapGestureRecognizer) {
            guard gesture.state == .ended, let latest, latest.showsPlaces, markerSource != nil, let map = gesture.view as? MLNMapView else { return }
            let point = gesture.location(in: map)
            let reach = CGRect(x: point.x - 22, y: point.y - 22, width: 44, height: 44)
            let nearest = map.visibleFeatures(in: reach, styleLayerIdentifiers: Set(Self.markerLayers))
                .min { a, b in
                    let pa = map.convert(a.coordinate, toPointTo: map), pb = map.convert(b.coordinate, toPointTo: map)
                    return hypot(pa.x - point.x, pa.y - point.y) < hypot(pb.x - point.x, pb.y - point.y)
                }
            if let id = nearest?.attribute(forKey: "pid") as? String { latest.onPlaceTap(id) }
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

        private func setRouteOpacity(_ style: MLNStyle, _ value: (String) -> Double) {
            guard latest?.guidance == nil else { return }
            for id in ["fastest", "calmer"] {
                for layer in [id, id + "-casing"] { (style.layer(withIdentifier: layer) as? MLNLineStyleLayer)?.lineOpacity = NSExpression(forConstantValue: value(id)) }
            }
        }

        /// The selected route draws on top, so it stays visible where the two nearly overlap.
        private func raiseRoute(_ id: String, _ style: MLNStyle) {
            guard let passed = style.layer(withIdentifier: "passed-casing") else { return }
            for layerID in [id + "-casing", id] {
                guard let layer = style.layer(withIdentifier: layerID) else { continue }
                style.removeLayer(layer)
                style.insertLayer(layer, below: passed)
            }
            #if DEBUG
            let drawn = style.layers.map(\.identifier)
            MapDebug.shared.topRoute = (drawn.firstIndex(of: "fastest") ?? -1) > (drawn.firstIndex(of: "calmer") ?? -1) ? "fastest" : "calmer"
            #endif
        }

        /// Refits once the padding has stopped changing, not on each frame of the sheet's move.
        private func schedulePaddingRefit(_ map: MLNMapView) {
            paddingRefit?.cancel()
            let work = DispatchWorkItem { [weak self, weak map] in
                guard let self, let map else { return }
                self.paddingSettled = true
                self.update(map)
                self.paddingSettled = false
            }
            paddingRefit = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
        }

        /// The one place the camera moves. `duration` is what a normal move takes; Reduce Motion and `--ui-testing` drop it here,
        /// so no caller can cut by accident, and a move that crosses a lot of map flies instead of sweeping.
        ///
        /// - Near: a timed ease (`timing`).
        /// - Far (more than three-quarters of the screen away, or more than 2.5 zoom levels apart): `fly(to:)`, which
        ///   zooms out and back in, so the tiles in between are loaded at a coarse zoom instead of flashing past blank.
        /// - Reduce Motion: near moves cut; far moves dip the map out and in (a cross-fade), never a sweep.
        /// A fitted camera is centred on its bounds, so it needs the same padding it was fitted with; following uses the content inset.
        private func move(_ map: MLNMapView, to camera: MLNMapCamera, duration: TimeInterval, timing: CAMediaTimingFunctionName = .easeInEaseOut,
                          padding: UIEdgeInsets? = nil, mayFly: Bool = true) {
            let pad = padding ?? .zero
            let far = mayFly && duration > 0 && crossesALot(map, to: camera)
            AppEvents.shared.log(.map, "camera move", coalesce: true, ["ms": (Motion.off ? 0 : duration) * 1000, "animated": duration > 0 && !Motion.off ? 1 : 0, "zoom": map.zoomLevel])
            #if DEBUG
            let kind = far ? (reduce ? "fade" : "fly") : duration > 0 ? "glide" : "cut"; if mayFly || kind != "cut" { MapDebug.shared.moveCount += 1; MapDebug.shared.moves = Array((MapDebug.shared.moves + [kind]).suffix(12)) }
            #endif
            let cut = { map.setCamera(camera, withDuration: 0, animationTimingFunction: nil, edgePadding: pad, completionHandler: nil) }
            if Motion.off || duration <= 0 {
                cut()
            } else if reduce {
                if far { crossFade(map, jump: cut) } else { cut() }
            } else if far {
                let span = Double(map.bounds.width) * map.metersPerPoint(atLatitude: map.centerCoordinate.latitude)
                let ratio = Self.distance(map.centerCoordinate, camera.centerCoordinate) / max(span, 1)
                let flight = min(1.8, max(1.0, 0.7 + 0.25 * log2(1 + ratio)))
                flyUntil = Date().addingTimeInterval(flight)
                map.fly(to: camera, edgePadding: pad, withDuration: flight, completionHandler: nil)
            } else {
                flyUntil = .distantPast
                map.setCamera(camera, withDuration: duration, animationTimingFunction: CAMediaTimingFunction(name: timing), edgePadding: pad, completionHandler: nil)
            }
        }

        private static func distance(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
            Coordinate(lat: a.latitude, lon: a.longitude).distance(to: Coordinate(lat: b.latitude, lon: b.longitude))
        }

        private func crossesALot(_ map: MLNMapView, to camera: MLNMapCamera) -> Bool {
            guard map.bounds.width > 0 else { return false }
            let span = Double(map.bounds.width) * map.metersPerPoint(atLatitude: map.centerCoordinate.latitude)
            let zoom = MLNZoomLevelForAltitude(camera.altitude, camera.pitch, camera.centerCoordinate.latitude, map.bounds.size)
            return Self.distance(map.centerCoordinate, camera.centerCoordinate) > span * 0.75 || abs(zoom - map.zoomLevel) > 2.5
        }

        /// Reduce Motion's stand-in for a long camera move: the map fades out, jumps while unseen and fades back in.
        private func crossFade(_ map: MLNMapView, jump: @escaping () -> Void) {
            UIView.animate(withDuration: 0.12, delay: 0, options: [.beginFromCurrentState, .curveEaseIn]) { map.alpha = 0 } completion: { _ in
                jump()
                UIView.animate(withDuration: 0.25, delay: 0.1, options: [.beginFromCurrentState, .curveEaseOut]) { map.alpha = 1 }
            }
        }

        /// Changing the inset directly cuts the camera to the new centre; this eases it over the same time as the move around it.
        private func setInset(_ map: MLNMapView, _ inset: UIEdgeInsets) {
            guard map.contentInset != inset else { return }
            let animated = !Motion.off && !reduce
            map.setContentInset(inset, animated: animated, completionHandler: nil)
        }

        /// Changes the inset with nothing moving on screen: the camera takes the coordinate already at the new inset's centre. For
        /// just before a move, which the eased change would cut short or be cut short by.
        private func setInsetInPlace(_ map: MLNMapView, _ inset: UIEdgeInsets) {
            guard map.contentInset != inset else { return }
            let centre = map.convert(CGPoint(x: map.bounds.inset(by: inset).midX, y: map.bounds.inset(by: inset).midY), toCoordinateFrom: map)
            let zoom = map.zoomLevel, direction = map.direction
            map.setContentInset(inset, animated: false, completionHandler: nil)
            map.setCenter(centre, zoomLevel: zoom, direction: direction, animated: false)
        }

        private func clearRoutes(_ style: MLNStyle) {
            for id in ["fastest-casing", "fastest", "calmer-casing", "calmer"] {
                (style.source(withIdentifier: id) as? MLNShapeSource)?.shape = nil
                (style.layer(withIdentifier: id) as? MLNLineStyleLayer)?.lineOpacity = NSExpression(forConstantValue: 1.0)
            }
            for id in ["passed-casing", "passed"] { (style.source(withIdentifier: id) as? MLNShapeSource)?.shape = nil }
            splitAt = -1
            #if DEBUG
            if guiding { MapDebug.shared.routeClears += 1 }
            #endif
        }

        /// Guidance draws the followed route, the destination and the puck, and moves the camera as the mode says:
        /// following keeps the puck centred (heading-up puts it in the lower third), the overview fits the route, free leaves the map alone.
        private func updateGuidance(_ g: Guidance, map: MLNMapView, style: MLNStyle) {
            if !guiding {
                clearRoutes(style)
                guiding = true
                map.removeAnnotations(endpoints + pinAnnotations + (userDot.map { [$0] } ?? []))
                endpoints = []; pinAnnotations = []; pinKey = ""; userDot = nil; guidanceKey = ""; lastUser = nil; lastHeading = nil; lastAimed = nil; lastRaw = nil; lastReached = false; cameraMode = nil
                followZoom = true
            }
            let key = "\(g.version)|\(g.calmer)"
            let mode = "\(g.camera.mode)|\(Int(g.inset.top))|\(Int(g.inset.left))|\(Int(g.inset.bottom))|\(Int(g.inset.right))|\(Int(map.bounds.height))|\(g.version)"
            // The cards say how much of the map they cover once they are laid out; the zoom-in waits for that, so it is one move.
            let measured = g.inset != .zero
            let moving = max(flyUntil, zoomUntil).timeIntervalSinceNow
            if measured, mode != guidanceMode, cameraMode == g.camera.mode, moving > 0 {
                // A card that changes height during the zoom-in: changing the inset now would stop the camera halfway.
                insetCatchUp?.cancel()
                let work = DispatchWorkItem { [weak self, weak map] in if let map { self?.update(map) } }
                insetCatchUp = work
                DispatchQueue.main.asyncAfter(deadline: .now() + moving + 0.02, execute: work)
            } else if measured, mode != guidanceMode {
                guidanceMode = mode
                lastUser = nil
                switch g.camera.mode {
                case .overview:
                    followZoom = true
                    setInset(map, .zero)
                    let lats = g.coordinates.map(\.lat), lons = g.coordinates.map(\.lon)
                    let sw = CLLocationCoordinate2D(latitude: lats.min()!, longitude: lons.min()!)
                    let ne = CLLocationCoordinate2D(latitude: lats.max()!, longitude: lons.max()!)
                    let pad = UIEdgeInsets(top: g.inset.top + 24, left: g.inset.left + 32, bottom: g.inset.bottom + 24, right: max(g.inset.right, 16) + 32)
                    let fitted = fitting(pad, in: map.bounds.size)
                    let northUp = map.camera; northUp.heading = 0
                    let camera = map.camera(northUp, fitting: MLNCoordinateBounds(sw: sw, ne: ne), edgePadding: fitted)
                    move(map, to: camera, duration: 0.5, padding: fitted)
                case .followCourseUp, .followCompass:
                    // Coming back from the overview or a free look zooms back in; switching between travel and compass
                    // eases the turn over `Motion.camera`; a reroute keeps the current zoom.
                    if cameraMode != .followCourseUp && cameraMode != .followCompass { followZoom = true }
                    else if cameraMode != g.camera.mode { zoomUntil = Date().addingTimeInterval(Motion.camera(reduce)) }
                    let inset = followInset(g, in: map.bounds.size)
                    if followZoom { setInsetInPlace(map, inset) } else { setInset(map, inset) }
                case .free:
                    break
                }
                cameraMode = g.camera.mode
            }
            // Without a fix yet, the zoom-in goes to where the route starts.
            if g.user == nil, measured, followZoom, g.camera.isFollowing { aim(at: g.coordinates[0], map: map, courseUp: true, heading: startBearing(g)) }
            if key != guidanceKey {
                // A reroute replaces the line in place: the new shape goes in, and only the other pair is emptied.
                // Until the replacement arrives the previous route stays drawn.
                let prefix = g.calmer ? "calmer" : "fastest"
                splitAt = -1
                let other = g.calmer ? "fastest" : "calmer"
                if (style.source(withIdentifier: other) as? MLNShapeSource)?.shape != nil {
                    for id in [other, other + "-casing"] { (style.source(withIdentifier: id) as? MLNShapeSource)?.shape = nil }
                }
                (style.layer(withIdentifier: "leader") as? MLNLineStyleLayer)?.lineColor = constant(g.calmer ? .calmer : .fastest)
                #if DEBUG
                // What the drawn line is styled as, read back from the layers: fastest is the palette's grey, calmer the dusk blue.
                let colour: (String) -> String = { id in ((style.layer(withIdentifier: id) as? MLNLineStyleLayer)?.lineColor?.constantValue as? UIColor)?.hexString ?? "none" }
                MapDebug.shared.lineStyle = "\(prefix) \(colour(prefix)) leader \(colour("leader"))"
                #endif
                drawProgress(g, style: style)
                map.removeAnnotations(guidanceAnnotations)
                let end = MapDestination()
                end.coordinate = CLLocationCoordinate2D(latitude: g.destination.lat, longitude: g.destination.lon)
                guidanceAnnotations = [end]
                map.addAnnotations(guidanceAnnotations)
                guidanceKey = key
            }
            drawProgress(g, style: style)
            if g.turn != lastTurn || key != turnKey {
                lastTurn = g.turn; turnKey = key
                (style.layer(withIdentifier: "turn") as? MLNCircleStyleLayer)?.circleStrokeColor = constant(g.calmer ? .calmer : .fastest)
                let point = g.turn.map { c in let f = MLNPointFeature(); f.coordinate = CLLocationCoordinate2D(latitude: c.lat, longitude: c.lon); return f }
                (style.source(withIdentifier: "turn") as? MLNShapeSource)?.shape = point
            }
            // The arrow keeps the last known course while stopped, as the map does; the dot never invents one.
            let heading = g.heading
            let aimed = g.camera.mode == .followCompass ? (g.compass ?? g.heading) : g.heading
            if let user = g.user, user != lastUser || heading != lastHeading || aimed != lastAimed || g.rawUser != lastRaw || g.reachedRoute != lastReached {
                let tick = Motion.camera(reduce, min(1, max(0.1, Date().timeIntervalSince(lastFollow))))
                lastFollow = Date()
                placePuck(user, heading: heading, map: map, duration: tick)
                if g.camera.isFollowing, measured { aim(at: user, map: map, courseUp: true, heading: aimed ?? (followZoom ? startBearing(g) : nil), tick: tick) }
                drawLeader(from: g.rawUser ?? user, g, style: style)
                lastUser = user; lastHeading = heading; lastAimed = aimed; lastRaw = g.rawUser; lastReached = g.reachedRoute
            }
        }

        /// Splits the followed line at the user's progress: the part behind goes to the muted `passed` layers, the part ahead stays on
        /// the route's own layers. Only the two sources' shapes change, in place and in the same turn, so nothing blanks and no
        /// layer is added or removed. It redraws every 4 m of progress, and on a new line (`splitAt` reset).
        private func drawProgress(_ g: Guidance, style: MLNStyle) {
            let travelled = min(max(0, g.travelled), RouteLine.length(g.coordinates))
            guard splitAt < 0 || abs(travelled - splitAt) >= 4 else { return }
            splitAt = travelled
            let (passed, ahead) = RouteLine.split(g.coordinates, atMeters: travelled)
            func shape(_ line: [Coordinate]) -> MLNPolyline? {
                guard line.count > 1 else { return nil }
                var coords = line.map { CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon) }
                return MLNPolyline(coordinates: &coords, count: UInt(coords.count))
            }
            let prefix = g.calmer ? "calmer" : "fastest"
            let aheadShape = shape(ahead), passedShape = shape(passed)
            for id in [prefix, prefix + "-casing"] { (style.source(withIdentifier: id) as? MLNShapeSource)?.shape = aheadShape }
            for id in ["passed", "passed-casing"] { (style.source(withIdentifier: id) as? MLNShapeSource)?.shape = passedShape }
            #if DEBUG
            let colour = ((style.layer(withIdentifier: "passed") as? MLNLineStyleLayer)?.lineColor?.constantValue as? UIColor)?.hexString ?? "none"
            MapDebug.shared.passed = "\(Int(RouteLine.length(passed).rounded())) ahead \(Int(RouteLine.length(ahead).rounded())) \(colour)"
            #endif
        }

        /// A dashed leader from the device's own fix to the route's first coordinate while they are apart and the reroute gate
        /// has not seen the user on the route (a good fix within `RerouteGate.reachedMeters`): the start is a snapped node, so a trip can begin a block from where the line does.
        private func drawLeader(from user: Coordinate, _ g: Guidance, style: MLNStyle) {
            let source = style.source(withIdentifier: "leader") as? MLNShapeSource
            let gap = g.coordinates.first.map { user.distance(to: $0) } ?? 0
            let drawn = !g.reachedRoute && gap > Self.leaderMeters
            if drawn, let first = g.coordinates.first {
                var coords = [user, first].map { CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon) }
                source?.shape = MLNPolyline(coordinates: &coords, count: 2)
            } else if source?.shape != nil {
                source?.shape = nil
            }
            #if DEBUG
            MapDebug.shared.leaderMeters = drawn ? gap : 0
            #endif
        }

        /// Heading-up puts the puck a third of the way up the free map area, so most of the screen shows the road ahead.
        private func followInset(_ g: Guidance, in size: CGSize) -> UIEdgeInsets {
            var inset = g.inset
            if g.camera.isFollowing { inset.top += max(0, size.height - g.inset.top - g.inset.bottom) / 3 }
            return inset
        }

        /// Glides the puck between position updates and turns its arrow, so following looks continuous.
        private func placePuck(_ user: Coordinate, heading: Double?, map: MLNMapView, duration: TimeInterval) {
            let point = CLLocationCoordinate2D(latitude: user.lat, longitude: user.lon)
            if let puck {
                if duration > 0 { UIView.animate(withDuration: duration, delay: 0, options: [.curveLinear, .beginFromCurrentState]) { puck.coordinate = point } }
                else { puck.coordinate = point }
            } else {
                let new = MapPuck(); new.coordinate = point; puck = new; map.addAnnotation(new)
            }
            puckHeading = heading
            (puck.flatMap { map.view(for: $0) } as? PuckView)?.show(heading: heading, duration: duration, fade: Motion.camera(reduce, 0.2))
            #if DEBUG
            MapDebug.shared.marker = heading.map { "point \(Int($0.rounded()))" } ?? "ring"
            #endif
        }

        /// Moves the camera onto the user. Zooming in (start, leaving the overview or a free look) is a longer eased move;
        /// in between, positions and heading changes glide linearly over the time since the last fix.
        /// The way the route sets off, for a zoom-in before the phone knows its own heading: the map then lands facing the route
        /// and doesn't turn a moment later.
        private func startBearing(_ g: Guidance) -> Double? {
            g.travelled < 20 ? RouteLine.startBearing(g.coordinates) : nil
        }

        private func aim(at user: Coordinate, map: MLNMapView, courseUp: Bool, heading: Double?, tick: TimeInterval = 0) {
            let point = CLLocationCoordinate2D(latitude: user.lat, longitude: user.lon)
            guard Date() >= flyUntil else { return }
            let camera = map.camera
            camera.centerCoordinate = point
            camera.heading = courseUp ? (heading ?? camera.heading) : 0
            let zooming = Date() < zoomUntil
            if followZoom || zooming {
                camera.altitude = MLNAltitudeForZoomLevel(16, 0, point.latitude, map.bounds.size)
                let first = followZoom
                if followZoom { zoomUntil = Date().addingTimeInterval(Motion.camera(reduce, 0.8)); followZoom = false }
                // The first call is the zoom-in (it may fly); later ones while it runs retarget with an ease-out, not a new ease-in.
                move(map, to: camera, duration: first ? 0.8 : max(0, zoomUntil.timeIntervalSinceNow), timing: first ? .easeInEaseOut : .easeOut, mayFly: first)
            } else {
                move(map, to: camera, duration: tick, timing: .linear)
            }
        }

        private func endGuidance(map: MLNMapView, style: MLNStyle) {
            guiding = false
            map.removeAnnotations(guidanceAnnotations + (puck.map { [$0] } ?? []))
            guidanceAnnotations = []; puck = nil; lastUser = nil; lastHeading = nil; puckHeading = nil; cameraMode = nil
            guidanceKey = ""; guidanceMode = ""; lastFollow = .distantPast; zoomUntil = .distantPast; flyUntil = .distantPast; splitAt = -1
            insetCatchUp?.cancel()
            // The fit that follows in the same update turns the map north up.
            setInsetInPlace(map, .zero)
            clearRoutes(style)
            (style.source(withIdentifier: "leader") as? MLNShapeSource)?.shape = nil
            (style.source(withIdentifier: "turn") as? MLNShapeSource)?.shape = nil; lastTurn = nil; turnKey = ""
            #if DEBUG
            MapDebug.shared.leaderMeters = 0
            #endif
            routeKey = ""; focusKey = ""; pinKey = ""
        }

        /// A pan, pinch or zoom gesture hands the camera to the user.
        func mapView(_ mapView: MLNMapView, regionWillChangeWith reason: MLNCameraChangeReason, animated: Bool) {
            if guiding, latest?.guidance?.camera.mode == .free { return }
            let gestures: MLNCameraChangeReason = [.gesturePan, .gesturePinch, .gestureZoomIn, .gestureZoomOut, .gestureOneFingerZoom, .gestureRotate]
            if !reason.isDisjoint(with: gestures) {
                latest?.onCameraGesture()
                #if DEBUG
                FrameMeter.shared.counting = true
                #endif
            }
            // Elements stand where markers were; they come back when the map stops.
            if reportedPlaces { reportedPlaces = false; publish([]) }
        }

        private func pinKey(_ s: SeattleMap) -> String { s.selected?.id ?? "" }

        @objc func longPressed(_ gesture: UILongPressGestureRecognizer) {
            guard gesture.state == .began, let map = gesture.view as? MLNMapView else { return }
            let c = map.convert(gesture.location(in: map), toCoordinateFrom: map)
            latest?.onLongPress(Coordinate(lat: c.latitude, lon: c.longitude))
        }

        func mapView(_ mapView: MLNMapView, didSelect annotation: MLNAnnotation) {
            mapView.deselectAnnotation(annotation, animated: false)
        }

        /// Map colours are constants in the style, so they are resolved for the current scheme and re-applied when it changes.
        private func applyColors(_ scheme: ColorScheme, map: MLNMapView, style: MLNStyle) {
            appliedScheme = scheme
            traits = UITraitCollection(userInterfaceStyle: scheme == .dark ? .dark : .light)
            (style.layer(withIdentifier: "background") as? MLNBackgroundStyleLayer)?.backgroundColor = constant(.mapLand)
            for (id, color) in Self.baseLayers {
                if let fill = style.layer(withIdentifier: id) as? MLNFillStyleLayer { fill.fillColor = constant(color) }
                if let line = style.layer(withIdentifier: id) as? MLNLineStyleLayer { line.lineColor = constant(color) }
            }
            // Dots need no casing: the casing's layer stays for the shared shape handling, drawn clear.
            for (id, color) in [("fastest-casing", UIColor.clear), ("fastest", .fastest), ("calmer-casing", .systemBackground), ("calmer", .calmer)] {
                (style.layer(withIdentifier: id) as? MLNLineStyleLayer)?.lineColor = constant(color)
            }
            for (id, color) in [("passed-casing", UIColor.systemBackground), ("passed", .passedRoute)] {
                (style.layer(withIdentifier: id) as? MLNLineStyleLayer)?.lineColor = constant(color)
            }
            for kind in ["path", "road", "arterial"] {
                guard let layer = style.layer(withIdentifier: "street-labels-\(kind)") as? MLNSymbolStyleLayer else { continue }
                layer.textColor = constant(.mapStreetLabel)
                layer.textHaloColor = constant(.mapStreetLabelHalo)
            }
            (style.layer(withIdentifier: "leader") as? MLNLineStyleLayer)?.lineColor = constant(latest?.guidance?.calmer == true ? .calmer : .fastest)
            (style.layer(withIdentifier: "turn") as? MLNCircleStyleLayer)?.circleStrokeColor = constant(latest?.guidance?.calmer == true ? .calmer : .fastest)
            (style.layer(withIdentifier: "turn") as? MLNCircleStyleLayer)?.circleStrokeColor = constant(latest?.guidance?.calmer == true ? .calmer : .fastest)
            // Annotation views are drawn once, so re-add them to pick up the new colours.
            let extras: [MLNPointAnnotation] = guidanceAnnotations + (puck.map { [$0] } ?? []) + (userDot.map { [$0] } ?? [])
            map.removeAnnotations(shownLabels + endpoints + pinAnnotations + extras)
            map.addAnnotations(shownLabels + endpoints + pinAnnotations + extras)
        }
        private func constant(_ color: UIColor) -> NSExpression { NSExpression(forConstantValue: color.resolvedColor(with: traits)) }

        /// Never asks for more padding than the map has room for, or MapLibre ignores the fit.
        private func fitting(_ padding: UIEdgeInsets, in size: CGSize) -> UIEdgeInsets {
            var p = padding
            let spareX = size.width - p.left - p.right - 80, spareY = size.height - p.top - p.bottom - 80
            if spareX < 0 { p.left = max(16, p.left + spareX / 2); p.right = max(16, p.right + spareX / 2) }
            if spareY < 0 { p.top = max(16, p.top + spareY / 2); p.bottom = max(16, p.bottom + spareY / 2) }
            return p
        }

        /// Whether a route runs through a district name, roughly the size the name is drawn at the zoom that fits a route. It steps aside then.
        private func crosses(_ label: MapLabel, routes: [Route]) -> Bool {
            routes.contains { $0.coordinates.contains { abs($0.lat - label.coordinate.latitude) < 0.003 && abs($0.lon - label.coordinate.longitude) < 0.008 } }
        }

        private func shape(_ route: Route?) -> MLNPolyline? {
            guard let route, route.coordinates.count > 1 else { return nil }
            var coordinates = route.coordinates.map { CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon) }
            return MLNPolyline(coordinates: &coordinates, count: UInt(coordinates.count))
        }

        func mapView(_ mapView: MLNMapView, viewFor annotation: MLNAnnotation) -> MLNAnnotationView? {
            let background = UIColor.systemBackground.resolvedColor(with: traits)
            let view: MLNAnnotationView
            switch annotation {
            case is MapOrigin:
                view = MLNAnnotationView(reuseIdentifier: nil)
                view.frame = CGRect(x: 0, y: 0, width: 18, height: 18)
                view.backgroundColor = background
                view.layer.borderColor = UIColor.calmer.resolvedColor(with: traits).cgColor
                view.layer.borderWidth = 4
                view.layer.cornerRadius = 9
            case let dot as MapPuck:
                let puckView = PuckView(traits: traits)
                if dot === puck { puckView.show(heading: puckHeading, duration: 0, fade: 0) }
                else if let heading = userDotHeading { puckView.show(heading: heading, duration: 0, fade: 0) }
                view = puckView
            case is MapDestination:
                view = MLNAnnotationView(reuseIdentifier: nil)
                view.frame = CGRect(x: 0, y: 0, width: 22, height: 22)
                view.backgroundColor = UIColor.calmer.resolvedColor(with: traits)
                view.layer.borderColor = background.cgColor
                view.layer.borderWidth = 3
                view.layer.cornerRadius = 11
            case let pin as MapPin:
                view = MLNAnnotationView(reuseIdentifier: nil)
                view.frame = CGRect(x: 0, y: 0, width: 22, height: 22)
                view.backgroundColor = UIColor.calmer.resolvedColor(with: traits)
                view.layer.borderColor = background.cgColor
                view.layer.borderWidth = 3
                view.layer.cornerRadius = 11
                view.isAccessibilityElement = true
                view.accessibilityLabel = pin.title
                fadeIn(view)
                return view
            case is MapLabel:
                view = MLNAnnotationView(reuseIdentifier: nil)
                let label = UILabel(); label.textAlignment = .center; label.numberOfLines = 2
                // Districts in tracked capitals, water in italics: the title's case says which.
                let title = (annotation.title ?? nil) ?? ""
                let water = title != title.uppercased()
                label.attributedText = NSAttributedString(string: title, attributes: [
                    .font: water ? UIFont.italicSystemFont(ofSize: 11) : UIFont.systemFont(ofSize: 10, weight: .semibold),
                    .kern: water ? 0 : 0.8, .foregroundColor: (water ? UIColor.mapWaterLabel : .mapLabel).resolvedColor(with: traits),
                ])
                label.frame = CGRect(x: 0, y: 0, width: 95, height: 32)
                view.frame = label.bounds; view.addSubview(label)
            default:
                return nil
            }
            if annotation is MapOrigin || annotation is MapDestination { fadeIn(view) }
            view.isAccessibilityElement = false
            return view
        }

        /// The selected pin and route ends fade in instead of popping onto the map.
        private func fadeIn(_ view: UIView) {
            guard Motion.camera(reduce) > 0 else { return }
            view.alpha = 0
            UIView.animate(withDuration: 0.25, delay: 0.1, options: .curveEaseOut) { view.alpha = 1 }
        }
    }
}
private final class MapLabel: MLNPointAnnotation {}
private final class MapPin: MLNPointAnnotation {
    init(place: Place) {
        super.init()
        title = place.shortName
        coordinate = CLLocationCoordinate2D(latitude: place.lat, longitude: place.lon)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}
private final class MapOrigin: MLNPointAnnotation {}
private final class MapPuck: MLNPointAnnotation {}

/// The user's marker: the route ring, in `userLocation` blue with a white outer ring and centre, and a faint dark halo so it reads on
/// light and dark land and on the route line. The view turns with the map, so a layer's own rotation is the course from north and
/// heading-up leaves the point at the top of the screen.
///
/// - Ring: heading unknown. A 28 pt disc whose white centre makes it a thick ring. No direction is drawn.
/// - Pointed ring: a course is known, outside guidance or in it. The outline grows into one rounded point 24 pt from the centre,
///   like a teardrop. It keeps the last course while stopped.
///
/// The two shapes crossfade; the turn itself is the caller's `duration`.
private final class PuckView: MLNAnnotationView {
    private static let radius: CGFloat = 14, tip: CGFloat = 24, outline: CGFloat = 2.5, centre: CGFloat = 6
    private let round = CALayer()
    private let pointed = CALayer()
    private var shown: Double?
    init(traits: UITraitCollection) {
        super.init(reuseIdentifier: nil)
        frame = CGRect(x: 0, y: 0, width: 72, height: 72)
        rotatesToMatchCamera = true
        let blue = UIColor.userLocation.resolvedColor(with: traits)
        let middle = CGPoint(x: 36, y: 36)
        let o = Self.outline
        // Each shape is a dark halo, a white outer ring (a stroke twice as wide, hidden under the fill) and the blue body.
        func build(_ path: CGPath, into host: CALayer) {
            host.frame = bounds
            let halo = CAShapeLayer()
            halo.path = path; halo.fillColor = UIColor.black.withAlphaComponent(0.3).cgColor
            halo.strokeColor = UIColor.black.withAlphaComponent(0.3).cgColor; halo.lineWidth = o * 2 + 3; halo.lineJoin = .round
            let white = CAShapeLayer()
            white.path = path; white.fillColor = UIColor.white.cgColor
            white.strokeColor = UIColor.white.cgColor; white.lineWidth = o * 2; white.lineJoin = .round
            let body = CAShapeLayer()
            body.path = path; body.fillColor = blue.cgColor
            host.addSublayer(halo); host.addSublayer(white); host.addSublayer(body)
        }
        build(UIBezierPath(arcCenter: middle, radius: Self.radius, startAngle: 0, endAngle: 2 * .pi, clockwise: true).cgPath, into: round)
        build(Self.teardrop(centre: middle), into: pointed)
        layer.addSublayer(round)
        layer.addSublayer(pointed)
        pointed.opacity = 0
        let hole = CALayer()
        hole.frame = CGRect(x: 36 - Self.centre, y: 36 - Self.centre, width: Self.centre * 2, height: Self.centre * 2)
        hole.backgroundColor = UIColor.white.cgColor; hole.cornerRadius = Self.centre
        layer.addSublayer(hole)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The ring's circle with tangent lines out to a point `tip` from the centre, pointing up, and a small round at the point.
    private static func teardrop(centre c: CGPoint) -> CGPath {
        let r = radius
        let alpha = acos(r / tip)                       // tangent points sit this far round from the tip, seen from the centre
        let tangentAxis = r * cos(alpha), tangentSide = r * sin(alpha)
        let f: CGFloat = 0.2                            // how far down each tangent line the round starts
        // The quad's apex is (P0 + 2C + P2) / 4; solve for the control distance that puts it at `tip`.
        let control = (tip - f * tangentAxis / 2) / (1 - f / 2)
        let right = CGPoint(x: c.x + tangentSide, y: c.y - tangentAxis)
        let left = CGPoint(x: c.x - tangentSide, y: c.y - tangentAxis)
        let apex = CGPoint(x: c.x, y: c.y - control)
        func along(_ t: CGPoint) -> CGPoint { CGPoint(x: apex.x + f * (t.x - apex.x), y: apex.y + f * (t.y - apex.y)) }
        let path = UIBezierPath()
        path.move(to: right)
        path.addArc(withCenter: c, radius: r, startAngle: -.pi / 2 + alpha, endAngle: 3 * .pi / 2 - alpha, clockwise: true)
        path.addLine(to: along(left))
        path.addQuadCurve(to: along(right), controlPoint: apex)
        path.close()
        return path.cgPath
    }

    /// Shows the right marker for `heading` (degrees from north), turning over `duration` and crossfading over `fade`.
    /// Without a heading it is the plain ring.
    func show(heading: Double?, duration: TimeInterval, fade: TimeInterval) {
        defer { shown = heading }
        guard let heading else {
            animate(fade) { pointed.opacity = 0; round.opacity = 1 }
            return
        }
        let rotation = CATransform3DMakeRotation(heading * .pi / 180, 0, 0, 1)
        if shown == nil {
            // Appearing after not knowing: turn first, unseen, then fade in.
            CATransaction.begin(); CATransaction.setDisableActions(true)
            pointed.transform = rotation
            CATransaction.commit()
        }
        animate(duration) { pointed.transform = rotation }
        animate(fade) { pointed.opacity = 1; round.opacity = 0 }
    }
    private func animate(_ duration: TimeInterval, _ changes: () -> Void) {
        CATransaction.begin()
        CATransaction.setAnimationDuration(duration)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .linear))
        changes()
        CATransaction.commit()
    }
}
private final class MapDestination: MLNPointAnnotation {}
