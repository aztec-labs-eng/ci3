#!/bin/bash
# Deploy the CI dashboard (rkapp + Caddy TLS) to the ci-dashboard host over SSM.
#
#   ./deploy.sh [commit]    commit of aztec-labs-eng/ci3 to deploy (default: main)
#
# The host builds ci3 at that exact commit and writes service env files (mode 600)
# from ci-dashboard/env. Deployment checks the app on loopback and login through Caddy.
# Set CI_LOGS_TRUSTED_IP in the same secret to enable the network-only log listener.
# An environment override lets a local deploy test the listener before setting the secret.
# Set CI_MCP_ENABLED=1 in the same secret to enable MCP. See mcp/ci_mcp.py for the other settings.
set -euo pipefail

REPO=https://github.com/aztec-labs-eng/ci3
export AWS_DEFAULT_REGION=us-east-2

if [ -n "${1:-}" ]; then
  sha=$(git ls-remote "$REPO" "$1" | cut -f1 | head -1)
  sha=${sha:-$1}
else
  sha=$(git ls-remote "$REPO" refs/heads/main | cut -f1)
fi
[[ "$sha" =~ ^[0-9a-f]{40}$ ]] || { echo "ERROR: could not resolve '${1:-main}' to a full commit." >&2; exit 1; }

iid=$(aws ec2 describe-instances \
  --filters Name=tag:Name,Values=ci-dashboard Name=instance-state-name,Values=running \
  --query 'Reservations[].Instances[].InstanceId' --output text)
[[ "$iid" =~ ^i-[0-9a-f]+$ ]] || { echo "ERROR: expected one running ci-dashboard instance, got '$iid'." >&2; exit 1; }

echo "Deploying ci3 $sha to $iid..."
{
  printf 'REPO=%q\nsha=%q\ntrusted_logs_ip=%q\n' "$REPO" "$sha" "${CI_LOGS_TRUSTED_IP:-}"
  cat <<'REMOTE'
set -euo pipefail
export PATH=/snap/bin:$PATH
dir=/opt/ci3
dashboard_host=ci.aztec-labs.com
[ -d $dir/.git ] || git clone --quiet $REPO $dir
git -C $dir fetch --quiet origin $sha
git -C $dir checkout --quiet --force --detach $sha

# Captured first: the snap aws CLI leaves the file empty when redirected straight into /etc.
env=$(aws secretsmanager get-secret-value --region us-east-2 --secret-id ci-dashboard/env \
  --query SecretString --output text)
CI_MCP_ENABLED=$(printf '%s\n' "$env" | sed -n 's/^CI_MCP_ENABLED=//p')
case "$CI_MCP_ENABLED" in
  ''|0) CI_MCP_ENABLED=0 ;;
  1) ;;
  *) echo "ERROR: CI_MCP_ENABLED must be 0 or 1." >&2; exit 1 ;;
esac
export CI_MCP_ENABLED
CI_LOGS_TRUSTED_IP=${trusted_logs_ip:-$(printf '%s\n' "$env" | sed -n 's/^CI_LOGS_TRUSTED_IP=//p')}
if [ -n "$CI_LOGS_TRUSTED_IP" ] &&
   ! python3 -c 'import ipaddress, sys; ipaddress.IPv4Address(sys.argv[1])' "$CI_LOGS_TRUSTED_IP" 2>/dev/null; then
  echo "ERROR: CI_LOGS_TRUSTED_IP must be a single IPv4 address." >&2
  exit 1
fi
export CI_LOGS_TRUSTED_IP
(
  umask 077
  printf '%s\n' "$env" | awk '/^OAUTH2_PROXY_/ && !/^OAUTH2_PROXY_HTPASSWD_ENTRY=/' > /etc/oauth2-proxy.env.new
  printf '%s\n' "$env" | awk '!/^(OAUTH2_PROXY_|CI_MCP_)/' > /etc/rkapp.env.new
  if [ "$CI_MCP_ENABLED" = 1 ]; then
    awk '/^(REDIS_(HOST|PORT)|S3_LOGS_(BUCKET|PREFIX|REGION))=/' /etc/rkapp.env.new
    printf '%s\n' "$env" | awk '/^CI_MCP_/ && !/^CI_MCP_(BASE_URL|GOOGLE_CLIENT_ID|GOOGLE_CLIENT_SECRET)=/'
    sed -n -e '/^OAUTH2_PROXY_EMAIL_DOMAINS=/p' \
      -e 's/^OAUTH2_PROXY_CLIENT_ID=/CI_MCP_GOOGLE_CLIENT_ID=/p' \
      -e 's/^OAUTH2_PROXY_CLIENT_SECRET=/CI_MCP_GOOGLE_CLIENT_SECRET=/p' /etc/oauth2-proxy.env.new
    printf 'CI_MCP_BASE_URL=https://%s\n' "$dashboard_host"
  fi > /etc/ci-mcp.env.new
)
for key in CLIENT_ID CLIENT_SECRET COOKIE_SECRET REDIRECT_URL; do
  grep -q "^OAUTH2_PROXY_$key=." /etc/oauth2-proxy.env.new || {
    echo "ERROR: ci-dashboard/env has no OAUTH2_PROXY_$key." >&2
    exit 1
  }
done
mv /etc/ci-mcp.env.new /etc/ci-mcp.env
mv /etc/rkapp.env.new /etc/rkapp.env
mv /etc/oauth2-proxy.env.new /etc/oauth2-proxy.env

cd $dir/dashboard
compose=(docker compose)
docker compose build rkapp
if [ "$CI_MCP_ENABLED" = 1 ]; then
  compose+=(--profile mcp)
  "${compose[@]}" build ci-mcp
  "${compose[@]}" up -d --no-deps --no-build --wait --wait-timeout 45 ci-mcp
fi
"${compose[@]}" up -d --no-deps oauth2-proxy
# Load the new Caddy routes before Flask starts trusting the proxy.
"${compose[@]}" up -d --no-deps --force-recreate caddy
"${compose[@]}" up -d --no-build --remove-orphans rkapp
if [ "$CI_MCP_ENABLED" = 0 ]; then
  docker compose --profile mcp stop ci-mcp
fi

http_status() { curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$@"; }
mcp_ready() {
  [ "$CI_MCP_ENABLED" = 0 ] || {
    [ "$(http_status --resolve "$dashboard_host:443:127.0.0.1" "https://$dashboard_host/.well-known/oauth-protected-resource/mcp")" = 200 ] &&
    [ "$(http_status --resolve "$dashboard_host:443:127.0.0.1" --data '{}' "https://$dashboard_host/mcp")" = 401 ]
  }
}
# Caddy obtains its certificate on first boot, so https can lag the app.
for _ in $(seq 60); do
  if [ "$(http_status http://127.0.0.1:8080/)" = 200 ] &&
     [ "$(http_status --resolve "$dashboard_host:443:127.0.0.1" "https://$dashboard_host/")" = 302 ] && mcp_ready; then
    echo "Dashboard up at https://$dashboard_host (ci3 $sha)"
    exit 0
  fi
  sleep 2
done
echo "ERROR: dashboard or MCP service failed its readiness check." >&2
"${compose[@]}" logs --tail=30 >&2 || true
exit 1
REMOTE
} | "$(dirname "${BASH_SOURCE[0]}")/../internal/ssm_send_command" "$iid" -
