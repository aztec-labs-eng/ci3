"""Run a Google-authenticated CI log MCP server.

Install with: python -m pip install fastmcp==4.2.7 boto3 redis
Set CI_MCP_GOOGLE_CLIENT_ID and CI_MCP_GOOGLE_CLIENT_SECRET from a Google
Workspace Internal web OAuth app, plus comma-separated CI_MCP_GOOGLE_SUBJECTS
(Google account sub claims).

For local fixtures, set CI_MCP_LOG_DIR to a trusted directory with logs at
<first four characters of log ID>/<log ID>.log.gz. Run python -m dashboard.mcp.ci_mcp.
Use http://127.0.0.1:8000/mcp and register /auth/callback on that same origin.
LOOM_PORT overrides 8000. Local OAuth sessions expire on restart.

Set CI_MCP_ENABLED=1 in ci-dashboard/env for Compose. Register /auth/callback
on the dashboard origin with the existing Google web app. Set CI_MCP_SIGNING_KEY
to a unique high-entropy secret and CI_MCP_CLIENT_REDIRECT_URIS to the
comma-separated callback URLs or loopback patterns allowed for MCP clients.
Deployment inherits the dashboard's Redis and S3 log settings.
Call read_log with a dashboard log ID. Pass next_offset back as offset to
read the next page. A null next_offset means the current end of the log.
"""

from contextlib import closing
import gzip
import io
import os
from pathlib import Path
import re
import secrets
from threading import Lock
from time import monotonic
from typing import Annotated
import zlib

import boto3
from botocore.config import Config
from botocore.exceptions import BotoCoreError, ClientError
from fastmcp import FastMCP
from fastmcp.exceptions import ToolError
from fastmcp.server.auth.providers.google import GoogleProvider
from fastmcp.server.dependencies import get_access_token
from key_value.aio.stores.memory import MemoryStore
from pydantic import Field
import redis

from dashboard.log_settings import S3_LOGS_BUCKET, S3_LOGS_REGION, log_object_key

LOG_ID = re.compile(r"(?:[0-9a-f]{16}|[0-9]{1,32})")
PAGE_CHARS = 6 * 1024  # A page contains at most 24 KiB of UTF-8 text.
REDIS_READ_BYTES = 128 * 1024
PAGE_TIMEOUT_SECONDS = 15


def required_setting(name):
    value = os.environ.get(name, "").strip()
    if not value:
        raise SystemExit(f"Set {name}.")
    return value


def allowlist(name):
    values = {value.strip() for value in required_setting(name).split(",")}
    if "" in values:
        raise SystemExit(f"Remove empty entries from {name}.")
    return values


class RedisLog(io.RawIOBase):
    """Read ranges from a single watched Redis value."""

    def __init__(self, pipeline, key):
        self.pipeline = pipeline
        self.key = key
        self.position = 0

    def readable(self):
        return True

    def readinto(self, buffer):
        data = self.pipeline.getrange(self.key, self.position, self.position + len(buffer) - 1)
        buffer[:len(data)] = data
        self.position += len(data)
        return len(data)


def read_page(stream, offset):
    deadline = monotonic() + PAGE_TIMEOUT_SECONDS
    with gzip.GzipFile(fileobj=stream) as gzip_stream:
        with io.TextIOWrapper(gzip_stream, encoding="utf-8", errors="replace", newline="") as text:
            remaining = offset
            while remaining:
                if monotonic() >= deadline:
                    raise ToolError("Reading this log offset timed out.")
                skipped = text.read(min(remaining, 64 * 1024))
                if not skipped:
                    break
                remaining -= len(skipped)
            page = text.read(PAGE_CHARS + 1)
    next_offset = offset + PAGE_CHARS if len(page) > PAGE_CHARS else None
    return {"text": page[:PAGE_CHARS], "next_offset": next_offset}


