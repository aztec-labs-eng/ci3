"""Read CI logs from Redis or the configured archive."""

from contextlib import closing
import gzip
import os
import re

from botocore.exceptions import ClientError

S3_LOGS_BUCKET = os.getenv("S3_LOGS_BUCKET", "aztec-ci-artifacts")
S3_LOGS_PREFIX = os.getenv("S3_LOGS_PREFIX", "logs")
S3_LOGS_REGION = os.getenv("S3_LOGS_REGION", "us-east-2")
GZIP_MAGIC = b"\x1f\x8b"
LOG_ID = re.compile(r"(?:[0-9a-f]{16}|[0-9]{1,32})")


def log_file_path(log_id):
    return f"{log_id[:4]}/{log_id}.log.gz"


def log_object_key(log_id):
    return f"{S3_LOGS_PREFIX}/{log_file_path(log_id)}"


def open_log_text(stream, *, errors="replace"):
    return gzip.open(stream, "rt", encoding="utf-8", errors=errors, newline="")


def read_stored_log(log_id, *, read_cached, read_text, archive, bucket, directory=None):
    """Read a live log first, then a local fixture or S3 archive."""
    cached = read_cached(log_id, read_text)
    if cached is not None:
        return cached

    if directory is not None:
        path = (directory / log_file_path(log_id)).resolve()
        if path.is_relative_to(directory) and path.is_file():
            with path.open("rb") as stream, open_log_text(stream) as log:
                return read_text(log)

    if archive is not None:
        try:
            response = archive.get_object(Bucket=bucket, Key=log_object_key(log_id))
        except ClientError as error:
            if error.response["Error"]["Code"] not in {"NoSuchKey", "404", "NotFound"}:
                raise
        else:
            with closing(response["Body"]) as stream, open_log_text(stream) as log:
                return read_text(log)

    return None
