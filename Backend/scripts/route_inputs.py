"""Shared limits for the public endpoint and its private routing worker."""
from datetime import datetime, timedelta, timezone
import math
import re
import uuid

MAX_STOPS = 10
MAX_DEPARTURES = 3
TIMESTAMP = re.compile(r'\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,6})?(?:Z|[+-]\d{2}:\d{2})')


def position(value):
    if not isinstance(value, dict):
        raise ValueError('A starting coordinate with lat and long is required.')
    result = []
    for key, limit in [('long', 180), ('lat', 90)]:
        number = value.get(key)
        if (isinstance(number, bool) or not isinstance(number, (int, float)) or
                not math.isfinite(number) or not -limit <= number <= limit):
            raise ValueError('Coordinates must contain valid numeric lat and long values.')
        result.append(float(number))
    return result


def validate(body, now=None):
    if not isinstance(body, dict):
        raise ValueError('A JSON object is required.')
    ids = body.get('reportIds')
    if not isinstance(ids, list) or not 2 <= len(ids) <= MAX_STOPS:
        raise ValueError(f'Select between 2 and {MAX_STOPS} reports.')
    try:
        ids = [str(uuid.UUID(item)) for item in ids if isinstance(item, str)]
    except ValueError as error:
        raise ValueError('Report IDs must be UUIDs.') from error
    if len(ids) != len(body['reportIds']) or len(set(ids)) != len(ids):
        raise ValueError('Report IDs must be valid and unique.')
    origin = position(body.get('start'))
    departures = body.get('departures')
    if not isinstance(departures, list) or not 1 <= len(departures) <= MAX_DEPARTURES:
        raise ValueError(f'Provide between 1 and {MAX_DEPARTURES} departure times.')
    now = now or datetime.now(timezone.utc)
    normalized = []
    for raw in departures:
        if not isinstance(raw, str) or not TIMESTAMP.fullmatch(raw):
            raise ValueError('Departure times require a date, seconds, and explicit timezone offset.')
        try:
            instant = datetime.fromisoformat(raw.replace('Z', '+00:00')).astimezone(timezone.utc)
        except ValueError as error:
            raise ValueError('Invalid departure time.') from error
        if not now <= instant <= now + timedelta(days=7):
            raise ValueError('Departure times must be in the next seven days.')
        normalized.append(instant.isoformat())
    if len(set(normalized)) != len(normalized):
        raise ValueError('Departure times must be unique.')
    return ids, origin, normalized


def local_area(points):
    """Conservative angular-distance bounds for a local, non-antimeridian plan."""
    latitudes = [point[1] for point in points]
    longitudes = [point[0] for point in points]
    # Longitude degrees are <=111.32 km everywhere: conservative at high latitudes.
    if math.hypot(max(latitudes) - min(latitudes),
                  max(longitudes) - min(longitudes)) * 111.32 > 200:
        raise ValueError('Choose a local route within a 200 km bounding-box diagonal.')
    if sum(math.hypot(end[0] - start[0], end[1] - start[1]) * 111.32
           for start, end in zip(points, points[1:])) > 100:
        raise ValueError('Selected stops exceed the conservative 100 km input-order distance limit.')
