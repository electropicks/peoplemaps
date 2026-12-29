# Learning from trips

How using the app is meant to improve its time estimates, and later its routes. This page covers what is built: the logs
reach the owner's Mac by themselves, and a tool there measures the estimates against them. **Nothing here changes an estimate
or a route yet.** Fitting numbers, a quality gate and getting them back into the app are later steps, not built and not decided.

Read with `Docs/REPORTS.md` 4.8, 4.9 and 11 (the log format, sending, the nightly pull) and `Docs/PRIVACY.md`.

## The pieces

1. **Record.** The detailed log writes one file per guided trip: the routes offered, the estimate per edge, every fix
   (`Core/DriveLog.swift`, REPORTS 11).
2. **Send.** With "Send trip logs automatically" on, finished files are sealed to the owner's key and uploaded (REPORTS 4.9).
3. **Pull.** A launchd job on the owner's Mac runs `Scripts/nightly-logs.sh` at 03:40: `npm run pull-logs`, expiry of pulled
   folders after 12 months, then steps 4 and 5.
4. **Extract.** `peoplemaps-learn ingest` reads each trip once and runs every extractor over it (`Core/TripLog.swift`,
   `Core/Extractors.swift`, `Learn/main.swift`).
5. **Report.** `peoplemaps-learn report` prints how far the estimates are off, in totals.

Each step hands the next a file, so one can be replaced without touching the others. The server never sees inside a log
and the key never leaves the Mac, which is why steps 3 to 5 run there and not on the Worker or in CI.

## Where things are kept, on the owner's Mac

| What | Where | Kept |
|---|---|---|
| Pulled trips, plain | `~/atrium/peoplemaps/logs/<hour>-<batch>/` | 12 months, then deleted by the nightly job |
| Rows the extractors made | `~/atrium/peoplemaps/learn/observations.sqlite` | Rebuilt from the trips at any time; a trip's rows go when its file goes (`ingest --prune`) |
| The last report | `~/atrium/peoplemaps/learn/report.txt` | Overwritten nightly |
| Graphs of downloaded regions | `~/atrium/peoplemaps/learn/graphs/*.bin` | Put there by hand, one per data release in use |

None of it is in the repository, Evidence or tests. Tests use a made-up drive along a bundled route.

## Extractors

An extractor turns one trip into rows. `MatchedTrip` first lays the trip on its own route: each fix is placed on the nearest
segment near the last match, and the moment an edge boundary is crossed is interpolated between the two fixes around it. An
edge counts only when it was entered and left with no gap in the fixes, so the edge a trip starts on is never counted.

| Extractor | One row is | Needs the graph |
|---|---|---|
| `drive_time` | A route followed, guided or matched from a recording: the seconds from the first edge boundary to the last against the estimate for the roads between | yes |
| `trip_eta` | A guided trip: the estimate it started with and how long it took, with `usable` false after a reroute, an errand stop, an early end or too many fixes off the route | no |
| `edge_time` | An edge driven end to end: metres, seconds taken, seconds estimated for the edge alone, seconds standing; with the graph also its road kind, limit and OSM end nodes | for the road kind |
| `junction_delay` | A junction with a control, or turned at (three or more legs): its control, the movement (left, through, right), what the time model charges there today, and the seconds lost on the approach | yes |
| `stop` | A stop of 20 s or more: where, how long, whether the trip ended there, whether it was long enough to be an errand | no |

- **Adding one:** a type that conforms to `Extractor`, listed in `Extractors.all`. **Changing one:** bump its `version`; the
  next `ingest` recomputes its rows for every trip still on disk.
- **The graph.** A trip file holds edge IDs and OSM way IDs, not road kinds or junctions. `ingest` uses the bundled graph and
  any given with `--graph`, and takes the first in which every edge ID of the trip is that OSM way. The app's `dataVersion`
  names only the OSM date, so the edges are what is checked. A trip routed on a region whose graph is not at hand still gets
  `trip_eta`, `stop` and the plain part of `edge_time`, and is read again once the graph is there.
