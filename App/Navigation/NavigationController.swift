import AVFoundation
import CoreLocation
import Combine
import Foundation
import Observation
import UIKit
import PeoplemapsCore
@preconcurrency import FerrostarCore
@preconcurrency import FerrostarCoreFFI

/// Owns Ferrostar's engine for one guided trip and publishes what the guidance screen shows.
/// Thresholds follow `Docs/NAVIGATION.md`: `RerouteGate` reads every raw fix and says when to reroute, and the
/// controller works the new route out itself (the engine's own off-route check is off); steps advance by distance
/// to the end of the step, arrival within 20 m.
@MainActor @Observable
final class NavigationController {
    private(set) var isActive = false
    private(set) var stepIndex = 0
    /// What the top card shows: the upcoming maneuver (or "Head north on…" until the user has set off).
    private(set) var currentStep: NavigationStep?
    private(set) var distanceToManeuver = 0.0
    private(set) var remainingMeters = 0.0
    private(set) var remainingSeconds = 0.0
    private(set) var coordinate: Coordinate?
    private(set) var course: Double?
    private(set) var speed: Double?
    /// The course smoothed over recent fixes, in degrees from north, kept while the user is stopped so the map does
    /// not swing back north at every light. Nil until the first known course.
    private(set) var heading: Double?
    /// The phone's compass (true heading) while guiding; nil when unknown. Fed by `setCompass`.
    private(set) var compass: Double?
    @ObservationIgnored private var blender = HeadingBlender()
    /// Moving at 1 m/s or more (or at an unknown speed with a known course): the puck shows its heading only then.
    private(set) var isMoving = false
    /// The latest fix as the device reported it (the engine's `userLocation`), not snapped onto the route. The leader is drawn from it.
    private(set) var rawCoordinate: Coordinate?
    /// Whether the reroute gate has seen a good fix within `RerouteGate.reachedMeters` of the route since it was installed.
    private(set) var hasReachedRoute = false
    private(set) var isRerouting = false
    private(set) var hasArrived = false
    /// Geometry of the route being followed; `routeVersion` changes whenever it is replaced (start or reroute).
    private(set) var routeGeometry: [Coordinate] = []
    private(set) var routeVersion = 0
    /// Metres of `routeGeometry` already driven; 0 on a fresh route, so a reroute never inherits the old split.
    private(set) var travelledMeters = 0.0
    /// The street being travelled, from the route; nil on an unnamed stretch or while off the route.
    private(set) var currentStreet: String?
    /// Where the upcoming maneuver happens, for the map's marker; nil before setting off and at the last step.
    private(set) var turnPoint: Coordinate?
    @ObservationIgnored private var offRoute = false
    @ObservationIgnored private var routeMeters = 0.0
    /// Routes installed after the first one in this trip.
    private(set) var rerouteCount = 0
    private(set) var mode = TravelMode.drive
    private(set) var calmerRoute = false
    private(set) var destination: Place?
    /// The maneuver after the one the card shows ("Then: right onto Halladay St"), nil when the card shows the last one.
    private(set) var thenStep: NavigationStep?
    /// What the arrival summary shows: whole-trip distance and time, and the main differences from the fastest route.
    private(set) var tripMeters = 0.0
    private(set) var tripSeconds = 0.0
    private(set) var tripNotes: [String] = []
    /// What the calmer route costs, said apart from the gains: time over the fastest.
    private(set) var tripCost: String?

    /// The note for the step the card is showing.
    var calmNote: String? { currentStep?.calmNote }
    var instruction: String {
        guard let step = currentStep else { return "" }
        if step.maneuver == .arrive, let destination { return "Arrive at \(destination.shortName)" }
        return Self.longened(step.instruction)
    }

    /// `--long-street-names` (UI tests) pads street names so text sizes can be checked against the longest Seattle ones.
    static func longened(_ text: String) -> String {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--long-street-names"), text.contains(" onto ") { return text + " Northeast Boulevard Extension" }
        #endif
        return text
    }

    /// "right onto Halladay St": the next maneuver in lower case, for the "Then:" row.
    var thenText: String {
        guard let step = thenStep else { return "" }
        if step.maneuver == .arrive, let destination { return "arrive at \(destination.shortName)" }
        let long = Self.longened(step.instruction)
        let text = long.hasPrefix("Turn ") ? String(long.dropFirst(5)) : long
        return text.prefix(1).lowercased() + text.dropFirst()
    }

