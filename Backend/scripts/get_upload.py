import json
import logging
import os

import boto3
from botocore.config import Config
from models.Security import allow_request, RateLimitExceeded
from models.Uploads import Uploads, MAX_IMAGE_BYTES
from models.Users import User

s3 = boto3.client('s3', config=Config(signature_version='s3v4'))
logger = logging.getLogger(__name__)
IMAGE_TYPES = {'image/jpeg': '.jpg', 'image/png': '.png', 'image/webp': '.webp'}


def response(code, body):
    return {
        "statusCode": code,
        "headers": {
            "Content-Type": "application/json",
            "Cache-Control": "no-store"
        },
        "body": json.dumps(body)
    }

def handler(event, context):
    claims = event.get('requestContext', {}).get('authorizer', {}).get('jwt', {}).get('claims', {})
    username = claims.get('username') or claims.get('cognito:username')
    if not username:
        return response(401, {'message': 'Please log in before uploading a photo.'})
    query = event.get('queryStringParameters') or {}
    content_type = query.get('contentType', 'image/jpeg')
    if not isinstance(content_type, str) or content_type not in IMAGE_TYPES:
        return response(400, {'message': 'Use image/jpeg, image/png, or image/webp.'})

    bucket = os.environ.get('UPLOAD_BUCKET')
    if not bucket:
        logger.error('UPLOAD_BUCKET is not configured')
        return response(500, {'message': 'Image uploads are not configured.'})

    try:
        if User.get_by_username(username) is None:
            return response(403, {'message': 'Finish setting up your account before uploading.'})
        allow_request(username, 'upload', [(60, 5), (86400, 20)])
        key = Uploads.issue(username, content_type, IMAGE_TYPES[content_type])
        form = s3.generate_presigned_post(
            Bucket=bucket, Key=key,
            Fields={'Content-Type': content_type},
            Conditions=[{'Content-Type': content_type}, ['content-length-range', 1, MAX_IMAGE_BYTES]],
            ExpiresIn=300,
        )
    except RateLimitExceeded as error:
        return response(429, {'message': str(error)})
    except Exception:
        logger.exception('Could not generate an image upload URL')
        return response(503, {'message': 'Image uploads are temporarily unavailable.'})

    return response(200, {
        'url': form['url'],
        'key': key,
        'method': 'POST',
        'fields': form['fields'],
        'maxBytes': MAX_IMAGE_BYTES,
        'expiresIn': 300,
    })
