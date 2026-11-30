"""Routing checks use fake models and AWS SDK stubs; no network or paid API calls."""
from datetime import datetime, timedelta, timezone
import io
import json
import os
from pathlib import Path
import runpy
import sys
import types
import unittest
from unittest.mock import Mock, patch
import uuid

import boto3
from botocore.stub import Stubber

BACKEND = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(BACKEND))
from scripts import route_inputs, route_worker

IDS = [str(uuid.uuid4()), str(uuid.uuid4())]
STOPS = [{'id': IDS[0], 'title': 'First', 'lat': 40.75, 'long': -111.89},
         {'id': IDS[1], 'title': 'Second', 'lat': 40.76, 'long': -111.88}]
ORIGIN = [-111.90, 40.74]


def body():
    return {'reportIds': list(IDS), 'start': {'lat': 40.74, 'long': -111.9},
            'departures': [(datetime.now(timezone.utc) + timedelta(hours=1)).isoformat()]}


class InputTests(unittest.TestCase):
    def test_limits_and_dates(self):
        valid = body()
        self.assertEqual(route_inputs.validate(valid)[0], IDS)
        for changes in [
            {'reportIds': IDS[:1]}, {'reportIds': IDS * 6}, {'reportIds': [IDS[0]] * 2},
            {'reportIds': [None, IDS[0]]}, {'reportIds': ['invalid', IDS[0]]},
            {'departures': []}, {'departures': ['2027-01-01T10:00:00']},
            {'departures': ['2020-01-01T10:00:00Z']},
            {'departures': ['2027-13-01T10:00:00Z']},
            {'departures': valid['departures'] * 2},
            {'departures': [(datetime.now(timezone.utc) + timedelta(days=8)).isoformat()]},
            {'start': {'lat': True, 'long': 0}}, {'start': {'lat': float('nan'), 'long': 0}},
            {'start': {'lat': 91, 'long': 0}}, {'start': {'lat': 0, 'long': 181}},
        ]:
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                route_inputs.validate({**valid, **changes})

    def test_equivalent_offsets_are_duplicates(self):
        now = datetime(2026, 11, 22, tzinfo=timezone.utc)
        with self.assertRaises(ValueError):
            route_inputs.validate({**body(), 'departures': [
                '2026-11-22T09:00:00-07:00', '2026-11-22T16:00:00Z']}, now=now)

    def test_nonlocal_routes_rejected(self):
        with self.assertRaises(ValueError):
            route_inputs.local_area([[0, 0], [10, 10]])
        with self.assertRaises(ValueError):
            route_inputs.local_area([[0, 0], [.5, 0], [0, 0]])


class EndpointTests(unittest.TestCase):
    def setUp(self):
        self.staff = Mock()
        self.staff.get_by_username.return_value = Mock(city='Salt Lake City', state='Utah')
        self.reports = Mock()
        self.reports.get_city_route_stops.return_value = STOPS
        staff_module = types.ModuleType('models.CityStaff')
        staff_module.CityStaff = self.staff
        reports_module = types.ModuleType('models.Reports')
        reports_module.Report = self.reports
        security_module = types.ModuleType('models.Security')
        security_module.allow_request = self.allow_request = Mock()
        security_module.RateLimitExceeded = type('FakeRateLimitExceeded', (Exception,), {})
        self.rate_error = security_module.RateLimitExceeded
        with patch.dict(sys.modules, {'models.CityStaff': staff_module, 'models.Reports': reports_module,
                                      'models.Security': security_module}):
            helpers = types.ModuleType('scripts.city_reports')
            helpers.__dict__.update(runpy.run_path(str(BACKEND / 'scripts/city_reports.py')))
            with patch.dict(sys.modules, {'scripts.city_reports': helpers}):
                self.handler = runpy.run_path(str(BACKEND / 'scripts/city_routes.py'))['handler']
        self.client = Mock()
        self.client.invoke.return_value = {'Payload': io.BytesIO(json.dumps({
            'candidates': [], 'advisories': {'status': 'not_configured'}}).encode())}
        self.event = {'body': json.dumps(body()), 'requestContext': {'authorizer': {'jwt': {
            'claims': {'username': 'staff', 'cognito:groups': '[CityStaff]'}}}}}

    def call(self):
        with patch('boto3.client', return_value=self.client), patch.dict(os.environ, {'ROUTING_FUNCTION_NAME': 'worker'}):
            return self.handler(self.event, None)

    def test_city_scope_and_coordinates_come_from_database(self):
        self.assertEqual(self.call()['statusCode'], 200)
        self.reports.get_city_route_stops.assert_called_once_with('Salt Lake City', 'Utah', IDS)
        payload = json.loads(self.client.invoke.call_args.kwargs['Payload'])
        self.assertEqual(payload['stops'], STOPS)

    def test_ineligible_or_other_city_reports_fail_before_paid_call(self):
        self.reports.get_city_route_stops.return_value = STOPS[:1]
        self.assertEqual(self.call()['statusCode'], 404)
        self.client.invoke.assert_not_called()

    def test_civilian_cannot_route(self):
        self.event['requestContext']['authorizer']['jwt']['claims']['cognito:groups'] = '[]'
        self.assertEqual(self.call()['statusCode'], 403)
        self.reports.get_city_route_stops.assert_not_called()
        self.client.invoke.assert_not_called()

    def test_invalid_input_cannot_reach_database_or_worker(self):
        self.event['body'] = '{}'
        self.assertEqual(self.call()['statusCode'], 400)
        self.reports.get_city_route_stops.assert_not_called()

    def test_worker_failure_returns_retryable_error(self):
        self.client.invoke.return_value = {'FunctionError': 'Unhandled', 'Payload': io.BytesIO(b'{}')}
        self.assertEqual(self.call()['statusCode'], 503)

    def test_quota_denial_never_invokes_routing_worker(self):
        self.allow_request.side_effect = self.rate_error('Too many requests')
        self.assertEqual(self.call()['statusCode'], 429)
        self.client.invoke.assert_not_called()