    @ObservationIgnored private let router: any RouteComputing
    @ObservationIgnored private var core: FerrostarCore?
    @ObservationIgnored private var subscription: AnyCancellable?
    @ObservationIgnored private var active: AdaptedRoute?
    @ObservationIgnored private var location: LocationProviding?
    @ObservationIgnored private var observer: SpokenInstructionObserver?
    /// Not following: a trip left standing in the background (`BackgroundRest`), until the app is opened again.
    private var paused = false
    /// Set while the app is in the background, where guidance goes on by voice.
    @ObservationIgnored private var rest: BackgroundRest?
    @ObservationIgnored private var arrivalHandled = false
    /// Routes handed to Ferrostar, by token, so a reroute's plan can be found when the engine switches to it.
    @ObservationIgnored private var known: [UUID: AdaptedRoute] = [:]
    @ObservationIgnored private var gate = RerouteGate(mode: .drive)
    @ObservationIgnored private var carryOn = CarryOn()
    @ObservationIgnored private var catchUp = StepCatchUp()
    /// Where each travelled step of the route ends, in metres along it.
    @ObservationIgnored private var stepEnds: [Double] = []
    /// The latest raw fix placed on the route, until it has been checked against the engine's step.
    @ObservationIgnored private var placed: (along: Double, off: Double, accuracy: Double, turn: Double?)?
    @ObservationIgnored private var provider: OwnRouteProvider?
    @ObservationIgnored private var rerouteTask: Task<Void, Never>?
    /// The time of the last fix the gate was shown, so a state published twice for one fix counts once.
    @ObservationIgnored private var judged: Date?
    /// How long a reroute may run before the screen says so: most land sooner, and a card that flashes reads as a fault.
    private static let reroutingNoticeDelay = 0.6

    /// Last instruction the engine asked to be spoken, recorded even when muted. Read by the UI-test probe only.
    private(set) var lastSpoken = ""
    /// Fixes followed while the app was in the background. Read by the UI-test probe only.
    @ObservationIgnored private(set) var backgroundFixes = 0
    private(set) var keepingAwake = false
    /// The last few spoken lines with the time each was said, for problem reports.
    @ObservationIgnored private(set) var spokenLog: [(text: String, at: Date)] = []
    /// Changes with every trip, so marked moments can be matched to the trip that ends.
    private(set) var tripID = UUID()
    @ObservationIgnored private var tripDraft: UsageLogger.Draft?
    /// The step last written to the detailed log, so only a change is.
    @ObservationIgnored private var loggedStep = -1
    @ObservationIgnored private var loggedSpoken = ""
    var isPaused: Bool { paused }

    init(router: any RouteComputing) { self.router = router }

    /// Distance walked along a step before "Head north on…" gives way to the next maneuver.
    private static let setOffMeters = 40.0
    /// Below this the course is noise, so the puck shows no heading.
    private static let movingSpeed = 1.0

    /// Halfway from the last heading to the new course along the shorter arc; changes under 2° are ignored as jitter.
    static func smoothed(_ heading: Double?, towards course: Double) -> Double {
        guard let heading else { return course }
        var delta = (course - heading).truncatingRemainder(dividingBy: 360)
        if delta > 180 { delta -= 360 } else if delta < -180 { delta += 360 }
        if abs(delta) < 2 { return heading }
        return (heading + delta / 2 + 360).truncatingRemainder(dividingBy: 360)
    }

    /// Compass heading from Core Location; stopped or slow, it is what says which way the person faces.
    func setCompass(_ degrees: Double?) {
        guard degrees != compass else { return }
        compass = degrees
        if isActive { refreshHeading() }
    }

    /// Course above walking pace, compass below it or without a course, blended over a moment (`HeadingBlender`), then smoothed.
    private func refreshHeading() {
        if let target = blender.update(course: course, speed: speed, compass: compass, at: Date()) {
            heading = Self.smoothed(heading, towards: target)
        }
    }

    #if DEBUG
    static var simulating: Bool {
        #if targetEnvironment(simulator)
        !ProcessInfo.processInfo.arguments.contains("--real-location")
        #else
        ProcessInfo.processInfo.arguments.contains("--simulate-route")
        #endif
    }
    #endif

