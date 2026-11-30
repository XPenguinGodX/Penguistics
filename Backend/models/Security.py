"""Atomic per-account quotas, shared across Lambda instances using PostgreSQL."""
from datetime import datetime, timezone
import hashlib

from database.connection import get_db_connection


class RateLimitExceeded(Exception):
    pass


def allow_request(username, action, windows):
    """Consume all windows atomically, or none. windows contains (seconds, limit)."""
    subject = hashlib.sha256(('account\0' + username).encode('utf-8')).hexdigest()
    global_subject = hashlib.sha256(b'global').hexdigest()
    global_daily = {'upload': 200, 'report': 200, 'route': 500}[action]
    now = int(datetime.now(timezone.utc).timestamp())
    conn = get_db_connection()
    cursor = conn.cursor()
    try:
        buckets = [(global_subject, 86400, global_daily)] + [(subject, seconds, limit) for seconds, limit in windows]
        for bucket_subject, seconds, limit in buckets:
            cursor.execute(
                """INSERT INTO request_limits (subject, action, window_seconds, window_start, used)
                VALUES (%s, %s, %s, %s, 1)
                ON CONFLICT (subject, action, window_seconds, window_start)
                DO UPDATE SET used = request_limits.used + 1
                WHERE request_limits.used < %s RETURNING used;""",
                (bucket_subject, action, seconds, now // seconds * seconds, limit))
            if cursor.fetchone() is None:
                raise RateLimitExceeded('Too many requests. Please wait before trying again.')
        conn.commit()
    except Exception:
        conn.rollback()
        raise
    finally:
        cursor.close()


def purge_limits():
    conn = get_db_connection()
    cursor = conn.cursor()
    try:
        cursor.execute("DELETE FROM request_limits WHERE window_start + window_seconds < extract(epoch FROM now()) - 86400;")
        conn.commit()
    except Exception:
        conn.rollback()
        raise
    finally:
        cursor.close()
