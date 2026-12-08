FROM python:3.12-slim

RUN apt-get update && apt-get install -y --no-install-recommends perl \
    && rm -rf /var/lib/apt/lists/* \
    && pip install --no-cache-dir fastmcp==4.2.7 boto3 redis \
    && install -d -m 0700 -o 10001 -g 10001 /var/lib/ci-mcp /var/lib/ci-mcp/oauth-proxy

ENV FASTMCP_HOME=/var/lib/ci-mcp FASTMCP_CHECK_FOR_UPDATES=off PYTHONDONTWRITEBYTECODE=1
WORKDIR /app
COPY dashboard/log_settings.py dashboard/log_settings.py
COPY dashboard/mcp/ci_mcp.py dashboard/mcp/ci_mcp.py
COPY internal/redact internal/redact
USER 10001:10001
CMD ["python", "-m", "dashboard.mcp.ci_mcp"]