    func start(comparison: RouteComparison, useCalmer: Bool, muted: Bool) {
        stop()
        let request = comparison.request
        let chosen = (useCalmer ? comparison.calmer : nil) ?? comparison.fastest
        let usingCalmer = useCalmer && comparison.calmer != nil
        guard let adapted = try? FerrostarAdapter.convert(chosen.navigationPlan(mode: request.mode), destination: request.destination) else { return }

        let provider = OwnRouteProvider(router: router, destination: request.destination, mode: request.mode,
                                        extraMinutes: request.extraMinutes, preferences: request.preferences, preferCalmer: usingCalmer,
                                        recordRoutes: DriveLogger.enabled) { [weak self] adapted in
            Task { @MainActor in self?.remember(adapted) }
        }
        self.provider = provider
        let location: LocationProviding
        #if DEBUG
        if Self.simulating {
            let sim = SimulatedLocationProvider()
            let first = adapted.route.geometry[0]
            sim.lastLocation = UserLocation(coordinates: first, horizontalAccuracy: 5, courseOverGround: nil, timestamp: Date(), speed: nil)
            // One tick a second at the route's own average speed is real time; replay four times faster.
            sim.warpFactor = ProcessInfo.processInfo.arguments.contains("--fast-simulation") ? 40 : 4
            // `--hold-simulation`: the device stays at the first fix, a stopped fix with no course.
            if ProcessInfo.processInfo.arguments.contains("--hold-simulation") {
                sim.lastLocation = UserLocation(coordinates: first, horizontalAccuracy: 5, courseOverGround: nil, timestamp: Date(), speed: Speed(value: 0, accuracy: 0.1))
            } else { try? sim.setSimulatedRoute(adapted.route, resampleDistance: max(1, adapted.plan.meters / max(1, adapted.plan.seconds))) }
            location = sim
        } else {
            location = GuidanceLocation(activity: Self.activity(request.mode))
        }
        #else
        location = GuidanceLocation(activity: Self.activity(request.mode))
        #endif

        self.location = location
        let observer = SpokenInstructionObserver(synthesizer: GuidanceSpeaker(), isMuted: muted)
        self.observer = observer
        let core = FerrostarCore(customRouteProvider: provider, locationProvider: location,
                                 navigationControllerConfig: Self.config(for: request.mode),
                                 spokenInstructionObserver: observer)
        self.core = core
        gate = RerouteGate(mode: request.mode); carryOn = CarryOn()
        mode = request.mode; calmerRoute = usingCalmer; destination = request.destination
        tripMeters = adapted.plan.meters; tripSeconds = adapted.plan.seconds
        tripNotes = Self.notes(comparison, calmer: usingCalmer)
        tripCost = Self.cost(comparison, calmer: usingCalmer)
        hasArrived = false; isRerouting = false; isActive = true; rerouteCount = 0; blender = HeadingBlender(holdsCourse: request.mode == .drive); refreshHeading()
        arrivalHandled = false; paused = false; rest = nil; backgroundFixes = 0; lastSpoken = ""; spokenLog = []; tripID = UUID()
        tripDraft = UsageLogger.Draft(comparison: comparison, started: usingCalmer ? .calmer : .fastest)
        loggedStep = -1; loggedSpoken = ""
        DriveLogger.startTrip(comparison, calmer: usingCalmer)
        keepAwake(true)
        AppEvents.shared.log(.navigation, "guidance started", mode: request.mode, state: usingCalmer ? "calmer" : "fastest", ["steps": Double(adapted.plan.steps.count)])
        subscription = core.$state.receive(on: DispatchQueue.main).sink { [weak self] state in
            MainActor.assumeIsolated { self?.apply(state) }
        }
        var first = adapted
        if request.origin.id == "current-location" { first.startGap = comparison.originSnapMeters }
        install(first)
        do { try core.startNavigation(route: adapted.route) } catch { DriveLogger.event("start_failed"); stop() }
    }

    /// What the calmer route avoided (ticks on the arrival card); no extra time counts as a gain too.
    private static func notes(_ comparison: RouteComparison, calmer: Bool) -> [String] {
        guard calmer, comparison.calmer != nil else { return [] }
        let gains = Array(comparison.reasons.filter { !$0.hasPrefix("Tradeoff") }.prefix(2))
        return comparison.extraTimeLabel == "No extra time" ? gains + ["No extra time compared with the fastest route"] : gains
    }
    /// What it cost in time, shown apart from the gains with a neutral glyph.
    private static func cost(_ comparison: RouteComparison, calmer: Bool) -> String? {
        guard calmer, comparison.calmer != nil else { return nil }
        let extra = comparison.extraTimeLabel
        if extra == "No extra time" { return nil }
        return extra.hasPrefix("<1") ? "Under a minute longer than the fastest route" : "\(extra.dropFirst()) longer than the fastest route"
    }

