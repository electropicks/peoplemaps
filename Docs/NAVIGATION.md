# Navigation plan

Decided 27 October 2026, after the Ferrostar spike (`Spikes/ferrostar/`).
Screens: the "navigation" rows of the design canvas
(https://claude.ai/artifact/HW5tDWwDFUmweSopZpuroE).

## Decisions

1. **Our route, always.** Guidance follows the exact geometry our router chose
   (calmer or fastest, whichever the user picked) and reroutes with our own
   `NativeRouter`. No third-party routing service.
2. **Ferrostar's engine, our screens.** We use `FerrostarCore` (step progress,
   snapping to the route, off-route detection, reroute throttling, spoken
   instruction timing). We do not use its prebuilt map views: guidance draws on
   our own `SeattleMap` and our own SwiftUI banner, chips and trip bar. Skipping
   `FerrostarMapLibreUI` also avoids its macro dependency.
3. **Ferrostar stays out of `Core`.** `Core` produces a plain-Swift
   `NavigationPlan` (steps, maneuvers, instruction text, calm notes) that is unit
   tested with `swift test`. A small adapter in `App/` turns it into Ferrostar's
   `Route`. Swapping the engine later means replacing only the adapter.
4. **Calm notes are the differentiator.** Each maneuver carries the stress facts
   at its junction from the route's breakdown ("Signalled left", "Signalled
   crossing", "Stop sign"), shown as the chip near the turn. Facts only, never
   "safe".
5. **Location, minimal.** "When in use" permission, requested only when the user
   taps Start, with a plain usage string. Guidance keeps the screen awake, and goes on
   by voice when the phone is locked or another app is in front (see "In the background"). The app works fully
   without the permission: browsing and comparing never ask.
6. **Units follow the device locale** (feet/miles in the US) in both the
   banner and the voice.
7. **Rerouting, ours and eager.** A new route takes a fraction of a second on the phone, so being told to turn back
   to a route already left costs far more than replacing one that was fine. The engine's own off-route check is off
   (`routeDeviationTracking: .none`). `NavigationController` shows every raw fix to `RerouteGate`
   (`Core/RerouteGate.swift`), measured against the stretch of route around where the trip has got to (50 m behind to
   500 m ahead, so a later stretch passing nearby cannot hide a wrong turn), and works the new route out itself.
   - *Off the line:* more than 30 m driving, 25 m cycling or walking, plus the fix's own accuracy radius, for two
     fixes in a row. Three times that on a fix of 25 m accuracy or better needs only one (back from the background).
   - *A turn the route did not take:* driving or cycling at 3 m/s or more, over 10 m plus accuracy from the line, and
     travelling more than 60 degrees off the way the route runs there, for two fixes. This catches a missed turn about
     two seconds past the corner.
   - *Not on the route yet* (its first coordinate is a snapped node, up to 400 m off): heading for it is not leaving
     it. It is replaced once the user is moving and the distance has grown for three fixes, or 40 m have been covered
     without getting closer, or the fix is farther out than the route's start ever was.
   - A fix with accuracy worse than 50 m says nothing. At least 5 s pass between a route being installed and the next
     reroute (12 s before the route has been reached). A reroute that finds no route keeps the old one and asks again
     after the same wait.
   - *Carrying on, not turning back:* a reroute from a fix moving at 3 m/s or more passes its course to the router
     (`RouteRequest.heading`, driving and cycling). The route then begins with the edge being travelled, in that
     direction (`NativeRouter.leadEdge`: nearest edge within 30 m running within 45 degrees of the course), so it never
     starts from a node behind the user or with a U-turn. From a standstill it starts at the nearest node as before.
   - *Time to act on it:* a reroute on the move carries straight on before its first turn (`Core/CarryOn.swift`,
     `RouteRequest.carryOnMeters`): 8 s at the current speed, at least 80 m, doubled for every first turn passed up in a
     row (at most 1.5 km, and never more than a quarter of the way left). Without it, someone staying on their street was
     asked to turn at each next corner, about 70 m ahead. It stops early where the street ends or bends into a turn, and
     never carries on up a highway ramp. Replayed over 14 recorded city drives that did not follow the route, reroutes
     with a first turn under 100 m away went from 19 to 1, and all reroutes from 47 to 39.
   - A reroute keeps the destination, mode, extra-time budget and calmer/fastest choice. The map replaces the line in
     place when it lands; the "Rerouting" card shows only when one takes longer than 0.6 s. While a fix is clearly off
     the line the marker shows the fix itself, not a point snapped to the route. The dashed leader runs from the
     device's own fix to the route's first coordinate while they are more than 25 m apart and the gate has not seen
     the user on the route ("on the route" means a fix with accuracy of 25 m or better within 25 m of the line).
   - Why: on a 2 December 2026 drive the first route was asked for from a 160 m fix and began 67 m from the car; the
     earlier gate (50 m plus accuracy plus a second of travel, three fixes, and for a route not yet reached twice the
     gap in travel) took 60 s to replace it.
   A reroute on the move starts at the car, not at the beginning of its block, so spoken distances count from there. A route whose road already ends at the destination ends there. A failed reroute, or leaving a route well before its first turn, does not lengthen the carry-on distance.
   The engine moves to the next step only on a sharp fix near a step's end. `StepCatchUp` moves it on when two fixes in a row are on the route more than 30 m past that end.
