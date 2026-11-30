"""Network-facing worker: bounded AWS Location calls, no DB access or public API event."""
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timedelta, timezone
import logging
import math
import os

import boto3
from botocore.config import Config
from scripts.route_inputs import validate, position, local_area
from scripts.road_advisories import match as match_advisories

logger = logging.getLogger(__name__)


def advisory_snapshot():
    name = os.environ.get('UDOT_FUNCTION_NAME')
    if not name:
        return None
    try:
        client = boto3.client('lambda', config=Config(
            connect_timeout=1, read_timeout=10, retries={'total_max_attempts': 1}))
        result = client.invoke(FunctionName=name, Payload=b'{}')
        import json
        data = json.loads(result['Payload'].read())
        if result.get('FunctionError') or not isinstance(data, dict):
            raise ValueError('Invalid advisory response')
        return data
    except Exception:
        # Never attach upstream exception strings or credential-bearing URLs.
        return {'feeds': {}, 'unavailable': True}


def nonnegative(value):
    if isinstance(value, bool) or not isinstance(value, (int, float)) or not math.isfinite(value) or value < 0:
        raise ValueError('Invalid routing provider metric')
    return value


def candidate(client, origin, stops, departure):
    by_id = {stop['id']: stop for stop in stops}
    optimized = client.optimize_waypoints(
        Origin=origin, OriginOptions={'Id': 'origin'},
        Waypoints=[{'Id': stop['id'], 'Position': position(stop)} for stop in stops],
        DepartureTime=departure, TravelMode='Car',
        OptimizeSequencingFor='FastestRoute', Traffic={'Usage': 'UseTrafficData'})
    if optimized.get('ImpedingWaypoints'):
        raise ValueError('Some stops could not be reached')
    sequence = [item['Id'] for item in optimized['OptimizedWaypoints'] if item['Id'] != 'origin']
    if len(sequence) != len(stops) or set(sequence) != set(by_id):
        raise ValueError('Optimizer did not return every stop exactly once')
    ordered = [by_id[report_id] for report_id in sequence]
    # No fixed optimizer destination: the provider chooses the final report.
    # Calculate only through that final report; there is no return leg.
    result = client.calculate_routes(
        Origin=origin, Destination=position(ordered[-1]),
        Waypoints=[{'Position': position(stop)} for stop in ordered[:-1]],
        DepartureTime=departure, TravelMode='Car', OptimizeRoutingFor='FastestRoute',
        Traffic={'Usage': 'UseTrafficData'}, LegGeometryFormat='Simple', MaxAlternatives=0)
    routes = result.get('Routes') or []
    if not routes:
        raise ValueError('No driving route found')
    route = routes[0]
    if len(route['Legs']) != len(ordered):
        raise ValueError('Unexpected number of driving legs')
    elapsed = 0
    arrivals = []
    geometry = []
    instant = datetime.fromisoformat(departure)
    for stop, leg in zip(ordered, route['Legs']):
        details = leg.get('VehicleLegDetails') or leg.get('FerryLegDetails')
        elapsed += nonnegative(details['Summary']['Overview']['Duration'])
        points = leg['Geometry']['LineString']
        if len(points) < 2:
            raise ValueError('Missing road geometry')
        geometry.append(points)
        arrivals.append({**stop, 'arrival': (instant + timedelta(seconds=elapsed)).isoformat()})
    return {'departure': departure, 'durationSeconds': nonnegative(route['Summary']['Duration']),
            'distanceMeters': nonnegative(route['Summary']['Distance']),
            'finish': arrivals[-1]['arrival'], 'stops': arrivals, 'geometry': geometry}


def handler(event, context):
    # Validate again at the trust boundary; no unbounded paid requests on malformed invocations.
    stops = event['stops']
    origin = event['origin']
    _, origin, departures = validate({'reportIds': [s['id'] for s in stops],
        'start': {'long': origin[0], 'lat': origin[1]}, 'departures': event['departures']})
    local_area([origin] + [position(stop) for stop in stops])
    client = boto3.client('geo-routes', config=Config(
        connect_timeout=2, read_timeout=6, retries={'total_max_attempts': 1}))

    def generate(departure):
        try:
            return candidate(client, origin, stops, departure)
        except Exception:
            logger.exception('Route candidate failed')
            return {'departure': departure, 'error': 'No route estimate available for this departure.'}

    with ThreadPoolExecutor(max_workers=4) as executor:
        advisory_future = executor.submit(advisory_snapshot)
        candidates = list(executor.map(generate, departures))
        snapshot = advisory_future.result()
    available = [index for index, item in enumerate(candidates) if 'durationSeconds' in item]
    if not available:
        raise ValueError('No route candidates available')
    recommended = min(available, key=lambda index: candidates[index]['durationSeconds'])
    for item in candidates:
        if 'durationSeconds' in item:
            if snapshot is None:
                item['advisories'] = {'status': 'not_configured', 'items': [], 'fetchedAt': None,
                    'message': 'Road advisories are not connected yet. No advisory coverage has been checked.'}
            else:
                try:
                    item['advisories'] = match_advisories(item, snapshot)
                except Exception:
                    item['advisories'] = {'status': 'unavailable', 'items': [],
                        'message': 'Road advisories could not be checked. The driving route remains available.'}
    return {'candidates': candidates, 'recommendedIndex': recommended,
            'comparisonComplete': len(available) == len(candidates),
            'basis': 'Each departure is independently optimized. Recommendation is the shortest estimated driving duration among successful candidates.',
            'excludesRepairTime': True, 'returnsToStart': False,
            'advisories': candidates[recommended]['advisories'],
            'generatedAt': datetime.now(timezone.utc).isoformat()}
