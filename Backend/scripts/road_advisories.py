"""Match UDOT's published data by proximity and time; no disruption prediction."""
from datetime import datetime, timezone
import math

SOURCE_URL = 'https://www.udottraffic.utah.gov/'
MATCH_METRES = 500


def instant(value):
    try:
        if isinstance(value, bool) or value is None:
            return None
        if isinstance(value, (int, float)):
            if value <= 0:
                return None
            return datetime.fromtimestamp(value, timezone.utc)
        result = datetime.fromisoformat(str(value).replace('Z', '+00:00'))
        return result.astimezone(timezone.utc) if result.tzinfo else None
    except (ValueError, TypeError, OverflowError, OSError):
        return None


def coordinate(lon, lat):
    if isinstance(lon, bool) or isinstance(lat, bool):
        return None
    try:
        lon, lat = float(lon), float(lat)
        if math.isfinite(lon) and math.isfinite(lat) and abs(lon) <= 180 and abs(lat) <= 90:
            return [lon, lat]
    except (ValueError, TypeError):
        pass
    return None


def decode(encoded):
    """Google encoded-polyline (1e-5 degrees), with bounded input and work."""
    if not isinstance(encoded, str) or len(encoded) > 100000:
        return []
    values, index, lat, lon = [], 0, 0, 0
    try:
        while index < len(encoded) and len(values) < 10000:
            pair = []
            for _ in range(2):
                value, shift = 0, 0
                while True:
                    digit = ord(encoded[index]) - 63
                    index += 1
                    if not 0 <= digit <= 63 or shift > 30:
                        return []
                    value |= (digit & 31) << shift
                    shift += 5
                    if digit < 32:
                        break
                pair.append(~(value >> 1) if value & 1 else value >> 1)
            lat += pair[0]
            lon += pair[1]
            point = coordinate(lon / 1e5, lat / 1e5)
            if point is None:
                return []
            values.append(point)
        return values if index == len(encoded) else []
    except (IndexError, TypeError):
        return []


def geometries(record):
    lines = record.get('EncodedPolyline')
    lines = [lines] if isinstance(lines, str) else lines if isinstance(lines, list) else []
    result = [points for line in lines if (points := decode(line))]
    if not result:
        point = coordinate(record.get('Longitude'), record.get('Latitude'))
        other = coordinate(record.get('LongitudeSecondary'), record.get('LatitudeSecondary'))
        if point:
            result = [[point] + ([other] if other else [])]
    return result


def point_segment(p, a, b):
    dx, dy = b[0] - a[0], b[1] - a[1]
    scale = dx * dx + dy * dy
    t = 0 if scale == 0 else max(0, min(1, ((p[0]-a[0])*dx + (p[1]-a[1])*dy) / scale))
    return math.hypot(p[0]-a[0]-t*dx, p[1]-a[1]-t*dy)


def segments(line):
    return list(zip(line, line[1:])) if len(line) > 1 else [(line[0], line[0])]


def crosses(a, b, c, d):
    def side(p, q, r):
        return (q[0]-p[0])*(r[1]-p[1]) - (q[1]-p[1])*(r[0]-p[0])
    return side(a,b,c)*side(a,b,d) < 0 and side(c,d,a)*side(c,d,b) < 0


def route_index(route):
    latitude = route[0][1]
    def xy(point):
        return (point[0]*111320*math.cos(math.radians(latitude)), point[1]*111320)
    grid = {}
    for a,b in segments(route):
        a,b = xy(a),xy(b)
        for x in range(math.floor(min(a[0],b[0])/1000), math.floor(max(a[0],b[0])/1000)+1):
            for y in range(math.floor(min(a[1],b[1])/1000), math.floor(max(a[1],b[1])/1000)+1):
                grid.setdefault((x,y), []).append((a,b))
    return xy,grid


def nearby(route, lines, index=None):
    # Local equirectangular projection is adequate for a 500 m proximity hint in
    # Utah. Segment intersections are checked so a long crossing is not missed.
    xy,grid = index or route_index(route)
    for line in lines:
        for c,d in segments(line):
            c,d = xy(c),xy(d)
            left,right = math.floor((min(c[0],d[0])-MATCH_METRES)/1000),math.floor((max(c[0],d[0])+MATCH_METRES)/1000)
            bottom,top = math.floor((min(c[1],d[1])-MATCH_METRES)/1000),math.floor((max(c[1],d[1])+MATCH_METRES)/1000)
            cells = ((x,y) for x,y in grid if left <= x <= right and bottom <= y <= top) if (right-left+1)*(top-bottom+1)>1000 else (
                (x,y) for x in range(left,right+1) for y in range(bottom,top+1))
            candidates = {segment for cell in cells for segment in grid.get(cell, [])}
            for a,b in candidates:
                if (max(a[0],b[0])+MATCH_METRES < min(c[0],d[0]) or
                    max(c[0],d[0])+MATCH_METRES < min(a[0],b[0]) or
                    max(a[1],b[1])+MATCH_METRES < min(c[1],d[1]) or
                    max(c[1],d[1])+MATCH_METRES < min(a[1],b[1])):
                    continue
                if crosses(a,b,c,d) or min(point_segment(a,c,d), point_segment(b,c,d),
                                           point_segment(c,a,b), point_segment(d,a,b)) <= MATCH_METRES:
                    return True
    return False