def create_log_reader(*, public):
    directory = os.environ.get("CI_MCP_LOG_DIR")
    bucket = S3_LOGS_BUCKET if public and not directory else os.environ.get("S3_LOGS_BUCKET")
    redis_host = os.environ.get("REDIS_HOST")
    redis_url = os.environ.get("CI_MCP_REDIS_URL")
    if directory and bucket:
        raise SystemExit("Choose a local log directory or an S3 bucket.")
    if not (directory or bucket or redis_host or redis_url):
        raise SystemExit("Set CI_MCP_LOG_DIR or configure the dashboard log storage.")

    root = Path(directory).resolve(strict=True) if directory else None
    cache = archive = None
    redis_options = dict(decode_responses=False, socket_connect_timeout=2, socket_timeout=3)
    if redis_url:
        cache = redis.Redis.from_url(redis_url, **redis_options)
    elif redis_host:
        cache = redis.Redis(host=redis_host, port=int(os.getenv("REDIS_PORT", "6379")), **redis_options)
    if bucket:
        archive = boto3.client(
            "s3", region_name=S3_LOGS_REGION,
            config=Config(connect_timeout=2, read_timeout=5, retries={"total_max_attempts": 1}),
        )

    def read(log_id, offset):
        if cache is not None:
            try:
                with cache.pipeline() as pipeline:
                    pipeline.watch(log_id)
                    with io.BufferedReader(RedisLog(pipeline, log_id), REDIS_READ_BYTES) as stream:
                        # Test-cache values are plain log IDs. Log snapshots are gzip.
                        if stream.peek(2).startswith(b"\x1f\x8b"):
                            page = read_page(stream, offset)
                            pipeline.multi()
                            pipeline.execute()
                            return page
            except redis.exceptions.WatchError:
                raise ToolError("The live log changed during this read. Retry the same offset.") from None
            except redis.exceptions.RedisError:
                if root is None and archive is None:
                    raise ToolError("Log storage is unavailable.") from None

        key = f"{log_id[:4]}/{log_id}.log.gz"
        if root is not None:
            path = (root / key).resolve()
            if path.is_relative_to(root) and path.is_file():
                with path.open("rb") as stream:
                    return read_page(stream, offset)
        if archive is not None:
            try:
                response = archive.get_object(Bucket=bucket, Key=log_object_key(log_id))
                with closing(response["Body"]) as stream:
                    return read_page(stream, offset)
            except ClientError as error:
                if error.response["Error"]["Code"] not in {"NoSuchKey", "404", "NotFound"}:
                    raise
        raise ToolError("Log not found.")

    return read


def create_server(base_url):
    subjects = allowlist("CI_MCP_GOOGLE_SUBJECTS")

    public = base_url.startswith("https://")
    if public:
        signing_key = required_setting("CI_MCP_SIGNING_KEY")
        if len(signing_key) < 32:
            raise SystemExit("CI_MCP_SIGNING_KEY must have at least 32 characters.")
        redirects = sorted(allowlist("CI_MCP_CLIENT_REDIRECT_URIS"))
    else:
        signing_key = secrets.token_bytes(32)
        redirects = [
            "http://127.0.0.1:*/callback", "http://127.0.0.1:*/callback/*",
            "http://localhost:*/callback", "http://localhost:*/callback/*",
        ]

    auth = GoogleProvider(
        client_id=required_setting("CI_MCP_GOOGLE_CLIENT_ID"),
        client_secret=required_setting("CI_MCP_GOOGLE_CLIENT_SECRET"),
        base_url=base_url,
        forward_resource=False,
        allowed_client_redirect_uris=redirects,
        client_storage=None if public else MemoryStore(),
        jwt_signing_key=signing_key,
    )
    mcp = FastMCP("CI Dashboard Logs", auth=auth)
    read_page_by_id = create_log_reader(public=public)
    read_slot = Lock()

    @mcp.tool(annotations={"readOnlyHint": True})
    def read_log(log_id: str, offset: Annotated[int, Field(ge=0)] = 0) -> dict[str, str | int | None]:
        """Read a CI log by dashboard ID. Pass next_offset to continue through the log."""
        token = get_access_token()
        if token is None or token.claims.get("sub") not in subjects:
            raise ToolError("Access denied.")
        if LOG_ID.fullmatch(log_id) is None:
            raise ToolError("Invalid log ID.")
        if not read_slot.acquire(blocking=False):
            raise ToolError("Another log read is in progress.")
        try:
            return read_page_by_id(log_id, offset)
        except (BotoCoreError, ClientError, OSError, EOFError, zlib.error):
            raise ToolError("Could not read the CI log.") from None
        finally:
            read_slot.release()

    return mcp


if __name__ == "__main__":
    public_url = os.environ.get("CI_MCP_BASE_URL")
    port = 8080 if public_url else int(os.environ.get("LOOM_PORT") or "8000")
    host = "0.0.0.0" if public_url else "127.0.0.1"
    base_url = public_url or f"http://{host}:{port}"
    create_server(base_url).run(
        transport="http", host=host, port=port, stateless_http=True,
        uvicorn_config={"access_log": False},
    )
