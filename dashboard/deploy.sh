#!/bin/bash
# Deploy the CI dashboard (rkapp + Caddy TLS) to the ci-dashboard host over SSM.
#
#   ./deploy.sh [commit]    commit of aztec-labs-eng/ci3 to deploy (default: main)
#
# The host builds ci3 at that exact commit and writes both service env files (mode 600)
# from ci-dashboard/env. Deployment checks the app on loopback and login through Caddy.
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
"$(dirname "${BASH_SOURCE[0]}")/../internal/ssm_send_command" "$iid" - <<EOF
set -euo pipefail
export PATH=/snap/bin:\$PATH
dir=/opt/ci3
[ -d \$dir/.git ] || git clone --quiet $REPO \$dir
git -C \$dir fetch --quiet origin $sha
git -C \$dir checkout --quiet --force --detach $sha

# Captured first: the snap aws CLI leaves the file empty when redirected straight into /etc.
env=\$(aws secretsmanager get-secret-value --region us-east-2 --secret-id ci-dashboard/env \
  --query SecretString --output text)
(
  umask 077
  printf '%s\n' "\$env" | awk '/^OAUTH2_PROXY_/ && !/^OAUTH2_PROXY_HTPASSWD_ENTRY=/' > /etc/oauth2-proxy.env.new
  printf '%s\n' "\$env" | awk '!/^OAUTH2_PROXY_/' > /etc/rkapp.env.new
)
for key in CLIENT_ID CLIENT_SECRET COOKIE_SECRET REDIRECT_URL; do
  grep -q "^OAUTH2_PROXY_\$key=." /etc/oauth2-proxy.env.new || {
    echo "ERROR: ci-dashboard/env has no OAUTH2_PROXY_\$key." >&2
    exit 1
  }
done
mv /etc/rkapp.env.new /etc/rkapp.env
mv /etc/oauth2-proxy.env.new /etc/oauth2-proxy.env

cd \$dir/dashboard
docker compose build rkapp
docker compose up -d --no-deps oauth2-proxy
# Load the new Caddy routes before Flask starts trusting the proxy.
docker compose up -d --no-deps --force-recreate caddy
docker compose up -d --no-build --remove-orphans rkapp

http_status() { curl -s -o /dev/null -w '%{http_code}' --max-time 5 "\$@"; }
# Caddy obtains its certificate on first boot, so https can lag the app.
for _ in \$(seq 60); do
  if [ "\$(http_status http://127.0.0.1:8080/)" = 200 ] &&
     [ "\$(http_status --resolve ci.aztec-labs.com:443:127.0.0.1 https://ci.aztec-labs.com/)" = 302 ]; then
    echo "Dashboard up at https://ci.aztec-labs.com (ci3 $sha)"
    exit 0
  fi
  sleep 2
done
echo "ERROR: dashboard not healthy on loopback and via Caddy https." >&2
docker compose logs --tail=30 >&2 || true
exit 1
EOF
