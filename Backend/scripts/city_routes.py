"""Authenticated DB-side route endpoint. Only trusted, city-scoped stops reach the worker."""
import json
import logging
import os

import boto3
from botocore.config import Config
from models.Reports import Report
from models.Security import allow_request, RateLimitExceeded
from scripts.city_reports import calling_staff, request_body, response
from scripts.route_inputs import validate, position, local_area

logger = logging.getLogger(__name__)


def handler(event, context):
    staff, error = calling_staff(event)
    if error:
        return error
    try:
        ids, origin, departures = validate(request_body(event))
    except ValueError as error:
        return response(400, {'message': str(error)})
    try:
        reports = Report.get_city_route_stops(staff.city, staff.state, ids)
        by_id = {report['id']: report for report in reports}
        if set(by_id) != set(ids):
            return response(404, {'message': 'One or more reports are unavailable for routing in your city.'})
        try:
            local_area([origin] + [position(by_id[report_id]) for report_id in ids])
        except ValueError as error:
            return response(400, {'message': str(error)})
        worker = os.environ.get('ROUTING_FUNCTION_NAME')
        if not worker:
            return response(503, {'message': 'Route planning is not configured yet.'})
        allow_request(staff.username, 'route', [(60, 5), (86400, 100)])
        client = boto3.client('lambda', config=Config(
            connect_timeout=2, read_timeout=26, retries={'total_max_attempts': 1}))
        result = client.invoke(FunctionName=worker, InvocationType='RequestResponse',
            Payload=json.dumps({'origin': origin, 'departures': departures,
                                'stops': [by_id[report_id] for report_id in ids]}))
        payload = json.loads(result['Payload'].read())
        if result.get('FunctionError') or not isinstance(payload, dict) or 'candidates' not in payload:
            raise ValueError('Invalid routing worker response')
        return response(200, payload)
    except RateLimitExceeded as error:
        return response(429, {'message': str(error)})
    except Exception:
        logger.exception('Route planning failed')
        return response(503, {'message': 'Could not generate routes. Please try again later.'})