def match(candidate, snapshot, now=None):
    now = now or datetime.now(timezone.utc)
    route = [point for line in candidate['geometry'] for point in line]
    if not route or not any(-114.2 <= p[0] <= -108.9 and 36.9 <= p[1] <= 42.1 for p in route):
        return {'status': 'not_covered', 'items': [], 'message': 'UDOT covers Utah; this route has no verified Utah advisory coverage.'}
    feeds = snapshot.get('feeds') or {}
    index = route_index(route)
    items, seen, issues, fetched = [], set(), [], []
    depart, finish = instant(candidate['departure']), instant(candidate['finish'])
    any_stale = False
    for name in ('events', 'weather'):
        feed = feeds.get(name) or {}
        fetched_at = instant(feed.get('fetchedAt'))
        if feed.get('failed') or feed.get('incomplete') or snapshot.get('unavailable') or not fetched_at:
            issues.append(name)
        if fetched_at:
            fetched.append(fetched_at)
        for record in feed.get('items', []):
            if not isinstance(record, dict):
                continue
            start, end = instant(record.get('StartDate')), instant(record.get('PlannedEndDate'))
            event_type = record.get('EventType')
            kind = 'weather' if name == 'weather' else ('closure' if event_type == 'closures' or record.get('IsFullClosure') else
                    'construction' if event_type == 'roadwork' else 'incident')
            if end and end < now:
                continue
            if kind in ('construction', 'closure'):
                if (start and start > finish) or (end and end < depart):
                    continue
                timing = 'published_work_window'
            else:
                # Current weather and incidents are observations, not forecasts
                # of what crews will encounter at a future departure time.
                if start and start > now:
                    continue
                timing = 'current_observation'
            lines = geometries(record)
            if not lines:
                if name not in issues:
                    issues.append(name)
                continue
            if not nearby(route, lines, index):
                continue
            road = str(record.get('RoadwayName') or 'Road not specified')[:250]
            description = str(record.get('Description') or '')[:3000]
            if name == 'weather':
                description = '; '.join(f'{label}: {record[field]}' for field,label in
                    [('RoadCondition','Road'), ('WeatherCondition','Weather'), ('Restriction','Restrictions')]
                    if record.get(field))[:3000]
            unique = (kind, road, str(record.get('DirectionOfTravel') or ''), description, start, end)
            if unique in seen:
                continue
            seen.add(unique)
            updated = instant(record.get('LastUpdated'))
            stale = (updated is None or (now-updated).total_seconds() > (3600 if name == 'weather' else 86400) or
                     (updated is not None and (updated-now).total_seconds() > 300) or
                     fetched_at is None or (now-fetched_at).total_seconds() > 300)
            any_stale |= stale
            items.append({'id': f'{name}:{record.get("ID", record.get("Id", "unknown"))}',
                'source': 'UDOT Traffic', 'sourceUrl': SOURCE_URL, 'type': kind, 'road': road,
                'location': str(record.get('Location') or '')[:500], 'description': description,
                'sourceUpdatedAt': updated.isoformat() if updated else None,
                'fetchedAt': fetched_at.isoformat() if fetched_at else None,
                'startsAt': start.isoformat() if start else None, 'endsAt': end.isoformat() if end else None,
                'timing': timing, 'stale': stale,
                'recurring': bool(record.get('Recurrence') or record.get('RecurrenceSchedules')),
                'match': 'Within 500 m of the driving route; proximity does not confirm an effect on the repair site.'})
    if len(items) > 100:
        issues.append('result_limit')
    status = 'partial' if issues else 'stale' if any_stale else 'available' if items else 'no_published_nearby'
    if not fetched:
        status = 'unavailable'
    return {'status': status, 'items': items[:100], 'source': 'UDOT Traffic', 'sourceUrl': SOURCE_URL,
        'fetchedAt': min(fetched).isoformat() if fetched else None,
        'message': ('Some advisory data is unavailable or incomplete. ' if issues else '') +
            ('Some matching observations are stale or have unknown update times. ' if any_stale else '') +
            (('No advisory match could be confirmed from the available data. ' if issues else
              'No published advisories matched within 500 m. ') if not items else '') +
            'UDOT local-street coverage is not guaranteed. Current observations are not forecasts; '
            'published work windows may include recurring hours. Missing notices do not mean no concerns exist.'}
