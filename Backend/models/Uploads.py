"""Single-use upload tickets and server-only immutable report snapshots."""
import re
import uuid

from botocore.exceptions import ClientError
from database.connection import get_db_connection

MAX_IMAGE_BYTES = 10 * 1024 * 1024
UPLOAD_PREFIX = 'PenguinAlbum/Uploads/'
PHOTO_PREFIX = 'PenguinAlbum/Potholes/'
UPLOAD_KEY = re.compile(r'PenguinAlbum/Uploads/[0-9a-f-]{36}\.(jpg|png|webp)')


class UploadError(Exception):
    def __init__(self, message, code=400):
        super().__init__(message)
        self.code = code


class Uploads:
    @staticmethod
    def issue(username, content_type, extension):
        key = f'{UPLOAD_PREFIX}{uuid.uuid4()}{extension}'
        conn = get_db_connection()
        cursor = conn.cursor()
        try:
            cursor.execute("""INSERT INTO upload_tickets (image_key, username, content_type, expires_at)
                VALUES (%s, %s, %s, now() + interval '15 minutes');""",
                (key, username, content_type))
            conn.commit()
            return key
        except Exception:
            conn.rollback()
            raise
        finally:
            cursor.close()

    @staticmethod
    def freeze(username, key, bucket, s3):
        """Lock ticket, read one complete S3 object, freeze it, then consume ticket.

        A failed report save after this step requires a fresh upload. A retry of
        freezing after a crash reuses any already-written server-only snapshot.
        Neither clients nor upload-signing credentials can write PHOTO_PREFIX.
        """
        if not isinstance(key, str) or not UPLOAD_KEY.fullmatch(key):
            raise UploadError('Reload the app and upload a fresh photo before submitting.')
        conn = get_db_connection()
        cursor = conn.cursor()
        try:
            cursor.execute("""SELECT content_type, consumed_at IS NOT NULL, expires_at > now()
                FROM upload_tickets WHERE image_key = %s AND username = %s FOR UPDATE;""",
                (key, username))
            row = cursor.fetchone()
            # Missing and someone else's tickets have exactly the same response.
            if row is None:
                raise UploadError('Upload a fresh photo from this account before submitting.', 404)
            content_type, consumed, valid = row
            if consumed or not valid:
                raise UploadError('This upload has expired or was already used. Upload a fresh photo.', 409)
            try:
                obj = s3.get_object(Bucket=bucket, Key=key)
            except ClientError as error:
                if error.response.get('Error', {}).get('Code') in ('NoSuchKey', '404'):
                    raise UploadError('The photo has not finished uploading. Upload it again.') from error
                raise
            body = obj['Body']
            try:
                if obj.get('ContentType') != content_type or not 0 < obj.get('ContentLength', 0) <= MAX_IMAGE_BYTES:
                    raise UploadError('Upload a JPEG, PNG, or WebP image no larger than 10 MB.')
                data = body.read(MAX_IMAGE_BYTES + 1)
            finally:
                body.close()
            if not data or len(data) > MAX_IMAGE_BYTES or len(data) != obj['ContentLength']:
                raise UploadError('The photo must be no larger than 10 MB.')
            final_key = key.replace(UPLOAD_PREFIX, PHOTO_PREFIX, 1)
            try:
                s3.put_object(Bucket=bucket, Key=final_key, Body=data,
                              ContentType=content_type, IfNoneMatch='*')
            except ClientError as error:
                # A previous attempt may have frozen the photo before crashing.
                # Keep that exact snapshot; never overwrite it with new bytes.
                if error.response.get('Error', {}).get('Code') != 'PreconditionFailed':
                    raise
            cursor.execute('UPDATE upload_tickets SET consumed_at = now() WHERE image_key = %s;', (key,))
            conn.commit()
            return final_key
        except Exception:
            conn.rollback()
            raise
        finally:
            cursor.close()

    @staticmethod
    def purge():
        conn = get_db_connection()
        cursor = conn.cursor()
        try:
            cursor.execute("DELETE FROM upload_tickets WHERE expires_at < now() - interval '1 day';")
            conn.commit()
        except Exception:
            conn.rollback()
            raise
        finally:
            cursor.close()