class WorkerTests(unittest.TestCase):
    def test_open_route_uses_optimized_final_stop_and_real_sdk_shapes(self):
        # Stubber validates input AND response shapes against the installed AWS SDK.
        client = boto3.client('geo-routes', region_name='us-east-1',
                              aws_access_key_id='test', aws_secret_access_key='test')
        departure = body()['departures'][0]
        optimized = {'OptimizedWaypoints': [
            {'Id': 'origin', 'Position': ORIGIN},
            {'Id': IDS[1], 'Position': [-111.88, 40.76]},
            {'Id': IDS[0], 'Position': [-111.89, 40.75]}]}
        optimized.update({'Connections': [], 'Distance': 300, 'Duration': 180,
            'ImpedingWaypoints': [], 'PricingBucket': 'Advanced',
            'TimeBreakdown': {'RestDuration': 0, 'ServiceDuration': 0,
                              'TravelDuration': 180, 'WaitDuration': 0}})
        for waypoint in optimized['OptimizedWaypoints']:
            waypoint['DepartureTime'] = departure
        legs = [{'Geometry': {'LineString': [ORIGIN, [-111.88, 40.76]]},
                 'VehicleLegDetails': {'Summary': {'Overview': {'Duration': 60, 'Distance': 100}}}},
                {'Geometry': {'LineString': [[-111.88, 40.76], [-111.89, 40.75]]},
                 'VehicleLegDetails': {'Summary': {'Overview': {'Duration': 120, 'Distance': 200}}}}]
        # Required fields are populated below from the documented route leg structure.
        for leg in legs:
            leg.update({'TravelMode': 'Car', 'Type': 'Vehicle'})
            leg['VehicleLegDetails'].update({'Arrival': {'Place': {'Position': leg['Geometry']['LineString'][-1]}},
                'Departure': {'Place': {'Position': leg['Geometry']['LineString'][0]}}, 'TravelSteps': []})
            for field in ['AfterTravelSteps', 'Incidents', 'Notices', 'PassThroughWaypoints',
                          'Spans', 'Tolls', 'TollSystems', 'TruckRoadTypes', 'Zones']:
                leg['VehicleLegDetails'][field] = []
            leg['VehicleLegDetails']['TruckRoadTypes'] = ['Unknown']
        with Stubber(client) as stub:
            stub.add_response('optimize_waypoints', optimized, {
                'Origin': ORIGIN, 'OriginOptions': {'Id': 'origin'},
                'Waypoints': [{'Id': s['id'], 'Position': route_inputs.position(s)} for s in STOPS],
                'DepartureTime': departure, 'TravelMode': 'Car',
                'OptimizeSequencingFor': 'FastestRoute', 'Traffic': {'Usage': 'UseTrafficData'}})
            stub.add_response('calculate_routes', {'Routes': [{'Legs': legs, 'MajorRoadLabels': [],
                'Summary': {'Distance': 300, 'Duration': 180}}], 'LegGeometryFormat': 'Simple',
                'Notices': [], 'PricingBucket': 'Core'}, {
                'Origin': ORIGIN, 'Destination': [-111.89, 40.75],
                'Waypoints': [{'Position': [-111.88, 40.76]}], 'DepartureTime': departure,
                'TravelMode': 'Car', 'OptimizeRoutingFor': 'FastestRoute',
                'Traffic': {'Usage': 'UseTrafficData'}, 'LegGeometryFormat': 'Simple', 'MaxAlternatives': 0})
            result = route_worker.candidate(client, ORIGIN, STOPS, departure)
            stub.assert_no_pending_responses()
        self.assertEqual([s['id'] for s in result['stops']], list(reversed(IDS)))
        self.assertEqual(result['distanceMeters'], 300)
        self.assertEqual(result['finish'], (datetime.fromisoformat(departure) + timedelta(seconds=180)).isoformat())

    def test_missing_or_duplicate_optimized_stop_fails(self):
        client = Mock()
        client.optimize_waypoints.return_value = {'OptimizedWaypoints': [{'Id': IDS[0]}] * 2}
        with self.assertRaises(ValueError):
            route_worker.candidate(client, ORIGIN, STOPS, body()['departures'][0])
        client.calculate_routes.assert_not_called()

    def test_candidate_comparison_and_explicit_unavailable_advisories(self):
        data = body()
        departure = datetime.fromisoformat(data['departures'][0])
        times = [(departure + timedelta(hours=i)).isoformat() for i in range(3)]
        def generate(_, origin, stops, timestamp):
            index = times.index(timestamp)
            if index == 2:
                raise ValueError('Provider timeout')
            return {'departure': timestamp, 'durationSeconds': 500 - index * 100}
        with patch('boto3.client'), patch.object(route_worker, 'candidate', side_effect=generate):
            result = route_worker.handler({'origin': ORIGIN, 'stops': STOPS, 'departures': times}, None)
        self.assertEqual(result['recommendedIndex'], 1)
        self.assertFalse(result['comparisonComplete'])
        self.assertEqual(result['advisories']['status'], 'not_configured')
        self.assertFalse(result['returnsToStart'])

    def test_all_candidates_fail(self):
        with patch('boto3.client'), patch.object(route_worker, 'candidate', side_effect=ValueError('Unavailable')):
            with self.assertRaises(ValueError):
                route_worker.handler({'origin': ORIGIN, 'stops': STOPS,
                                      'departures': body()['departures']}, None)


if __name__ == '__main__':
    unittest.main()
