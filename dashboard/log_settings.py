"""S3 log settings for the dashboard and its MCP reader."""

import os

S3_LOGS_BUCKET = os.getenv("S3_LOGS_BUCKET", "aztec-ci-artifacts")
S3_LOGS_PREFIX = os.getenv("S3_LOGS_PREFIX", "logs")
S3_LOGS_REGION = os.getenv("S3_LOGS_REGION", "us-east-2")


def log_object_key(log_id):
    return f"{S3_LOGS_PREFIX}/{log_id[:4]}/{log_id}.log.gz"
