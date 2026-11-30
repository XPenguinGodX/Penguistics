from datetime import datetime, timedelta, timezone
import io
import json
import os
from pathlib import Path
import sys
import unittest
from unittest.mock import Mock, patch

from botocore.exceptions import ClientError

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from scripts import road_advisories as roads
from scripts import udot_feed

NOW = datetime(2026, 11, 24, 12, tzinfo=timezone.utc)


def event(**extra):
    return {'ID': 1, 'RoadwayName': 'State Street', 'Description': 'Lane maintenance',
        'Latitude': 40.76, 'Longitude': -111.89, 'EventType': 'roadwork',
        'StartDate': int((NOW-timedelta(hours=1)).timestamp()),
        'PlannedEndDate': int((NOW+timedelta(days=2)).timestamp()),
        'LastUpdated': int(NOW.timestamp()), **extra}


def candidate():
    return {'departure': (NOW+timedelta(hours=2)).isoformat(),
        'finish': (NOW+timedelta(hours=3)).isoformat(),
        'geometry': [[[-111.89,40.75],[-111.89,40.77]]]}


def feeds(items):
    return {'feeds': {'events': {'items': items, 'fetchedAt': NOW.isoformat()},
                      'weather': {'items': [], 'fetchedAt': NOW.isoformat()}}}


class MatchingTests(unittest.TestCase):
    def test_polyline_decoding_and_malformed_input(self):
        self.assertEqual(roads.decode('_p~iF~ps|U_ulLnnqC_mqNvxq`@'),
            [[-120.2,38.5],[-120.95,40.7],[-126.453,43.252]])
        for malformed in ['_', '\x00', None, 'x'*100001]:
            self.assertEqual(roads.decode(malformed), [])

    def test_long_segment_crossing_is_not_missed_and_distant_roads_do_not_match(self):
        route = [[-111.89,40.75],[-111.89,40.77]]
        self.assertTrue(roads.nearby(route, [[[-111.95,40.76],[-111.85,40.76]]]))
        self.assertFalse(roads.nearby(route, [[[-112.1,40.75],[-112.1,40.77]]]))

    def test_construction_window_and_nearby_uncertainty_are_returned(self):
        result = roads.match(candidate(), feeds([event()]), NOW)
        self.assertEqual(result['status'], 'available')
        self.assertEqual(result['items'][0]['timing'], 'published_work_window')
        self.assertIn('does not confirm', result['items'][0]['match'])
        self.assertEqual(result['items'][0]['sourceUpdatedAt'], NOW.isoformat())

    def test_work_outside_departure_window_is_excluded(self):
        later = event(StartDate=int((NOW+timedelta(days=1)).timestamp()))
        ended = event(PlannedEndDate=int((NOW+timedelta(hours=1)).timestamp()))
        result = roads.match(candidate(), feeds([later,ended]), NOW)
        self.assertEqual(result['items'], [])
        self.assertEqual(result['status'], 'no_published_nearby')
        self.assertIn('Missing notices do not mean', result['message'])

    def test_full_closure_is_emphasized_and_future_incident_is_not_current(self):
        result = roads.match(candidate(), feeds([event(IsFullClosure=True)]), NOW)
        self.assertEqual(result['items'][0]['type'], 'closure')
        result = roads.match(candidate(), feeds([event(EventType='accidentsAndIncidents',
            StartDate=int((NOW+timedelta(hours=1)).timestamp()))]), NOW)
        self.assertEqual(result['items'], [])

    def test_current_incident_is_not_presented_as_future_prediction(self):
        result = roads.match(candidate(), feeds([event(EventType='accidentsAndIncidents')]), NOW)
        self.assertEqual(result['items'][0]['timing'], 'current_observation')
        self.assertIn('not forecasts', result['message'])

    def test_duplicate_notices_are_removed(self):
        result = roads.match(candidate(), feeds([event(),event(ID=2)]), NOW)
        self.assertEqual(len(result['items']), 1)

    def test_old_or_unknown_source_times_are_marked_stale(self):
        for update in [None, int((NOW-timedelta(days=2)).timestamp())]:
            result = roads.match(candidate(), feeds([event(LastUpdated=update)]), NOW)
            self.assertEqual(result['status'], 'stale')
            self.assertTrue(result['items'][0]['stale'])

    def test_provider_failure_returns_partial_data_and_explicit_unavailability(self):
        data = feeds([event()]); data['feeds']['weather']['failed'] = True
        result = roads.match(candidate(), data, NOW)
        self.assertEqual(result['status'], 'partial')
        self.assertEqual(len(result['items']), 1)
        result = roads.match(candidate(), {'feeds': {}, 'unavailable': True}, NOW)
        self.assertEqual(result['status'], 'unavailable')

    def test_outside_utah_is_not_covered(self):
        data = candidate(); data['geometry'] = [[[-122.42,37.77],[-122.41,37.78]]]
        self.assertEqual(roads.match(data, feeds([event()]), NOW)['status'], 'not_covered')

    def test_invalid_event_geometry_degrades_coverage_instead_of_claiming_clear(self):
        result = roads.match(candidate(), feeds([event(Latitude=None,Longitude=None)]), NOW)
        self.assertEqual(result['status'], 'partial')