    /// Follows the stored preference; muting stops anything being said at once.
    func setMuted(_ muted: Bool) {
        if let observer, observer.isMuted != muted { observer.toggleMute(); DriveLogger.event("mute", ["muted": .bool(muted)]) }
    }

    /// The app left the screen: guidance goes on by voice, until the trip stands still for long (`BackgroundRest`).
    func enterBackground() {
        guard isActive, rest == nil else { return }
        rest = BackgroundRest()
        DriveLogger.event("background")
    }

    func enterForeground() {
        guard isActive, rest != nil else { return }
        rest = nil
        DriveLogger.event("foreground")
        guard paused else { return }
        paused = false
        if !hasArrived { location?.startUpdating() }
    }

    private func pause() {
        paused = true
        DriveLogger.event("rested")
        observer?.stopAndClearQueue()
        location?.stopUpdating()
    }

    private func keepAwake(_ on: Bool) { UIApplication.shared.isIdleTimerDisabled = on; keepingAwake = on }

    /// Arrival: stop location, let the screen sleep again, and say it once.
    private func arrive() {
        guard !arrivalHandled else { return }
        arrivalHandled = true
        rerouteTask?.cancel(); rerouteTask = nil; isRerouting = false
        AppEvents.shared.log(.navigation, "arrived", ["reroutes": Double(rerouteCount)])
        DriveLogger.event("arrived", ["reroutes": .num(rerouteCount), "spoken": .text(destination.map { "You've arrived at \($0.shortName)" })])
        finishTrip(.arrived)
        location?.stopUpdating()
        keepAwake(false)
        guard let observer, let name = destination?.shortName else { return }
        lastSpoken = SpokenText.normalize("You've arrived at \(name)")
        spokenLog.append((lastSpoken, Date()))
        observer.spokenInstructionTriggered(SpokenInstruction(text: "You've arrived at \(name)", ssml: nil, triggerDistanceBeforeManeuver: 0, utteranceId: UUID()))
    }

    /// Logs the trip once, only when the usage log is on. A trip that stops without arriving ended early.
    private func finishTrip(_ ended: UsageLog.Ended) {
        guard var draft = tripDraft else { return }
        tripDraft = nil
        DriveLogger.endTrip(reason: ended.rawValue)
        draft.reroutes = rerouteCount
        UsageLogger.record(draft, ended: ended)
    }

    /// Where the trip is now, for a marked moment; nil when not guiding.
    func moment() -> ProblemReport.Moment? {
        guard isActive, let fix = rawCoordinate ?? coordinate else { return nil }
        return ProblemReport.Moment(at: Date(), stepIndex: stepIndex, stepCount: active?.plan.steps.count ?? 0, instruction: instruction,
                                    remainingMeters: remainingMeters.rounded(), remainingSeconds: remainingSeconds.rounded(),
                                    cell: ReportCell.of(lat: fix.lat, lon: fix.lon), location: .init(lat: fix.lat, lon: fix.lon))
    }

    func stop() {
        if isActive { AppEvents.shared.log(.navigation, "guidance stopped", state: hasArrived ? "arrived" : "ended early") }
        if !hasArrived { finishTrip(.endedEarly) }
        subscription = nil
        rerouteTask?.cancel(); rerouteTask = nil; provider = nil; judged = nil
        core?.stopNavigation()
        location?.stopUpdating()
        observer?.stopAndClearQueue()
        keepAwake(false)
        core = nil; location = nil; observer = nil; paused = false; rest = nil; arrivalHandled = false
        active = nil; known = [:]
        isActive = false; hasArrived = false; isRerouting = false
        currentStep = nil; thenStep = nil; tripNotes = []; tripCost = nil; coordinate = nil; course = nil; speed = nil; heading = nil; isMoving = false; blender = HeadingBlender()
        routeGeometry = []; stepIndex = 0; currentStreet = nil; turnPoint = nil
        distanceToManeuver = 0; remainingMeters = 0; remainingSeconds = 0
    }

    static func config(for mode: TravelMode) -> SwiftNavigationControllerConfig {
        let advance: UInt16 = mode == .drive ? 20 : mode == .bike ? 12 : 8
        return SwiftNavigationControllerConfig(
            waypointAdvance: .waypointWithinRange(20),
            stepAdvanceCondition: stepAdvanceDistanceToEndOfStep(distance: advance, minimumHorizontalAccuracy: 32),
            arrivalStepAdvanceCondition: stepAdvanceDistanceToEndOfStep(distance: 20, minimumHorizontalAccuracy: 32),
            routeDeviationTracking: .none,
            snappedLocationCourseFiltering: .snapToRoute)
    }

