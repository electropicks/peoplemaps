#!/usr/bin/env python3
"""Deterministic, deliberately conservative OSM + elevation to routing-graph compiler. No network."""
import argparse, array, collections, gzip, hashlib, json, math, os, pathlib, struct
import build_search, build_tiles

ROOT = pathlib.Path(__file__).resolve().parents[1]
# PEOPLEMAPS_BBOX="S,W,N,E", PEOPLEMAPS_DATA and PEOPLEMAPS_OUT redirect an import (coverage spikes) without touching the shipped data.
# PEOPLEMAPS_COVERAGE names a polygon from Scripts/region_polygon.py: the import keeps what is inside it, and BBOX is its bounding box unless set.
OUT = pathlib.Path(os.environ.get('PEOPLEMAPS_OUT', ROOT / 'Core/Resources'))
DATA = pathlib.Path(os.environ.get('PEOPLEMAPS_DATA', ROOT / 'Data'))
def shown(path):
    # A fetched region's files are named alone, so provenance doesn't depend on where the checkout is or how the import was started.
    return str(path.relative_to(ROOT)) if path.is_relative_to(ROOT) and not path.is_relative_to(ROOT / 'Data/region') else path.name
REPORT = DATA  # provenance.json; --out redirects it with the outputs
COVERAGE_PATH = pathlib.Path(os.environ['PEOPLEMAPS_COVERAGE']) if os.environ.get('PEOPLEMAPS_COVERAGE') else None
COVERAGE = json.loads(COVERAGE_PATH.read_text()) if COVERAGE_PATH else None  # a polygon region with no readable file fails here, never falls back to the box
BBOX = [float(x) for x in os.environ['PEOPLEMAPS_BBOX'].split(',')] if os.environ.get('PEOPLEMAPS_BBOX') else COVERAGE['bbox'] if COVERAGE else [47.615, -122.390, 47.678, -122.300]  # S,W,N,E
WATER_MARGIN = 0.1  # degrees: water is drawn this far past BBOX, so it doesn't stop in a straight line at the routing edge
MODES = ['drive', 'bike', 'walk']
ROAD = {'motorway','motorway_link','trunk','trunk_link','primary','primary_link',
        'secondary','secondary_link','tertiary','tertiary_link','residential',
        'unclassified','living_street','service'}
HIGHWAY = {'motorway','motorway_link','trunk','trunk_link'}
FOOT_ONLY = {'footway','path','pedestrian','steps','track'}
YES = {'yes','designated','permissive','official'}
DENY = {'no','private','customers','delivery','destination','agricultural','forestry','permit','use_sidepath'}
STRUCTURE = {'yes','viaduct','movable','cantilever','trestle'}
NOT_A_SIGNAL = {'emergency','blinker','ramp_meter','level_crossing'}

def ring_rows(rings, step=0.01):
    """Polygon edges bucketed by latitude row, so a point test looks at the few edges level with it."""
    rows = collections.defaultdict(list)
    for ring in rings:
        for (x1, y1), (x2, y2) in zip(ring, ring[1:]):
            for r in range(int(min(y1, y2) / step), int(max(y1, y2) / step) + 1): rows[r].append((x1, y1, x2, y2))
    return rows, step

COVERAGE_ROWS = ring_rows(COVERAGE['rings']) if COVERAGE else None

def in_rows(lat, lon, rows, step):
    hit = False
    for x1, y1, x2, y2 in rows.get(int(lat / step), ()):
        if (y1 > lat) != (y2 > lat) and lon < x1 + (lat - y1) * (x2 - x1) / (y2 - y1): hit = not hit
    return hit

def inside(n):
    if not (BBOX[0] <= n['lat'] <= BBOX[2] and BBOX[1] <= n['lon'] <= BBOX[3]): return False
    return COVERAGE_ROWS is None or in_rows(n['lat'], n['lon'], *COVERAGE_ROWS)

# Seattle posts 20 mph on residential streets and 25 on arterials, which the app's class defaults already assume. Outside the city
# the posted values differ (Docs/STRESS_MODEL.md, Speed estimates), so a road without a usable `maxspeed` there gets an estimate per class.
# It is stored per segment, never shown as a posted limit, and absent inside the city so Seattle's times stay as they were.
SEATTLE_CITY = json.loads((ROOT / 'Data/seattle-city.json').read_text())  # OSM relation 237385, from Scripts/region_polygon.py with no buffer
SEATTLE_ROWS = ring_rows(SEATTLE_CITY['rings'])
ESTIMATED_MPH = {'residential': 25, 'unclassified': 25, 'tertiary': 30, 'secondary': 35, 'primary': 35, 'trunk': 55}
ROUGH = {'gravel', 'fine_gravel', 'unpaved', 'dirt', 'ground', 'cobblestone', 'sett', 'sand'}

def estimated_mph(t, lat, lon):
    """Estimated free-flow mph for an untagged road outside Seattle, else None. A rough unclassified road is 15."""
    if speed_mph(t.get('maxspeed')) > 0 or in_rows(lat, lon, *SEATTLE_ROWS): return None
    h = t.get('highway')
    if h == 'unclassified' and t.get('surface') in ROUGH: return 15
    return ESTIMATED_MPH.get(h)

def access(tags, mode):
    keys = {'drive': ['motorcar','motor_vehicle','vehicle','access'],
            'bike': ['bicycle','vehicle','access'], 'walk': ['foot','access']}[mode]
    if any(k + ':conditional' in tags for k in keys) or (mode != 'walk' and 'oneway:conditional' in tags):
        return False  # no temporal evaluator in this POC
    value = next((tags[k] for k in keys if k in tags), None)
    if value is not None and value not in YES:
        return False
    h = tags.get('highway','')
    if mode == 'drive':
        if tags.get('hov') == 'designated': return False  # the whole way is HOV-only; lane-level hov:lanes stays routable
        return h in ROAD and tags.get('service') not in {'driveway','parking_aisle','emergency_access'}
    if h in HIGHWAY:
        return False
    if mode == 'bike':
        return h in (ROAD | {'cycleway'}) or (h in {'path','footway','pedestrian'} and tags.get('bicycle') in YES)
    if h == 'cycleway':  # cycleways are walkable only where feet are explicitly allowed or separated
        return tags.get('foot') in YES or tags.get('segregated') == 'yes'
    if h in ROAD and sidewalk(tags) == 'separate' and tags.get('foot') not in YES:
        return False  # walk on the mapped sidewalks and crossings, not the road's centreline
    return h in (ROAD | FOOT_ONLY)