class FeedTests(unittest.TestCase):
    def setUp(self):
        self.s3, self.secret = Mock(), Mock()
        self.s3.get_object.side_effect = ClientError({'Error': {'Code': 'NoSuchKey'}}, 'GetObject')
        self.secret.get_secret_value.return_value = {'SecretString': 'unit-test-key'}
        self.clients = patch('boto3.client', side_effect=lambda service, **_: self.s3 if service == 's3' else self.secret)
        self.clients.start(); self.addCleanup(self.clients.stop)
        self.env = patch.dict(os.environ, {'UPLOAD_BUCKET':'bucket','UDOT_SECRET_NAME':'test/udot'})
        self.env.start(); self.addCleanup(self.env.stop)

    def test_single_fetch_is_durably_gated_across_cold_starts(self):
        with patch.object(udot_feed, 'fetch', return_value={'items': [], 'fetchedAt': NOW.isoformat()}) as fetch:
            result = udot_feed.handler({}, None)
            self.assertEqual(fetch.call_count, 2)
            marker = json.loads(self.s3.put_object.call_args_list[0].kwargs['Body'])
            self.assertEqual(marker['feeds'], {})
            self.assertIn('lastAttempt', marker)
            self.assertNotIn('unit-test-key', json.dumps(result))
            self.s3.get_object.side_effect = None
            self.s3.get_object.return_value = {'Body': io.BytesIO(json.dumps(result).encode())}
            udot_feed.handler({}, None)
            self.assertEqual(fetch.call_count, 2)

    def test_upstream_errors_do_not_leak_credentials_and_still_apply_cooldown(self):
        with patch.object(udot_feed, 'fetch', side_effect=RuntimeError('URL contains unit-test-key')):
            result = udot_feed.handler({}, None)
        self.assertTrue(result['feeds']['events']['failed'])
        self.assertNotIn('unit-test-key', json.dumps(result))
        self.assertEqual(self.s3.put_object.call_count, 2)

    def test_no_provider_calls_when_rate_gate_cannot_be_saved(self):
        self.s3.put_object.side_effect = RuntimeError('Storage unavailable')
        with patch.object(udot_feed, 'fetch') as fetch:
            result = udot_feed.handler({}, None)
            fetch.assert_not_called()
        self.assertTrue(result['unavailable'])

    def test_invalid_feed_response_is_rejected_without_returning_its_body(self):
        response = Mock()
        response.__enter__ = Mock(return_value=response)
        response.__exit__ = Mock(return_value=False)
        response.read.return_value = b'{"error":"unit-test-key invalid"}'
        with patch('urllib.request.urlopen', return_value=response):
            with self.assertRaises(ValueError): udot_feed.fetch('events', 'unit-test-key')


if __name__ == '__main__': unittest.main()