    private static func activity(_ mode: TravelMode) -> CLActivityType { mode == .drive ? .automotiveNavigation : .fitness }

    private func token(of route: FerrostarCoreFFI.Route) -> UUID? { route.steps.first?.spokenInstructions.first?.utteranceId }

    private func remember(_ adapted: AdaptedRoute) {
        guard core != nil, let token = token(of: adapted.route) else { return }
        known[token] = adapted
    }

    private func install(_ adapted: AdaptedRoute) {
        remember(adapted)
        if active != nil {
            rerouteCount += 1; AppEvents.shared.log(.navigation, "reroute", ["reroutes": Double(rerouteCount)])
            DriveLogger.event("reroute", ["route": adapted.record.flatMap { DriveLog.Value(encoding: $0) } ?? .string("unavailable"), "count": .num(rerouteCount)])
        }
        loggedStep = -1
        active = adapted
        gate.routeInstalled(at: Date(), startGap: adapted.startGap, onRoute: adapted.startsHere)
        hasReachedRoute = adapted.startsHere; catchUp = StepCatchUp(); placed = nil
        var end = 0.0
        stepEnds = adapted.plan.steps.dropLast().map { end += RouteLine.length($0.coordinates); return end }
        routeGeometry = adapted.route.geometry.map { Coordinate(lat: $0.lat, lon: $0.lng) }
        routeMeters = RouteLine.length(routeGeometry)
        travelledMeters = 0
        routeVersion += 1
    }

    private func apply(_ state: NavigationState?) {
        guard let state, core != nil else { return }
        // A reroute replaces the route inside the engine; follow it to its plan.
        if let route = core?.route, let token = token(of: route), token != active.flatMap({ self.token(of: $0.route) }), let adapted = known[token] {
            install(adapted)
        }
        // The engine snaps every fix onto the route. Clearly off it, the map shows the fix itself, and the gate may start a reroute.
        var location = state.preferredUserLocation
        offRoute = false
        if case let .navigating(_, raw, _, _, _, _, _, _, _, _, _) = state.tripState, judge(raw) { location = raw; offRoute = true }
        if let location {
            coordinate = Coordinate(lat: location.coordinates.lat, lon: location.coordinates.lng)
            course = location.courseOverGround.map { Double($0.degrees) }
            speed = location.speed?.value
            isMoving = course != nil && (speed.map { $0 >= Self.movingSpeed } ?? true)
            refreshHeading()
        }
        switch state.tripState {
        case .complete:
            hasArrived = true
            arrive()
            remainingMeters = 0; remainingSeconds = 0; distanceToManeuver = 0
            if let plan = active?.plan { stepIndex = plan.steps.count - 1; currentStep = plan.steps.last; thenStep = nil }
            currentStreet = nil; turnPoint = nil
        case .idle:
            break
        case let .navigating(_, _, _, remaining, _, progress, _, _, _, spoken, _):
            guard let plan = active?.plan else { return }
            hasReachedRoute = gate.hasReachedRoute
            if let spoken, !spoken.text.isEmpty {
                let text = SpokenText.normalize(spoken.text)
                if text != lastSpoken { spokenLog = Array((spokenLog + [(text, Date())]).suffix(3)) }
                lastSpoken = text
                if text != loggedSpoken { loggedSpoken = text; DriveLogger.event("spoken", ["text": .string(text), "muted": .bool(observer?.isMuted ?? false)]) }
            }
            hasArrived = false
            distanceToManeuver = progress.distanceToNextManeuver
            remainingMeters = progress.distanceRemaining
            travelledMeters = min(routeMeters, max(travelledMeters, routeMeters - progress.distanceRemaining))
            remainingSeconds = progress.durationRemaining
            stepIndex = min(max(0, plan.steps.count - remaining.count), plan.steps.count - 1)
            if let fix = placed {
                placed = nil
                if catchUp.shouldAdvance(ends: stepEnds, step: stepIndex, along: fix.along, off: fix.off, accuracy: fix.accuracy, turn: fix.turn) {
                    DriveLogger.event("step_catch_up", ["stepIndex": .num(stepIndex)])
                    core?.advanceToNextStep()
                }
            }
            let travelled = plan.steps[stepIndex].meters - progress.distanceToNextManeuver
            // "Head north" is for setting off; a reroute on the move shows its first turn at once.
            let heading = active?.startsHere != true && stepIndex == 0 && travelled < Self.setOffMeters && plan.steps.count > 1
            let shown = heading ? 0 : min(stepIndex + 1, plan.steps.count - 1)
            currentStep = plan.steps[shown]
            if stepIndex != loggedStep {
                loggedStep = stepIndex
                DriveLogger.event("maneuver", ["stepIndex": .num(stepIndex), "upcoming": .num(shown), "route": .num(rerouteCount),
                                               "instruction": .string(plan.steps[shown].instruction), "meters": .num(progress.distanceToNextManeuver)])
            }
            thenStep = shown + 1 < plan.steps.count ? plan.steps[shown + 1] : nil
            let street = offRoute || !hasReachedRoute ? nil : plan.street(atMeters: travelledMeters)
            if street != currentStreet { currentStreet = street }
            let turn = shown > 0 && shown < plan.steps.count - 1 ? plan.steps[shown].coordinates.first : nil
            if turn != turnPoint { turnPoint = turn }
        }
    }
}