8. **Testing:** Debug builds can replay a route with Ferrostar's simulated
   location provider (`--simulate-route`), which the UI tests use. Real-road
   feel needs the user's iPhone.

## In the background

Added 28 December 2026. Until then guidance stopped when the app left the screen; on a logged drive of 1 December that was
about nine tenths of the trip.

- **What goes on:** location, the steps, reroutes and the voice. When-In-Use permission is enough, because the updates start in
  the foreground; iOS shows its blue location indicator. `UIBackgroundModes` has `location` for the fixes and `audio` for speech.
- **Our own location source** (`GuidanceLocation`): Ferrostar's leaves iOS free to pause updates while the car stands still, and in
  the background they would not come back.
- **It rests by itself.** A trip left running in a parked car would use the battery and location all day. After 30 minutes within
  100 m of one place in the background, following and voice stop until the app is opened (`BackgroundRest`). Arrival stops it at once, as before.
- **The compass stays off** in the background; it only turns the marker and the map.

## Camera and heading while guiding

Added 1 November 2026, after a drive where a north-up map and a plain dot gave no
sense of direction.

- **The puck shows its heading** as an arrow once the course is known, and as a plain dot
  before that (`DESIGN.md` 4.7). The first version used a wedge: a translucent wedge behind the blue dot pointed
  along the course Ferrostar snapped to the route, smoothed halfway towards each
  new fix along the shorter arc (changes under 2° are ignored). It fades out below
  1 m/s or when the course is unknown; an unknown speed with a known course (the
  simulated provider) counts as moving.
- **Three states on one button** (`GuidanceCamera` in `App/SeattleMap.swift`, button
  `guidance-camera`). A tap cycles travel direction, compass direction, whole route, and
  round again. *Travel direction* (`followCourseUp`, the default) turns the map to the
  heading below and puts the puck a third of the way up the free map area, zoomed.
  *Compass direction* (`followCompass`) turns the map to the phone's compass
  (`CLHeading.trueHeading`) at the same zoom and puck position, whatever the speed.
  *Whole route* (`overview`) fits the route, north-up. `free` begins when the user pans,
  pinches or double-taps: following stops and the map stays where they left it. A tap on
  the button, or on the "Re-centre" pill (`guidance-recenter`), returns to the state before
  the pan. North-up following no longer exists. Camera turns animate with `Motion.camera`:
  a cut under Reduce Motion and `--ui-testing`.
- **Heading when stopped.** GPS course says nothing at a light or before the first metre,
  so the marker's point and the travel-direction camera use `HeadingBlender`
  (`Core/HeadingBlender.swift`): the compass when speed is under 2 m/s (hand-over back
  below 1.5, so it does not flicker at the edge) or the course is invalid, the course
  above that. A change of source fades over 0.6 s along the shorter arc, then the usual
  halfway smoothing applies (changes under 2 degrees are ignored). With no compass the
  course is used only while moving; with neither the last heading stays. Walking and
  cycling are mostly under 2 m/s, so they follow the compass. Driving is different
  (`holdsCourse`): a phone in a car lies any way round, so its compass says nothing
  about the car, and a logged trip showed the map swinging at every light. Once a
  drive has had a course, a stop keeps the last one; the compass is used only before
  the first movement. `NavigationController`
  holds the blended `heading`; `ExploreView` feeds it from the existing heading flow
  (`LocationPermission.compass`), which asks for a 2 degree filter while guiding and 8
  otherwise. Not verified on a real device yet: the compass calibration prompt and
  magnetic interference in a car.