def directions(tags, mode):
    if mode == 'walk':
        return [1,-1]
    one = tags.get('oneway', 'yes' if tags.get('junction') == 'roundabout' or tags.get('highway') == 'motorway' else 'no')
    if mode == 'bike':
        one = tags.get('oneway:bicycle',one)
        if any(tags.get(k,'').startswith('opposite') for k in ['cycleway','cycleway:left','cycleway:right']):
            one = 'no'
    if one in {'yes','1','true'}: return [1]
    if one == '-1': return [-1]
    if one in {'no','0','false'}: return [1,-1]
    return []  # reversible/alternating/unknown not modeled

def distance(a,b):
    x = math.radians(b['lon']-a['lon']) * math.cos(math.radians((a['lat']+b['lat'])/2))
    y = math.radians(b['lat']-a['lat'])
    return math.hypot(x,y)*6371000

def facility(t, direction):
    if t.get('highway') == 'cycleway': return 'cycleway'
    if t.get('highway') in {'path','footway','pedestrian'}: return 'sharedPath'
    # US right-hand traffic. Only claim a track/lane for its direction.
    keys = ['cycleway:both','cycleway', 'cycleway:right' if direction == 1 else 'cycleway:left']
    values = [t.get(k) for k in keys]
    if 'track' in values: return 'track'
    if 'lane' in values: return 'lane'
    return 'none'

def sidewalk(t):
    """Sidewalk status of a road: separate (mapped as its own footway), yes, no, or None when unknown."""
    sides = [t.get('sidewalk:left'), t.get('sidewalk:right')]
    if 'separate' in (t.get('sidewalk'), t.get('sidewalk:both'), *sides): return 'separate'
    if t.get('sidewalk') in {'both','left','right','yes'} or t.get('sidewalk:both') == 'yes' or 'yes' in sides: return 'yes'
    if t.get('sidewalk') in {'no','none'} or t.get('sidewalk:both') == 'no' or sides == ['no','no']: return 'no'
    return None

PARKED = {'lane','yes','parallel','diagonal','perpendicular','street_side','on_street','half_on_kerb'}
def parked_both_sides(t):
    if t.get('parking:both') in PARKED or t.get('parking:lane:both') in PARKED: return True
    if t.get('parking:left') in PARKED and t.get('parking:right') in PARKED: return True
    if t.get('parking:both') == 'no' or t.get('parking:lane:both') in {'no','no_parking','no_stopping'}: return False
    return None

def lanes(t):
    try: return int(t.get('lanes','').split(';')[0])
    except ValueError: return None

def left_turn_lane(t, direction):
    """Whether this approach has a lane marked for left turns; None when turn lanes aren't mapped."""
    v = t.get('turn:lanes:forward' if direction == 1 else 'turn:lanes:backward') or t.get('turn:lanes')
    if v is None: return None
    return any('left' in lane.split(';') for lane in v.split('|'))

def road_class(t, estimate=None):
    """busy, arterial or local for a drivable road; None for service roads and paths. `estimate` is the estimated mph of an untagged road."""
    h = t.get('highway','')
    if h not in ROAD or h in {'service','living_street'}: return None
    if h in {'residential','unclassified'}: return 'local'
    return 'busy' if (lanes(t) or 2) >= 4 or (speed_mph(t.get('maxspeed')) or estimate or 0) >= 35 else 'arterial'

RANK = {None: 0, 'local': 1, 'arterial': 2, 'busy': 3}

def beside_roads(sidewalk_segments, road_segments, reach=25):
    """For each sidewalk polyline, the class of the nearest road within `reach` metres of its midpoint."""
    cell = 0.0005; grid = collections.defaultdict(list)
    for cls, pts in road_segments:
        for a, b in zip(pts, pts[1:]):
            for gx in range(int(min(a['lon'],b['lon'])/cell)-1, int(max(a['lon'],b['lon'])/cell)+2):
                for gy in range(int(min(a['lat'],b['lat'])/cell)-1, int(max(a['lat'],b['lat'])/cell)+2):
                    grid[(gx,gy)].append((cls,a,b))
    def gap(p, a, b):
        k = math.cos(math.radians(p['lat'])) * 111320; m = 110540
        ax, ay, bx, by = (a['lon']-p['lon'])*k, (a['lat']-p['lat'])*m, (b['lon']-p['lon'])*k, (b['lat']-p['lat'])*m
        dx, dy = bx-ax, by-ay; t = max(0, min(1, -(ax*dx+ay*dy)/((dx*dx+dy*dy) or 1)))
        return math.hypot(ax+t*dx, ay+t*dy)
    result = []
    for pts in sidewalk_segments:
        half = sum(distance(a,b) for a,b in zip(pts,pts[1:]))/2; run = 0; mid = pts[0]
        for a, b in zip(pts, pts[1:]):
            d = distance(a,b)
            if run + d >= half:
                f = (half-run)/(d or 1); mid = {'lat': a['lat']+(b['lat']-a['lat'])*f, 'lon': a['lon']+(b['lon']-a['lon'])*f}; break
            run += d
        best = min(((gap(mid,a,b), cls) for cls,a,b in grid.get((int(mid['lon']/cell), int(mid['lat']/cell)), [])), default=(math.inf, None), key=lambda x: x[0])
        result.append(best[1] if best[0] <= reach else None)
    return result