extension NavigationController {
    /// Shows one raw fix to the reroute gate, once, and starts a reroute when it says so. True when the fix is clearly off the route.
    /// The route is measured only around where the trip has got to, so a later stretch that passes nearby does not hide a wrong turn.
    private func judge(_ raw: UserLocation) -> Bool {
        let point = Coordinate(lat: raw.coordinates.lat, lon: raw.coordinates.lng)
        let near = RouteLine.nearest(routeGeometry, to: point, fromMeters: travelledMeters - 50, toMeters: travelledMeters + 500)
        let fix = RerouteGate.Fix(coordinate: point, metersOffRoute: near?.meters ?? .infinity, routeBearing: near?.bearing,
                                  accuracy: raw.horizontalAccuracy, speed: raw.speed?.value, course: raw.courseOverGround.map { Double($0.degrees) }, time: Date())
        let off = gate.isOff(fix)
        guard raw.timestamp != judged else { return off }
        judged = raw.timestamp
        rawCoordinate = point
        DriveLogger.fix(raw)
        if rest != nil { backgroundFixes += 1 }
        if !paused, rest?.shouldRest(point, at: Date()) == true { pause() }
        placed = near.map { near in
            (near.along, near.meters, fix.accuracy, (fix.speed ?? 0) >= 1 ? fix.course.map { RerouteGate.angle($0, near.bearing) } : nil)
        }
        let reroute = gate.shouldReroute(fix) && rerouteTask == nil && !hasArrived
        if off || reroute { DriveLogger.event("off_route", ["meters": .num(fix.metersOffRoute), "accuracy": .num(fix.accuracy), "reroute": .bool(reroute)]) }
        if reroute { self.reroute(from: raw, at: point) }
        return off
    }

    /// Works out a route from the fix and hands it to the engine. A failure (no street within reach) keeps the old route and
    /// lets the gate ask again after its interval.
    private func reroute(from raw: UserLocation, at point: Coordinate) {
        guard let core, let provider else { return }
        tripDraft?.departures.append(point)
        let notice = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.reroutingNoticeDelay))
            // Arriving or ending the trip clears the task, and then there is nothing to announce.
            if !Task.isCancelled, let self, self.rerouteTask != nil { self.isRerouting = true }
        }
        // Kept only once the reroute lands: a failed one asked for no turn that could be passed up.
        var next = carryOn
        let onward = next.meters(speed: raw.speed?.value ?? 0, travelled: travelledMeters, firstTurn: active?.plan.steps.first?.meters ?? 0,
                                 reached: gate.hasReachedRoute, toDestination: point.distance(to: provider.destination.coordinate))
        rerouteTask = Task { [weak self] in
            let adapted = try? await provider.adapted(from: raw, carryOnMeters: onward)
            notice.cancel()
            guard let self, self.core === core, !Task.isCancelled, !self.hasArrived else { return }
            self.rerouteTask = nil; self.isRerouting = false
            guard let adapted, (try? core.startNavigation(route: adapted.route)) != nil else { self.gate.rerouteFailed(at: Date()); return }
            self.carryOn = next
            self.install(adapted)
            // Starting a route turns location on; a trip at rest stays off until the app is back.
            if self.paused { self.location?.stopUpdating() }
        }
    }
}