- **Keys that outlive a data update.** Edge IDs change when the data is regenerated, so rows carry the OSM way ID and, with the
  graph, the OSM IDs of the edge's end nodes.
- **Recordings.** A `rec-*` file has no route, so `RoadMatcher` (`Core/RoadMatch.swift`) cuts it into drives at stops of
  `errandStopSeconds`, finds the most likely run of roads for each, and hands it on as a trip whose route is what was driven. Cars
  only: a recording that never reaches `minDriveSpeed` is not matched. Roads outside every graph given are left out, so a
  recording that leaves the city counts only for its part inside.
- **Standing cars.** A waiting car's fixes wander. A step back of up to 40 m along the route holds the place already reached;
  before version 2 of `edge_time` such an edge was dropped, which lost most of the edges with a wait on them.
- **What the junction number means.** A queue stands back from the line, across crosswalks and side streets that split the road
  into short edges, so the row's `excess` is the time beyond the edges' own estimates over the last `approachMeters`, never past
  the controlled junction or turn before. The report averages it, because the model charges an average: most greens cost nothing,
  so a median would hide the reds. `estimate` is today's `StressModel.transitionSeconds`, not what the app
  that made the trip charged. A car that stands a little past the corner, by GPS error, has its wait counted on the next edge.

## Criteria

What counts is in one file, `Learn/criteria.json`, the same as `Criteria()` in code (a test checks). Every stored run records
the `version` it was made under, and `ingest` recomputes a trip when the version differs, so bump `version` with any change.

| Key | Now | Meaning |
|---|---|---|
| `maxAccuracyMeters` | 50 | A less certain fix is ignored |
| `maxGapSeconds` | 30 | A longer gap between fixes breaks an edge and is not counted as standing |
| `stopSpeed` | 0.5 | Under this many m/s a fix is stopped |
| `matchLimitMeters` | 60 | Further than this from the route is off it |
| `minStopSeconds` | 20 | The shortest stop recorded |
| `errandStopSeconds` | 300 | A stop this long is an errand; its trip's whole-trip time is not used |
| `minTripSeconds` | 180 | A shorter trip's whole-trip time is not used |
| `minMatchedShare` | 0.8 | Share of fixes that must be on the route for the whole-trip time to be used |
| `minDriveSpeed` | 6 | m/s a recording's 90th percentile speed while moving must reach to be a drive |
| `approachMeters` | 150 | How far before a junction lost time is counted as waiting for it |
| `minSamples` | 20 | A report group with fewer rows shows its count only |

## Commands

```bash
swift build -c release --product peoplemaps-learn
.build/release/peoplemaps-learn ingest ~/atrium/peoplemaps/logs --prune [--graph FILE]... [--criteria Learn/criteria.json]
.build/release/peoplemaps-learn report [--json]
.build/release/peoplemaps-learn forget (--contributor ID | --trip NAME) [--logs ~/atrium/peoplemaps/logs]
Scripts/nightly-logs.sh --dry-run          # what the nightly job would pull and expire; changes nothing
Scripts/install-nightly-logs.sh [--print|--remove]
```

`--store FILE` moves the store from its default. `forget` with `--logs` also deletes the raw files, by contents, which is how
a tester's request to remove their trips is met.

## The report

Totals only: whole trips by mode (median error, and its median size), edges by mode and road kind (time taken over time
estimated), drives (time taken over time estimated), junctions by mode, control and movement (average seconds lost against the model's), and stops. It never prints a
street, a place or a time of travel, and a group under `minSamples` prints only its count. It is still the owner's own data:
with one or two senders even a total describes identifiable people, so the report file stays on the Mac like the logs.

## Not built

A learner that fits numbers, the gate a fitted set must pass, a parameter file the app reads, the routes offered at preview
in the log, a reduced trip file for other testers, and per-person preferences.