def crossing_control(tags):
    """signal, marked or unmarked for a crossing way or node; None when the tags don't say."""
    c, signals, markings = tags.get('crossing'), tags.get('crossing:signals'), tags.get('crossing:markings')
    if c == 'traffic_signals' or signals == 'yes': return 'signal'
    if c in {'marked','zebra','uncontrolled'} or (markings and markings != 'no'): return 'marked'
    if c == 'unmarked' or markings == 'no': return 'unmarked'
    return None

def load_dem(path):
    """Bilinear sampler over the bundled USGS 3DEP GeoTIFF (tiled, uncompressed float32, WGS84)."""
    b = gzip.decompress(path.read_bytes())
    off = struct.unpack('<I', b[4:8])[0]; count = struct.unpack('<H', b[off:off+2])[0]; tags = {}
    for i in range(count):
        tag, typ, cnt, val = struct.unpack('<HHII', b[off+2+12*i:off+14+12*i])
        size = {3:2, 4:4, 12:8}.get(typ, 1)
        if cnt*size <= 4: tags[tag] = [val & 0xffff if typ == 3 else val]
        else: tags[tag] = list(struct.unpack('<' + {3:'H',4:'I',12:'d'}.get(typ,'B')*cnt, b[val:val+cnt*size]))
    if tags[259][0] != 1 or tags[258][0] != 32 or tags.get(339, [1])[0] != 3: raise ValueError('expected uncompressed float32 DEM')
    w, h, tw, th = tags[256][0], tags[257][0], tags[322][0], tags[323][0]
    grid = array.array('f', bytes(4*w*h)); across = (w+tw-1)//tw
    for k, (o, c) in enumerate(zip(tags[324], tags[325])):
        if c == 0: continue  # sparse block (water): no data, stays 0. Assigning its empty slice would shrink the array and shear every block after it.
        tile = array.array('f', b[o:o+c]); ty, tx = divmod(k, across)
        for r in range(th):
            y = ty*th + r
            if y >= h: break
            x0 = tx*tw; n = min(tw, w-x0)
            grid[y*w+x0:y*w+x0+n] = tile[r*tw:r*tw+n]
    assert len(grid) == w*h, 'DEM grid changed size while reading blocks'
    sx, sy = tags[33550][:2]; lon0, lat0 = tags[33922][3:5]
    def z(lat, lon):
        fx = (lon-lon0)/sx - 0.5; fy = (lat0-lat)/sy - 0.5
        x = min(max(int(fx), 0), w-2); y = min(max(int(fy), 0), h-2); ax = fx-x; ay = fy-y
        g = lambda i, j: grid[j*w+i]
        return (g(x,y)*(1-ax) + g(x+1,y)*ax)*(1-ay) + (g(x,y+1)*(1-ax) + g(x+1,y+1)*ax)*ay
    return z, hashlib.sha256(b).hexdigest()

def structure_elevations(ways, allnodes, z):
    """Bridges and tunnels: the DEM is the ground or water below, so interpolate along the structure
    between its ends on the ground. Returns {osm node id: metres} for nodes that are only on structures."""
    structural = [w for w in ways if w['tags'].get('bridge') in STRUCTURE or w['tags'].get('tunnel') == 'yes']
    on_ground = {n for w in ways if w not in structural for n in w['nodes']}
    known = {n: z(allnodes[n]['lat'], allnodes[n]['lon']) for w in structural for n in (w['nodes'][0], w['nodes'][-1]) if n in on_ground and n in allnodes}
    result = {}
    for _ in range(8):  # chains of structure ways resolve from their grounded ends inward
        progress = False
        for w in structural:
            ns = [n for n in w['nodes'] if n in allnodes]
            ends = [n for n in (ns[0], ns[-1]) if n in known or n in result]
            if not ends: continue
            za = known.get(ns[0], result.get(ns[0])); zb = known.get(ns[-1], result.get(ns[-1]))
            za = zb if za is None else za; zb = za if zb is None else zb
            total = sum(distance(allnodes[a], allnodes[b]) for a, b in zip(ns, ns[1:])) or 1; run = 0
            for i, n in enumerate(ns):
                if i: run += distance(allnodes[ns[i-1]], allnodes[n])
                if n in on_ground or n in result: continue
                result[n] = za + (zb-za)*run/total; progress = True
        if not progress: break
    return result

