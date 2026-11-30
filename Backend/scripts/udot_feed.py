"""Private single-concurrency UDOT fetcher. Never log keys, URLs, or HTTP exceptions.

A durable last-attempt marker limits this key to two feed requests per minute,
even after Lambda cold starts or upstream failures. Only public feed data is cached.
"""
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
import json
import os
import urllib.parse
import urllib.request

import boto3
from botocore.config import Config
from botocore.exceptions import ClientError

CACHE_KEY = 'PenguinSystem/Udot/current.json'
MAX_BYTES = 3 * 1024 * 1024
PATHS = {'events': '/api/v2/get/event', 'weather': '/api/v3/get/roadconditions'}
EVENT_FIELDS = ('ID', 'RoadwayName', 'DirectionOfTravel', 'Description', 'LastUpdated',
    'StartDate', 'PlannedEndDate', 'Latitude', 'Longitude', 'LatitudeSecondary',
    'LongitudeSecondary', 'EventType', 'IsFullClosure', 'EncodedPolyline',
    'Recurrence', 'RecurrenceSchedules', 'Location')
WEATHER_FIELDS = ('Id', 'RoadwayName', 'RoadCondition', 'WeatherCondition',
                  'Restriction', 'EncodedPolyline', 'LastUpdated')


def fetch(name, key):
    # The URL is deliberately neither returned nor logged (the provider requires
    # a query-string credential). Redirects are not needed by these HTTPS endpoints.
    url = 'https://www.udottraffic.utah.gov' + PATHS[name] + '?' + urllib.parse.urlencode({'key': key, 'format': 'json'})
    with urllib.request.urlopen(url, timeout=2) as response:
        data = response.read(MAX_BYTES + 1)
    if len(data) > MAX_BYTES:
        raise ValueError('Feed too large')
    records = json.loads(data)
    if not isinstance(records, list):
        raise ValueError('Unexpected feed response')
    fields = EVENT_FIELDS if name == 'events' else WEATHER_FIELDS
    selected = [{field: record.get(field) for field in fields}
                for record in records[:2000] if isinstance(record, dict)]
    return {'items': selected, 'fetchedAt': datetime.now(timezone.utc).isoformat(),
            'failed': False, 'incomplete': len(records) > 2000 or len(selected) != len(records)}


def handler(event, context):
    config = Config(connect_timeout=1, read_timeout=2, retries={'total_max_attempts': 1})
    s3 = boto3.client('s3', config=config)
    bucket = os.environ['UPLOAD_BUCKET']
    cache = {'feeds': {}}
    try:
        obj = s3.get_object(Bucket=bucket, Key=CACHE_KEY)
        body = obj['Body']
        try:
            data = body.read(MAX_BYTES + 1)
        finally:
            body.close()
        if len(data) > MAX_BYTES:
            raise ValueError('Cache too large')
        cache = json.loads(data)
        if not isinstance(cache, dict) or not isinstance(cache.get('feeds'), dict):
            raise ValueError('Invalid cache')
    except ClientError as error:
        if error.response.get('Error', {}).get('Code') != 'NoSuchKey':
            return {'feeds': {}, 'unavailable': True}
    except Exception:
        return {'feeds': {}, 'unavailable': True}
    now = datetime.now(timezone.utc)
    try:
        last = datetime.fromisoformat(cache.get('lastAttempt', ''))
        if (now - last).total_seconds() < 60:
            return cache
    except (ValueError, TypeError):
        pass
    cache['lastAttempt'] = now.isoformat()

    def save():
        data = json.dumps(cache).encode('utf-8')
        while len(data) > MAX_BYTES:
            if not any(feed.get('items') for feed in cache['feeds'].values()):
                raise ValueError('Cache too large')
            for feed in cache['feeds'].values():
                feed['items'] = feed.get('items', [])[:len(feed.get('items', []))//2]
                feed['incomplete'] = True
            data = json.dumps(cache).encode('utf-8')
        s3.put_object(Bucket=bucket, Key=CACHE_KEY, Body=data,
                      ContentType='application/json', ServerSideEncryption='AES256')

    try:
        # Commit the attempt BEFORE external requests. If the Lambda dies, a new
        # container will still honor the sixty-second provider cooldown.
        save()
        secret = boto3.client('secretsmanager', config=config).get_secret_value(
            SecretId=os.environ['UDOT_SECRET_NAME'])['SecretString'].strip()
        if not secret:
            raise ValueError('Missing credential')
        def load(name):
            try:
                return name, fetch(name, secret)
            except Exception:
                return name, {**cache['feeds'].get(name, {}), 'failed': True}
        with ThreadPoolExecutor(max_workers=2) as executor:
            for name, result in executor.map(load, PATHS):
                cache['feeds'][name] = result
        save()
    except Exception:
        # Old observations may still be useful, but are explicitly degraded.
        # Do not attach exception strings; HTTP exceptions can contain the key.
        return {**cache, 'unavailable': True}
    return cache