- **Where am I, where is the turn.** The map's own street names turn and crowd with it, so guidance
  also says the one that matters in a fixed place. A glass pill above the trip bar names the street being travelled
  (`NavigationPlan.street(atMeters:)`, from the route's own edges; hidden on an unnamed
  stretch, off the route, before reaching it and while rerouting). The point of the
  upcoming maneuver is a white dot ringed in the route's colour on the line (`turn`
  layer in `SeattleMap`), absent before setting off and when only the arrival is left.
- **Controls.** Mute and the report flag are one glass capsule; the camera button stands
  alone in a bottom corner (`DESIGN.md` 4.7).

## Handing a route to another app

Added 18 November 2026, after testing whether Google Maps, Apple Maps and the open-source apps can carry a calmer route
(write-up: https://claude.ai/artifact/UqViVa4BHpqDpdGVEf7JBd). Our own guidance stays; this is a second way to start.

- **The menu.** A button beside Start (`HandoffMenu` in `App/RoutePreview.swift`, `handoff-menu`) offers Google Maps,
  Apple Maps and Share as GPX for the route the preview has chosen. Each app item says what the app keeps.
- **Stops, not a line.** Google Maps and Apple Maps take stops and route between them themselves. `RouteHandoff`
  (`Core/RouteHandoff.swift`) places them on our line, 4 for drives and 9 otherwise, each splitting the longest gap left
  between the ends and the stops so far: at the middle of a street where the calmer route leaves our fastest route when one
  lies in that gap, else at the gap's middle. Gaps of 500 m or less are left alone. Stops only on the streets that differ
  were not enough: Apple Maps then swapped a stretch both of our routes share for its own. In tests on the web this kept our
  calmer drives in both apps and about 80% of the calmer bike streets in Google Maps. The fastest route, or a trip with no
  calmer route, goes with no stops. Every stop shows in the other app as an errand with a nearby address.
- **Apple Maps, drive only.** Apple Maps gives no walking or cycling directions with any stop, so those get the
  destination only, and the menu says it picks its own route.
- **Links.** Google: the universal link `https://www.google.com/maps/dir/?api=1` (`comgooglemaps://` drops waypoints).
  Apple: unified Maps URLs, `https://maps.apple.com/directions` with repeated `waypoint`. The start is left out when it is
  the current location, so the other app starts from its own fix.
- **GPX.** `Route.gpx(name:mode:)` writes the whole line as a GPX 1.1 track. OsmAnd follows it with Navigate by track;
  bike apps build cues from it.
- **Nothing comes back.** We never ask Apple or Google for their route, ETA or stop names (no `MKDirections`), so no Apple
  Maps data reaches the app (`Docs/SEARCH.md`). Fidelity is checked by testing, not at runtime.

## Stages

Each stage builds, passes `Scripts/verify.sh`, and is reviewed before the next.

1. **Core plan.** `NavigationPlan` from a `Route`: depart; a step at each
   decision (name change with a turn above 35°, ramps, forks, U-turns); arrive.
   Plus instruction text ("Turn left onto 1st Ave N", "Cross at the signal"),
   distances, and per-maneuver calm notes. `Route` records which junction
   factors happened at each edge so notes come from real data. Unit tests cover
   short edges, unnamed paths, merged steps and walking crossings.
2. **Engine wiring.** Add `FerrostarCore` (exact pin) to the Xcode project via
   `Scripts/generate_project.py`; the adapter `NavigationPlan` → Ferrostar
   `Route`; `CustomRouteProvider` backed by `NativeRouter`; a simulated run in the
   app on our map.
3. **Screens.** Start button on the preview, guidance banner, calm chip, trip
   bar, rerouting state, arrival summary, landscape, all per the canvas.
4. **Voice and permission.** Spoken instructions, the location permission flow,
   the screen kept awake, and end/arrival handling.
5. **On a real phone.** The user tests drives, rides and walks; we tune the
   thresholds and the wording.