def profile(points, elevation_at, step=10):
    """Elevations sampled every `step` metres along a polyline, lightly smoothed, with cumulative distance."""
    samples = [(0.0, elevation_at(points[0]))]; run = 0.0
    for a, b in zip(points, points[1:]):
        d = distance(a, b); k = max(1, int(d // step))
        for i in range(1, k+1):
            f = i/k; p = {'lat': a['lat']+(b['lat']-a['lat'])*f, 'lon': a['lon']+(b['lon']-a['lon'])*f}
            samples.append((run + d*f, elevation_at(p)))
        run += d
    zs = [s[1] for s in samples]
    smooth = [zs[0]] + [(zs[i-1]+zs[i]+zs[i+1])/3 for i in range(1, len(zs)-1)] + [zs[-1]] if len(zs) > 2 else zs
    return [(s[0], v) for s, v in zip(samples, smooth)]

# Seattle's steepest streets are about 25%. A steeper DEM reading on a road is the retaining wall,
# freeway cut or overpass beside it, not the road, so it is clipped (climb) or left unknown (grade).
MAX_ROAD_GRADE = 0.30

def climb(prof, max_grade=MAX_ROAD_GRADE):
    return sum(min(max(0.0, b[1]-a[1]), max_grade*(b[0]-a[0])) for a, b in zip(prof, prof[1:]))

def approach_grade(prof, span=30):
    """Percent grade over the last `span` metres arriving at the end of the profile; uphill is positive.
    None when the reading is implausible for a road."""
    end_d, end_z = prof[-1]
    start = next((p for p in reversed(prof) if end_d - p[0] >= span), prof[0])
    d = end_d - start[0]
    grade = 0.0 if d < 5 else (end_z - start[1]) / d * 100
    return None if abs(grade) > MAX_ROAD_GRADE*100 else round(grade, 1)

def clip_ring(coords, box=None):
    # Sutherland-Hodgman against the extract rectangle (S,W,N,E; BBOX unless given), preserving OSM geometry.
    S, W, N, E = box or BBOX
    pts = coords[:-1] if coords and coords[0] == coords[-1] else coords[:]
    for axis, limit, greater in [(0,W,True),(0,E,False),(1,S,True),(1,N,False)]:
        prevpts, pts = pts, []
        if not prevpts: break
        a = prevpts[-1]
        for b in prevpts:
            ia = a[axis] >= limit if greater else a[axis] <= limit
            ib = b[axis] >= limit if greater else b[axis] <= limit
            if ia != ib:
                f = (limit-a[axis])/(b[axis]-a[axis])
                pts.append([round(a[j]+f*(b[j]-a[j]),7) for j in [0,1]])
            if ib: pts.append(b)
            a = b
    return pts+[pts[0]] if len(pts)>2 else []

def stitch(parts):
    rings=[]
    while parts:
        ring=parts.pop()
        while ring[0]!=ring[-1]:
            found=False
            for i,p in enumerate(parts):
                if p[0]==ring[-1]: ring+=p[1:]
                elif p[-1]==ring[-1]: ring+=list(reversed(p[:-1]))
                else: continue
                parts.pop(i);found=True;break
            if not found: break
        if ring[0]==ring[-1]: rings.append(ring)
    return rings

def point_in_ring(p, ring):
    hit=False
    for a,b in zip(ring,ring[1:]):
        if (a[1]>p[1]) != (b[1]>p[1]) and p[0] < (b[0]-a[0])*(p[1]-a[1])/(b[1]-a[1])+a[0]: hit=not hit
    return hit

def node_blocks(nt, mode, bridge_node=False):
    """Whether a tagged OSM node (barrier, access) blocks a mode under this compiler's policy.
    `bridge_node`: the node is on a bridge or a primary-or-bigger road. A lift gate there is a movable bridge's traffic gate
    (Montlake, 1st Ave S), open between openings; elsewhere a lift gate is a real barrier."""
    own = {'drive': ['motorcar','motor_vehicle'], 'bike': ['bicycle'], 'walk': ['foot']}[mode]
    if any(nt.get(k) in DENY for k in own): return True
    allowed = any(nt.get(k) in YES for k in own)
    if nt.get('access') in DENY and not allowed: return True
    barrier = nt.get('barrier')
    if barrier == 'lift_gate' and (nt.get('access') in YES or bridge_node): return False
    if not barrier or barrier in {'no','entrance','cattle_grid'} or allowed: return False
    if mode == 'drive': return True
    if mode == 'bike': return barrier not in {'bollard','cycle_barrier','kerb'}
    return barrier in {'wall','fence','hedge','retaining_wall'}

def control(nt, way_direction):
    """Traffic control a directed approach meets at this node: signal, stop, allstop, yield or None.
    `way_direction` is +1/-1 relative to the OSM way, matched against the node's direction tag."""
    kind = nt.get('highway')
    if kind == 'traffic_signals' and nt.get('traffic_signals') in NOT_A_SIGNAL: return None
    if kind not in {'traffic_signals','stop','give_way'}: return None
    d = nt.get('direction') or nt.get('traffic_signals:direction')
    if d in {'forward','backward'} and (d == 'forward') != (way_direction == 1): return None
    if kind == 'traffic_signals': return 'signal'
    if kind == 'give_way': return 'yield'
    return 'allstop' if nt.get('stop') == 'all' else 'stop'

def read_snapshot(basename):
    raw = DATA/'raw'/f'{basename}.json'
    archive = DATA/f'{basename}.json.gz'
    data = raw.read_bytes() if raw.exists() else gzip.decompress(archive.read_bytes())
    p = json.loads(data)
    if p.get('remark'): raise ValueError(p['remark'])
    if raw.exists(): archive.write_bytes(gzip.compress(data,mtime=0))  # archive a fresh download
    source = {'file':shown(archive),'sha256':hashlib.sha256(data).hexdigest(),
              'osmBaseTimestamp':p['osm3s']['timestamp_osm_base']}
    # A snapshot made by pbf_to_snapshot.py names the Geofabrik extract it came from.
    for key,name in [('source_url','sourceUrl'),('source_file','sourceFile'),('source_sha256','sourceSha256')]:
        if key in p['osm3s']: source[name]=p['osm3s'][key]
    return p, source

def read_sources():
    elements = {}; sources = []
    for basename in ['seattle-osm','seattle-parks']:
        p, source = read_snapshot(basename); sources.append(source)
        for e in p['elements']: elements[(e['type'],e['id'])] = e
    return elements, sources

def compile_restrictions(relations, ways):
    """Turn restrictions as node restrictions (via node, from way, to way, kind). Never removes a way.
    Counted by class in the report: a restriction with a single via node is kept as is; one with via ways keeps only a ban
    of the final transition from the last via way into the to way (node restrictions carry no history, so this may forbid a
    legal turn but never allows a banned one); the rest can't be represented and are ignored."""
    restrictions = []; counts = collections.Counter()
    for r in relations:
        t = r.get('tags', {})
        if t.get('type') != 'restriction': continue
        m = r['members']; via = [x for x in m if x['role'] == 'via']; fr = [x['ref'] for x in m if x['role'] == 'from']; to = [x['ref'] for x in m if x['role'] == 'to']
        for mode, keys, exception in [('drive', ['restriction:motorcar','restriction:motor_vehicle','restriction'], 'motorcar'), ('bike', ['restriction:bicycle','restriction'], 'bicycle')]:
            if exception in t.get('except', '').split(';') or (mode == 'drive' and 'motor_vehicle' in t.get('except', '').split(';')): continue
            val = next((t[k] for k in keys if k in t), None)
            conditional = any(k + ':conditional' in t for k in keys)
            if not val and not conditional: continue
            if conditional: counts['conditionalIgnored'] += 1; continue
            known = val.startswith('no_') or val.startswith('only_')
            via_ways = [x['ref'] for x in via if x['type'] == 'way']
            if via and len(via_ways) == len(via) and len(fr) == 1 and len(to) == 1 and known:
                if val.startswith('only_'): counts['viaWayOnlyIgnored'] += 1
                elif val == 'no_u_turn': counts['viaWayNoUTurnIgnored'] += 1
                else:
                    last = via_ways[-1]; before = via_ways[-2] if len(via_ways) > 1 else fr[0]
                    vw, tw, bw = ways.get(last), ways.get(to[0]), ways.get(before)
                    if not vw or not tw: counts['malformedIgnored'] += 1; continue
                    ends = {vw['nodes'][0], vw['nodes'][-1]} & set(tw['nodes'])
                    if bw and ends - set(bw['nodes']): ends -= set(bw['nodes'])
                    if not ends: counts['malformedIgnored'] += 1; continue
                    for n in sorted(ends): restrictions.append({'viaOSM': n, 'fromWay': last, 'toWay': to[0], 'kind': val, 'mode': mode, 'osmID': r['id']})
                    counts['viaWayFinalTransitionBanned'] += 1
            elif len(via) == 1 and via[0]['type'] == 'node' and len(fr) == 1 and len(to) == 1 and known:
                restrictions.append({'viaOSM': via[0]['ref'], 'fromWay': fr[0], 'toWay': to[0], 'kind': val, 'mode': mode, 'osmID': r['id']})
                counts['viaNode'] += 1
            else: counts['malformedIgnored'] += 1
    return restrictions, counts

# Binary graph, schema v3 (little-endian, every section padded to 8 bytes). Read by Core/GraphBinary.swift.
#   header 64 B: magic 'PMGB', u32 version, 4 x f64 bounds (S,W,N,E), u32 counts: strings, nodes, segments, points, json bytes
#   strings:  u32 offsets[count+1] then UTF-8 bytes; names, highway kinds, surfaces etc. are indices into it (NIL = none)
#   nodes:    i64 osm[n], f64 lat[n], f64 lon[n], f64 z[n], u8 flags[n] (1 signal, 2 pedestrianSignal)
#   points:   i32 lon,lat pairs in 1e-6 degrees (the JSON rounded to 6 decimals, so this is lossless)
#   segments: 120 B records, SEGMENT (flags: 1-2 parked both sides, 4 movable bridge, 8 crossing, 16 toll; the last byte is the
#             estimated mph of an untagged road outside Seattle, 0 for none) then two DIRECTION (forward, reverse); a direction with modes == 0 is absent
#   json:     {"restrictions": [...], "places": [...]} (small)
NIL = 0xFFFFFFFF
SEGMENT = struct.Struct('<q3d10I2iIBBBB')
DIRECTION = struct.Struct('<dIBBBx')
MODE_BITS = {'drive': 1, 'bike': 2, 'walk': 4}
CONTROL_CODES = {None: 0, 'signal': 1, 'stop': 2, 'allstop': 3, 'yield': 4}
ROAD_CODES = {None: 0, 'local': 1, 'arterial': 2, 'busy': 3}

def freeway_ref(t):
    """Which freeway a motorway or trunk segment is: the first entry of `ref`, so "SR 161;SR 512" is "SR 161". Freeways are mostly
    unnamed in OSM (I 5, I 90, SR 520), so `name` can't tell two of them apart."""
    if t.get('highway') not in ('motorway', 'trunk'): return None
    return (t.get('ref') or '').split(';')[0].strip() or None

def write_coverage(out, source):
    """A polygon region ships its polygon beside the graph, byte for byte, as seattle-coverage.json (Core/Coverage.swift reads it).
    Bundled Seattle has no polygon, so nothing is written and its outputs are unchanged."""
    if source is None: return
    target = pathlib.Path(out) / 'seattle-coverage.json'
    target.write_bytes(pathlib.Path(source).read_bytes())
    if not target.is_file() or target.stat().st_size == 0: raise SystemExit(f'coverage polygon {source} was not written to {target}')

def pad8(b): return b + b'\0' * (-len(b) % 8)

def graph_binary(graph):
    strings = {}
    def sid(v):
        return NIL if v is None else strings.setdefault(v, len(strings))
    for n in graph['names']: sid(n)
    records = []; points = array.array('i'); nodes = graph['nodes']
    for s in graph['segments']:
        g = s['g']; start = len(points) // 2
        points.extend(int(round(c * 1e6)) for c in g)
        assert all(abs(points[-len(g) + i] / 1e6 - c) == 0 for i, c in enumerate(g)), 'coordinate is not a 6-decimal value'
        pb = s.get('parkedBothSides'); cr = s.get('crossing')
        flags = (0 if pb is None else 2 if pb else 1) | (4 if s.get('movableBridge') else 0) | (8 if cr else 0) | (16 if s.get('toll') else 0)
        lanes = s.get('lanes', -1); steps = s.get('steps', -1)
        records.append(SEGMENT.pack(s['way'], s['m'], s['up'], s['down'], s['a'], s['b'], start, len(g) // 2,
            s['n'], sid(s['hw']), sid(s.get('maxspeed')), sid(s.get('surface')), sid(s.get('sidewalk')), sid(s.get('footway')),
            steps, lanes, sid(cr['control']) if cr else NIL, flags, ROAD_CODES[cr['road']] if cr else 0, ROAD_CODES[s.get('besideRoad')], s.get('est', 0)))
        for key in 'fr':
            d = s.get(key)
            if not d:
                records.append(DIRECTION.pack(float('nan'), NIL, 0, 0, 0)); continue
            ltl = d.get('leftTurnLane')
            records.append(DIRECTION.pack(d.get('approachGrade', float('nan')), sid(d.get('facility')),
                sum(MODE_BITS[m] for m in d['modes']), CONTROL_CODES[d.get('control')], 0 if ltl is None else 2 if ltl else 1))
    table = list(strings)
    encoded = [t.encode() for t in table]
    offsets = array.array('I', [0]); [offsets.append(offsets[-1] + len(e)) for e in encoded]
    # Freeway identity is a few thousand segments, so it rides in the JSON tail (segment index to ref) and the record layout stays as it was.
    refs = {str(i): s['ref'] for i, s in enumerate(graph['segments']) if s.get('ref')}
    tail = json.dumps({'restrictions': graph['restrictions'], 'places': graph['places'], 'refs': refs}, separators=(',', ':')).encode()
    out = bytearray(struct.pack('<4sI4d5I', b'PMGB', 3, *graph['bounds'], len(table), len(nodes), len(graph['segments']), len(points) // 2, len(tail)))
    out += b'\0' * (64 - len(out))
    out += pad8(offsets.tobytes() + b''.join(encoded))
    out += pad8(array.array('q', [n['osm'] for n in nodes]).tobytes())
    for key in ('lat', 'lon', 'z'): out += array.array('d', [n[key] for n in nodes]).tobytes()
    out += pad8(bytes((1 if n.get('signal') else 0) | (2 if n.get('pedestrianSignal') else 0) for n in nodes))
    out += pad8(points.tobytes())
    out += b''.join(records)
    out += pad8(tail)
    return bytes(out)

def water_box():
    S, W, N, E = BBOX
    return [S - WATER_MARGIN, W - WATER_MARGIN, N + WATER_MARGIN, E + WATER_MARGIN]

def map_shapes(allnodes, allways, relations):
    """What the map tiles draw from the snapshot: lines {layer: [(first zoom, coords)]}, polygons {layer: [[ring, hole, ...]]}
    and street names {(layer, name): [coords]}. Highways keep today's selection (a node inside BBOX); water is clipped to
    water_box(), parks to BBOX."""
    box = {'water': water_box(), 'park': BBOX}
    lines = collections.defaultdict(list); polygons = collections.defaultdict(list); labels = collections.defaultdict(list)
    def coords(ns): return [(allnodes[n]['lon'], allnodes[n]['lat']) for n in ns if n in allnodes]
    def kind_of(t): return 'water' if t.get('natural') == 'water' else 'park' if t.get('leisure') in {'park', 'garden', 'pitch'} else None
    for w in sorted(allways.values(), key=lambda w: w['id']):
        t = w.get('tags', {}); ns = w['nodes']; cs = coords(ns)
        if len(cs) < 2: continue
        if t.get('highway') and t.get('area') != 'yes' and any(inside(allnodes[n]) for n in ns if n in allnodes):
            drawn = build_tiles.map_line(t)
            if drawn:
                lines[drawn[0]].append((drawn[1], cs))
                name = build_tiles.label_name(t)
                if name: labels[(drawn[0], name)].append(cs)
        kind = kind_of(t)
        if ns[0] == ns[-1] and kind:
            ring = clip_ring([list(c) for c in cs], box[kind])
            if ring: polygons[kind].append([[tuple(c) for c in ring]])
    for r in relations:
        t = r.get('tags', {}); kind = 'water' if t.get('natural') == 'water' else 'park' if t.get('leisure') == 'park' else None
        if not kind: continue
        groups = {role: stitch([allways[m['ref']]['nodes'][:] for m in r['members'] if m['type'] == 'way' and m['ref'] in allways and m['role'] == role]) for role in ['outer', 'inner']}
        outers = [clip_ring([list(c) for c in coords(ns)], box[kind]) for ns in groups['outer']]
        inners = [clip_ring([list(c) for c in coords(ns)], box[kind]) for ns in groups['inner']]
        for ring in outers:
            if ring: polygons[kind].append([[tuple(c) for c in ring]] + [[tuple(c) for c in hole] for hole in inners if hole and point_in_ring(hole[0], ring)])
    return lines, polygons, labels

def map_tiles(elements, coast_json):
    """The PMTiles map from the snapshot elements and the coastline snapshot: (bytes, summary)."""
    allnodes = {i: e for (typ, i), e in elements.items() if typ == 'node'}
    allways = {i: e for (typ, i), e in elements.items() if typ == 'way'}
    relations = [e for (typ, i), e in elements.items() if typ == 'relation']
    lines, polygons, labels = map_shapes(allnodes, allways, relations)
    coast_nodes = {e['id']: e for e in coast_json['elements'] if e['type'] == 'node'}
    coast = [e for e in coast_json['elements'] if e['type'] == 'way']
    polygons['water'][:0] = build_tiles.coast_water(coast, coast_nodes, tuple(water_box()))
    return build_tiles.build(lines, polygons, labels)

def dem_source(path, sha):
    return {'file':shown(path),'sha256':sha,'source':'USGS 3DEP 3DEPElevation ImageServer exportImage, ~5 m bilinear, public domain'}

def tiles_only(out, report):
    """--tiles-only: rewrite just the map tiles and the provenance entries they change (sources, map), reading the rest of
    provenance.json from DATA. For a machine whose SQLite differs from the shipped search index's: a full import would rewrite it."""
    elements, sources = read_sources()
    dem_path = DATA/'seattle-dem.tif.gz'
    sources.append(dem_source(dem_path, hashlib.sha256(gzip.decompress(dem_path.read_bytes())).hexdigest()))
    search_json, search_source = read_snapshot('seattle-search'); sources.append(search_source)
    coast_json, coast_source = read_snapshot('seattle-coast'); sources.append(coast_source)
    data, summary = map_tiles(elements, coast_json)
    (out/'seattle-map.pmtiles').write_bytes(data)
    provenance = json.loads((DATA/'provenance.json').read_text())
    provenance['sources'] = sources; provenance['map'] = summary
    (report/'provenance.json').write_text(json.dumps(provenance,indent=2,sort_keys=True)+'\n')
    print(json.dumps(summary,indent=2,sort_keys=True))

def main():
    global OUT, REPORT
    ap = argparse.ArgumentParser()
    ap.add_argument('--out', help='write all outputs here instead of the repository (for tests)')
    ap.add_argument('--tiles-only', action='store_true', help='write only seattle-map.pmtiles and the provenance entries it changes (leaves the search index alone)')
    ap.add_argument('--json-graph', help='also write the intermediate graph as JSON to this path (for tests)')
    args = ap.parse_args()
    if args.out: OUT = REPORT = pathlib.Path(args.out)
    OUT.mkdir(parents=True,exist_ok=True)
    if args.tiles_only: return tiles_only(OUT, REPORT)
    elements, sources = read_sources()
    dem_path = DATA/'seattle-dem.tif.gz'
    z, dem_sha = load_dem(dem_path)
    sources.append(dem_source(dem_path, dem_sha))
    allnodes={i:e for (typ,i),e in elements.items() if typ=='node'}
    allways={i:e for (typ,i),e in elements.items() if typ=='way'}
    relations=[e for (typ,i),e in elements.items() if typ=='relation']
    restrictions, restriction_classes = compile_restrictions(relations, allways)

    ways=[]
    for w in allways.values():
        t=w.get('tags',{})
        if not t.get('highway') or t.get('area')=='yes':continue
        if not any(inside(allnodes[n]) for n in w['nodes'] if n in allnodes):continue
        if any(access(t,mode) for mode in MODES): ways.append(w)
    ways.sort(key=lambda w:w['id'])
    # Nodes of bridges and of primary-or-bigger roads: a lift gate there is a movable bridge's gate (see node_blocks).
    BIG={'motorway','motorway_link','trunk','trunk_link','primary','primary_link'}
    bridge_nodes={n for w in ways if w['tags'].get('bridge') not in {None,'no'} or 'bridge:movable' in w['tags'] or w['tags']['highway'] in BIG for n in w['nodes']}
    counts=collections.Counter(n for w in ways for n in set(w['nodes']))
    junctions={n for n,c in counts.items() if c>1}
    junctions.update(n for n,e in allnodes.items() if e.get('tags',{}).get('highway') in {'traffic_signals','stop','give_way','crossing'} or 'barrier' in e.get('tags',{}))
    junctions.update(r['viaOSM'] for r in restrictions)
    lifted=structure_elevations(ways, allnodes, z)
    def elevation(n): return lifted.get(n) if n in lifted else z(allnodes[n]['lat'], allnodes[n]['lon'])

    # The busiest road through each node, for crossings that a footway makes of it.
    def way_estimate(w):
        mid=allnodes[w['nodes'][len(w['nodes'])//2]]
        return estimated_mph(w['tags'], mid['lat'], mid['lon'])
    crossed_class={}
    for w in ways:
        cls=road_class(w['tags'], way_estimate(w))
        for n in w['nodes']:
            if RANK[cls]>RANK[crossed_class.get(n)]: crossed_class[n]=cls

    nodes=[]; nodeindex={}; segments=[]; names={}; geometry=[]; short_kept=0
    def index(n):
        if n not in nodeindex:
            nodeindex[n]=len(nodes); v=allnodes[n]
            nodes.append({'osm':n,'lat':v['lat'],'lon':v['lon'],'z':round(elevation(n),1)})
        return nodeindex[n]
    def name_index(s):
        return names.setdefault(s, len(names))
    for w in ways:
        t=w['tags']; ns=w['nodes']; start=0
        structural=t.get('bridge') in STRUCTURE or t.get('tunnel')=='yes'
        for end in range(1,len(ns)):
            if end!=len(ns)-1 and ns[end] not in junctions: continue
            segment=ns[start:end+1];start=end
            if any(n not in allnodes or not inside(allnodes[n]) for n in segment):continue
            pts=[allnodes[n] for n in segment]
            length=sum(distance(a,b) for a,b in zip(pts,pts[1:]))
            if length<0.5:
                # Two nodes under half a metre apart still connect their roads (Montlake Bridge's deck meets its approach this way).
                if segment[0]==segment[-1]:continue
                short_kept+=1; length=0.5
            per_dir={}
            for direction in [1,-1]:
                modes=[]
                for mode in MODES:
                    if not access(t,mode) or direction not in directions(t,mode):continue
                    if any(node_blocks(allnodes[n].get('tags',{}),mode,n in bridge_nodes) for n in segment):continue
                    modes.append(mode)
                end_node=segment[-1] if direction==1 else segment[0]
                per_dir[direction]={'modes':modes,'facility':facility(t,direction),
                                    'control':control(allnodes[end_node].get('tags',{}),direction)}
            if not per_dir[1]['modes'] and not per_dir[-1]['modes']:continue
            if structural:  # straight line between the structure's own end elevations
                za,zb=elevation(segment[0]),elevation(segment[-1])
                prof=[(0.0,za),(length,zb)]
            else:
                prof=profile(pts, lambda p: z(p['lat'],p['lon']))
                prof[0]=(0.0,elevation(segment[0])); prof[-1]=(prof[-1][0],elevation(segment[-1]))
            back=[(length-d,v) for d,v in reversed(prof)]
            stairs=t['highway']=='steps'
            s={'way':w['id'],'a':index(segment[0]),'b':index(segment[-1]),
               'g':[round(c,6) for p in pts for c in (p['lon'],p['lat'])],'m':round(length,2),
               'hw':t['highway'],'n':name_index(t.get('name','')),
               'up':round(climb(prof,10 if stairs else MAX_ROAD_GRADE),1),'down':round(climb(back,10 if stairs else MAX_ROAD_GRADE),1)}
            for key,value in [('lanes',lanes(t)),('maxspeed',t.get('maxspeed')),('surface',t.get('surface')),
                              ('sidewalk',sidewalk(t) if t['highway'] in ROAD else None),
                              ('parkedBothSides',parked_both_sides(t)),
                              ('movableBridge',True if t.get('bridge')=='movable' or 'bridge:movable' in t else None),
                              ('footway',t.get('footway') if t['highway']=='footway' else None),
                              ('ref',freeway_ref(t)),
                              ('toll',True if t.get('toll')=='yes' else None),
                              ('est',estimated_mph(t, pts[len(pts)//2]['lat'], pts[len(pts)//2]['lon']))]:
                if value is not None: s[key]=value
            if t['highway']=='steps':
                try: s['steps']=int(t.get('step_count',''))
                except ValueError: s['steps']=max(1,round(length/0.3))
            if t.get('footway')=='crossing' or t['highway']=='footway' and 'crossing' in t:
                ctl=crossing_control(t) or next((crossing_control(allnodes[n].get('tags',{})) for n in segment if crossing_control(allnodes[n].get('tags',{}))),None)
                crossed=[crossed_class[n] for n in segment if n in crossed_class]
                s['crossing']={'control':ctl,'road':'busy' if 'busy' in crossed else 'arterial' if 'arterial' in crossed else 'local' if crossed else None}
            for direction,key in [(1,'f'),(-1,'r')]:
                d=per_dir[direction]; p=prof if direction==1 else back
                if not d['modes']: continue
                entry={'modes':d['modes']}
                grade=None if stairs else approach_grade(p)
                if grade is not None: entry['approachGrade']=grade
                if left_turn_lane(t,direction) is not None: entry['leftTurnLane']=left_turn_lane(t,direction)
                if d['facility']!='none': entry['facility']=d['facility']
                if d['control']: entry['control']=d['control']
                s[key]=entry
            segments.append(s); geometry.append((w,pts))
    sidewalks=[i for i,s in enumerate(segments) if s.get('footway')=='sidewalk']
    roads=[(road_class(w['tags'], way_estimate(w)),pts) for w,pts in geometry if road_class(w['tags'])]
    for i,cls in zip(sidewalks,beside_roads([geometry[i][1] for i in sidewalks],roads)):
        if cls: segments[i]['besideRoad']=cls
    for n,i in nodeindex.items():
        nt=allnodes[n].get('tags',{})
        if nt.get('highway')=='traffic_signals' and nt.get('traffic_signals') not in NOT_A_SIGNAL: nodes[i]['signal']=True
        if crossing_control(nt)=='signal': nodes[i]['pedestrianSignal']=True
    mapped=[{**r,'via':nodeindex[r['viaOSM']]} for r in restrictions if r['viaOSM'] in nodeindex]

    places=[]
    def coords(ns):return [[allnodes[n]['lon'],allnodes[n]['lat']] for n in ns if n in allnodes]
    # Offline search is an explicit bounded selection of named public POIs, never ranking by sponsorship.
    for (typ,i),e in sorted(elements.items()):
        t=e.get('tags',{});name=t.get('name','')
        category=t.get('amenity') if t.get('amenity') in {'cafe','library'} else t.get('tourism') if t.get('tourism') in {'museum','attraction','viewpoint'} else 'park' if t.get('leisure')=='park' else None
        if not name or not category:continue
        if typ=='node': c=[e['lon'],e['lat']]
        else:
            ns=e.get('nodes',[]) if typ=='way' else [n for m in e.get('members',[]) if m['type']=='way' and m['ref'] in allways for n in allways[m['ref']]['nodes']]
            cs=coords(ns)
            if not cs:continue
            c=[sum(x[j] for x in cs)/len(cs) for j in [0,1]]
        if not inside({'lon':c[0],'lat':c[1]}):continue
        if any(p['name']==name and math.hypot(p['lon']-c[0],p['lat']-c[1])<.002 for p in places):continue
        places.append({'id':f'{typ}/{i}','name':name,'lat':round(c[1],7),'lon':round(c[0],7),'category':category})
    places.sort(key=lambda p:p['name'].casefold())
    graph={'schemaVersion':2,'bounds':BBOX,'names':list(names),'nodes':nodes,'segments':segments,'restrictions':mapped,'places':places}
    graph_bin=graph_binary(graph)
    (OUT/'seattle-graph.bin').write_bytes(graph_bin)
    write_coverage(OUT, COVERAGE_PATH)
    if args.json_graph: pathlib.Path(args.json_graph).write_text(json.dumps(graph,separators=(',',':'))+'\n')
    # Search reads its own, newer extract (places and addresses), kept apart so the graph's inputs don't change.
    search_json, search_source = read_snapshot('seattle-search'); sources.append(search_source)
    search=build_search.build(search_json, places, nodes, segments, inside, hashlib.sha256(graph_bin).hexdigest(), OUT/'seattle-search.sqlite.gz', DATA/'seattle-overture-places.json.gz')
    coast_json, coast_source = read_snapshot('seattle-coast'); sources.append(coast_source)
    map_data, map_summary = map_tiles(elements, coast_json)
    (OUT/'seattle-map.pmtiles').write_bytes(map_data)
    directed={mode:sum(mode in s.get(k,{}).get('modes',[]) for s in segments for k in 'fr') for mode in MODES}
    report={'sources':sources,'bounds':BBOX,'nodes':len(nodes),'segments':len(segments),'directedEdgesByMode':directed,
            'places':len(places),'supportedRestrictions':len(mapped),'restrictionClasses':dict(sorted(restriction_classes.items())),'shortSegmentsKept':short_kept,
            'surfaceTaggedSegments':sum('surface' in s for s in segments),
            'sidewalkTaggedRoadSegments':sum('sidewalk' in s for s in segments),
            'sidewalksBesideRoad':collections.Counter(s.get('besideRoad','none') for s in segments if s.get('footway')=='sidewalk'),
            'approachesWithTurnLaneData':sum('leftTurnLane' in s.get(k,{}) for s in segments for k in 'fr'),
            'crossingSegments':collections.Counter(str(s['crossing']['control']) for s in segments if 'crossing' in s),
            'signalNodes':sum('signal' in n for n in nodes),
            'structureNodesInterpolated':len(lifted),'search':search,'map':map_summary}
    (REPORT/'provenance.json').write_text(json.dumps(report,indent=2,sort_keys=True)+'\n')
    print(json.dumps(report,indent=2,sort_keys=True))

def speed_mph(maxspeed):
    try: value=float((maxspeed or '').split(' ')[0])
    except ValueError: return 0
    return value if 'mph' in (maxspeed or '') else value/1.609344

if __name__=='__main__':main()
