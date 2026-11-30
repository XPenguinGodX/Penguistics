"""No AWS requests: real signing policies, single-use snapshots, and SQL quota races."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
import base64
import io
import json
import os
from pathlib import Path
import runpy
import sqlite3
import sys
import tempfile
import types
import unittest
from unittest.mock import Mock, patch

import boto3
from botocore.exceptions import ClientError

BACKEND = Path(__file__).resolve().parents[1]
KEY = 'PenguinAlbum/Uploads/11111111-1111-4111-8111-111111111111.jpg'
FINAL_KEY = KEY.replace('/Uploads/', '/Potholes/')


def load_model(name, conn):
    connection = types.ModuleType('database.connection')
    connection.get_db_connection = lambda: conn
    with patch.dict(sys.modules, {'database.connection': connection}):
        return runpy.run_path(str(BACKEND / 'models' / f'{name}.py'))


class SnapshotTests(unittest.TestCase):
    def setUp(self):
        self.conn = Mock()
        self.cursor = self.conn.cursor.return_value
        module = load_model('Uploads', self.conn)
        self.Uploads, self.UploadError = module['Uploads'], module['UploadError']
        self.cursor.fetchone.return_value = ('image/jpeg', False, True)
        self.s3 = Mock()
        self.s3.get_object.return_value = {'Body': io.BytesIO(b'first photo'),
            'ContentLength': 11, 'ContentType': 'image/jpeg'}

    def test_only_the_owner_can_consume_an_issued_ticket(self):
        self.cursor.fetchone.return_value = None
        with self.assertRaises(self.UploadError) as caught:
            self.Uploads.freeze('mallory', KEY, 'bucket', self.s3)
        self.assertEqual(caught.exception.code, 404)
        self.assertEqual(self.cursor.execute.call_args.args[1], (KEY, 'mallory'))
        self.s3.get_object.assert_not_called()
        self.conn.rollback.assert_called_once()

    def test_consumed_and_expired_tickets_cannot_write_or_read_s3(self):
        for consumed, valid in [(True, True), (False, False)]:
            self.cursor.fetchone.return_value = ('image/jpeg', consumed, valid)
            with self.assertRaises(self.UploadError) as caught:
                self.Uploads.freeze('alice', KEY, 'bucket', self.s3)
            self.assertEqual(caught.exception.code, 409)
        self.s3.get_object.assert_not_called()

    def test_snapshot_is_distinct_and_conditionally_created_not_overwritten(self):
        result = self.Uploads.freeze('alice', KEY, 'bucket', self.s3)
        self.assertEqual(result, FINAL_KEY)
        self.s3.put_object.assert_called_once_with(Bucket='bucket', Key=FINAL_KEY,
            Body=b'first photo', ContentType='image/jpeg', IfNoneMatch='*')
        self.conn.commit.assert_called_once()
        self.s3.delete_object.assert_not_called()

    def test_an_existing_frozen_snapshot_survives_a_changed_temporary_upload(self):
        self.s3.put_object.side_effect = ClientError({'Error': {'Code': 'PreconditionFailed'}}, 'PutObject')
        self.assertEqual(self.Uploads.freeze('alice', KEY, 'bucket', self.s3), FINAL_KEY)
        self.conn.commit.assert_called_once()
        self.assertEqual(self.s3.put_object.call_count, 1)

    def test_bad_size_or_content_type_is_not_frozen(self):
        for size, mime in [(10 * 1024 * 1024 + 1, 'image/jpeg'), (0, 'image/jpeg'), (11, 'text/html')]:
            self.s3.get_object.return_value = {'Body': io.BytesIO(b'first photo'),
                'ContentLength': size, 'ContentType': mime}
            with self.assertRaises(self.UploadError):
                self.Uploads.freeze('alice', KEY, 'bucket', self.s3)
        self.s3.put_object.assert_not_called()

    def test_s3_failure_does_not_consume_the_ticket(self):
        self.s3.put_object.side_effect = ClientError({'Error': {'Code': 'AccessDenied'}}, 'PutObject')
        with self.assertRaises(ClientError):
            self.Uploads.freeze('alice', KEY, 'bucket', self.s3)
        self.conn.commit.assert_not_called()
        self.conn.rollback.assert_called_once()


class SigningTests(unittest.TestCase):
    def setUp(self):
        self.s3 = boto3.client('s3', region_name='us-east-1',
            aws_access_key_id='test', aws_secret_access_key='test')
        self.security = types.ModuleType('models.Security')
        self.security.allow_request = Mock()
        self.security.RateLimitExceeded = type('RateLimitExceeded', (Exception,), {})
        uploads = types.ModuleType('models.Uploads')
        uploads.MAX_IMAGE_BYTES = 10 * 1024 * 1024
        uploads.Uploads = Mock()
        uploads.Uploads.issue.return_value = KEY
        users = types.ModuleType('models.Users')
        users.User = Mock()
        with patch.dict(sys.modules, {'models.Security': self.security, 'models.Uploads': uploads,
                                      'models.Users': users}), patch('boto3.client', return_value=self.s3):
            self.handler = runpy.run_path(str(BACKEND / 'scripts/get_upload.py'))['handler']
        self.event = {'requestContext': {'authorizer': {'jwt': {'claims': {'username': 'alice'}}}},
                      'queryStringParameters': {'contentType': 'image/jpeg'}}

    def test_s3_signed_policy_enforces_size_type_exact_key_and_expiry(self):
        with patch.dict(os.environ, {'UPLOAD_BUCKET': 'test-bucket'}):
            result = self.handler(self.event, None)
        self.assertEqual(result['statusCode'], 200)
        body = json.loads(result['body'])
        policy = json.loads(base64.b64decode(body['fields']['policy']))
        self.assertIn(['content-length-range', 1, 10 * 1024 * 1024], policy['conditions'])
        self.assertIn({'Content-Type': 'image/jpeg'}, policy['conditions'])
        self.assertIn({'key': KEY}, policy['conditions'])
        self.assertEqual(body['method'], 'POST')
        self.assertEqual(body['expiresIn'], 300)

    def test_unauthenticated_and_quota_denied_requests_get_no_form(self):
        self.assertEqual(self.handler({}, None)['statusCode'], 401)
        self.security.allow_request.side_effect = self.security.RateLimitExceeded('Wait')
        with patch.dict(os.environ, {'UPLOAD_BUCKET': 'test-bucket'}):
            result = self.handler(self.event, None)
        self.assertEqual(result['statusCode'], 429)
        self.assertNotIn('url', json.loads(result['body']))


class CursorAdapter:
    def __init__(self, cursor): self.cursor = cursor
    def execute(self, sql, params): self.cursor.execute(sql.replace('%s', '?'), params)
    def fetchone(self): return self.cursor.fetchone()
    def close(self): self.cursor.close()


class ConnectionAdapter:
    def __init__(self, conn): self.conn = conn
    def cursor(self): return CursorAdapter(self.conn.cursor())
    def commit(self): self.conn.commit()
    def rollback(self): self.conn.rollback()


class QuotaTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.path = str(Path(self.temp.name) / 'limits.db')
        with closing(sqlite3.connect(self.path)) as conn:
            conn.execute('''CREATE TABLE request_limits (subject TEXT, action TEXT,
                window_seconds INTEGER, window_start INTEGER, used INTEGER,
                PRIMARY KEY (subject, action, window_seconds, window_start))''')
            conn.commit()
        self.module = load_model('Security', None)
        # SQLite exercises the same atomic UPSERT/RETURNING SQL offline. This is
        # a quota regression check, not a substitute for PostgreSQL deployment testing.

    def call(self, username, windows):
        conn = sqlite3.connect(self.path, timeout=10)
        namespace = dict(self.module['allow_request'].__globals__)
        namespace['get_db_connection'] = lambda: ConnectionAdapter(conn)
        function = types.FunctionType(self.module['allow_request'].__code__, namespace)
        try:
            function(username, 'upload', windows)
            return True
        except self.module['RateLimitExceeded']:
            return False
        finally:
            conn.close()

    def test_concurrent_instances_cannot_exceed_account_quota(self):
        with ThreadPoolExecutor(max_workers=8) as pool:
            results = list(pool.map(lambda _: self.call('alice', [(86400, 5)]), range(24)))
        self.assertEqual(sum(results), 5)
        self.assertTrue(self.call('bob', [(86400, 5)]))

    def test_failed_second_window_rolls_back_other_counters(self):
        self.assertTrue(self.call('alice', [(60, 1), (86400, 5)]))
        self.assertFalse(self.call('alice', [(60, 1), (86400, 5)]))
        with closing(sqlite3.connect(self.path)) as conn:
            counts = [row[0] for row in conn.execute('SELECT used FROM request_limits')]
        self.assertEqual(counts, [1, 1, 1])

    def test_global_quota_applies_across_different_accounts(self):
        for index in range(200):
            self.assertTrue(self.call(f'account-{index}', [(86400, 20)]))
        self.assertFalse(self.call('another-account', [(86400, 20)]))


if __name__ == '__main__':
    unittest.main()
