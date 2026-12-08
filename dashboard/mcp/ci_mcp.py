"""Run a Google-authenticated CI log MCP server.

Install with: python -m pip install fastmcp==4.2.7 boto3 redis
Set CI_MCP_GOOGLE_CLIENT_ID and CI_MCP_GOOGLE_CLIENT_SECRET from a Google
Workspace Internal web OAuth app, plus comma-separated CI_MCP_GOOGLE_SUBJECTS
(Google account sub claims) and CI_MCP_LOG_IDS (approved dashboard log IDs).

For local fixtures, set CI_MCP_LOG_DIR to a trusted directory with logs at
<first four characters of log ID>/<log ID>.log.gz. Run python -m dashboard.mcp.ci_mcp.
Use http://127.0.0.1:8000/mcp and register /auth/callback on that same origin.
LOOM_PORT overrides 8000. Local OAuth sessions expire on restart.

Set CI_MCP_ENABLED=1 in ci-dashboard/env for Compose. Register /auth/callback
on the dashboard origin with the existing Google web app. Set CI_MCP_SIGNING_KEY
to a unique high-entropy secret and CI_MCP_CLIENT_REDIRECT_URIS to the
comma-separated callback URLs or loopback patterns allowed for MCP clients.
Deployment inherits the dashboard's Redis and S3 log settings.
"""

import gzip
import io
import os
from pathlib import Path
import re
import secrets
import subprocess
from threading import Lock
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

LOG_ID = re.compile(r"(?:[0-9a-f]{16}|[0-9]{13})")
ANSI_ESCAPE = re.compile(rb"\x1b(?:\[[0-?]*[ -/]*[@-~]|\][^\x07\x1b]*(?:\x07|\x1b\\))")
REDACTOR = Path(__file__).resolve().parents[2] / "internal" / "redact"
MAX_STORED_BYTES = 4 * 1024 * 1024
MAX_LOG_BYTES = 16 * 1024 * 1024
MAX_OUTPUT_BYTES = 24 * 1024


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

    def read(log_id):
        if cache is not None:
            try:
                data = cache.getrange(log_id, 0, MAX_STORED_BYTES)
            except redis.exceptions.RedisError:
                if root is None and archive is None:
                    raise ToolError("Log storage is unavailable.") from None
            else:
                if data:
                    return data

        key = f"{log_id[:4]}/{log_id}.log.gz"
        if root is not None:
            path = (root / key).resolve()
            if path.is_relative_to(root) and path.is_file():
                with path.open("rb") as stream:
                    return stream.read(MAX_STORED_BYTES + 1)
        if archive is not None:
            try:
                response = archive.get_object(Bucket=bucket, Key=log_object_key(log_id))
                with response["Body"] as stream:
                    return stream.read(MAX_STORED_BYTES + 1)
            except ClientError as error:
                if error.response["Error"]["Code"] not in {"NoSuchKey", "404", "NotFound"}:
                    raise
        raise ToolError("Log not found.")

    return read


def render_tail(data, tail_lines):
    if len(data) > MAX_STORED_BYTES:
        raise ToolError("Log exceeds the stored size limit.")
    if data.startswith(b"\x1f\x8b"):
        with gzip.GzipFile(fileobj=io.BytesIO(data)) as stream:
            data = stream.read(MAX_LOG_BYTES + 1)
    if len(data) > MAX_LOG_BYTES:
        raise ToolError("Log exceeds the decompressed size limit.")

    plain = ANSI_ESCAPE.sub(b"", data)
    # Process masks before selecting the tail. A log can declare a mask earlier.
    redacted = subprocess.run(
        [REDACTOR], input=plain, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
        check=True, timeout=5,
    ).stdout
    lines = redacted.removesuffix(b"\n").rsplit(b"\n", tail_lines)
    tail = b"\n".join(lines[-tail_lines:])[-MAX_OUTPUT_BYTES:]
    return tail.decode("utf-8", errors="replace")


def create_server(base_url):
    subjects = allowlist("CI_MCP_GOOGLE_SUBJECTS")
    log_ids = allowlist("CI_MCP_LOG_IDS")
    if any(LOG_ID.fullmatch(log_id) is None for log_id in log_ids):
        raise SystemExit("CI_MCP_LOG_IDS must contain CI run or job IDs.")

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
    read_bytes = create_log_reader(public=public)
    read_slot = Lock()

    @mcp.tool(annotations={"readOnlyHint": True})
    def read_log(log_id: str, tail_lines: Annotated[int, Field(ge=1, le=200)] = 50) -> str:
        """Read the last lines of an approved CI log by its dashboard log ID."""
        token = get_access_token()
        if token is None or token.claims.get("sub") not in subjects:
            raise ToolError("Access denied.")
        if log_id not in log_ids:
            raise ToolError("Log not found.")
        if not read_slot.acquire(blocking=False):
            raise ToolError("Another log read is in progress.")
        try:
            return render_tail(read_bytes(log_id), tail_lines)
        except (BotoCoreError, ClientError, OSError, EOFError, zlib.error, subprocess.SubprocessError):
            raise ToolError("Could not read or redact the CI log.") from None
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
