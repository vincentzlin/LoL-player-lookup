#!/usr/bin/env bash
# Deploy LoL-player-lookup on the Loltest EC2 host. Run as root (e.g. via SSM Run Command).
#
#   BRANCH=main bash deploy.sh            # update code + restart (data untouched)
#   LOAD_DATA=1 bash deploy.sh            # also REPLACE the RDS table from the S3 snapshot
#
# The database URL comes from the SSM SecureString /lolperformance/DATABASE_URL and is
# written to a root-only env file; it is never printed.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
export HOME=${HOME:-/root}

REGION=${REGION:-ap-southeast-2}
BUCKET=${BUCKET:-lolperformance-media-928097906455}
BRANCH=${BRANCH:-main}
LOAD_DATA=${LOAD_DATA:-0}
RATE_LIMIT_PER_MIN=${RATE_LIMIT_PER_MIN:-300}
APP_DIR=/opt/lolperformance
REPO=https://github.com/vincentzlin/LoL-player-lookup.git
APP_USER=lolapp          # system user: no login shell, no sudo

echo "== packages"
apt-get update -y -qq >/dev/null
apt-get install -y -qq git python3-venv python3-pip curl >/dev/null
export PATH=/snap/bin:/usr/local/bin:$PATH
command -v aws >/dev/null || snap install aws-cli --classic

echo "== app user"
id "$APP_USER" >/dev/null 2>&1 ||
  useradd --system --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin "$APP_USER"

echo "== code ($BRANCH)"
git config --global --get-all safe.directory | grep -qx "$APP_DIR" ||
  git config --global --add safe.directory "$APP_DIR"
if [ -d "$APP_DIR/.git" ]; then
  git -C "$APP_DIR" fetch -q origin "$BRANCH"
  # -f: the checkout is deploy-owned, so discard any local edits (e.g. old patches).
  git -C "$APP_DIR" checkout -q -f -B "$BRANCH" "origin/$BRANCH"
  git -C "$APP_DIR" reset -q --hard "origin/$BRANCH"
  git -C "$APP_DIR" clean -q -fd -e data/ -e .venv/
else
  git clone -q --branch "$BRANCH" "$REPO" "$APP_DIR"
fi
git -C "$APP_DIR" log --oneline -1

echo "== python env"
[ -x "$APP_DIR/.venv/bin/python" ] || python3 -m venv "$APP_DIR/.venv"
"$APP_DIR/.venv/bin/pip" install -q --upgrade pip
"$APP_DIR/.venv/bin/pip" install -q -r "$APP_DIR/requirements.txt"
# Code and venv belong to root; the app user can read and run them but not change them.
chown -R root:root "$APP_DIR"
chmod -R go-w "$APP_DIR"

echo "== env file"
DBURL=$(aws ssm get-parameter --region "$REGION" --name /lolperformance/DATABASE_URL \
        --with-decryption --query Parameter.Value --output text)
install -m 600 -o root -g root /dev/null /etc/lolperformance.env
cat > /etc/lolperformance.env <<EOF
DATABASE_URL=$DBURL
HOST=0.0.0.0
PORT=8000
RELOAD=0
API_DOCS=0
TRUST_PROXY=1
RATE_LIMIT_PER_MIN=$RATE_LIMIT_PER_MIN
EOF
unset DBURL

if [ "$LOAD_DATA" = "1" ]; then
  echo "== load RDS from the S3 snapshot (replaces the table)"
  mkdir -p "$APP_DIR/data"
  aws s3 cp --region "$REGION" "s3://$BUCKET/datasets/lol_performance.db" \
    "$APP_DIR/data/source.db" --only-show-errors
  ( set -a; . /etc/lolperformance.env; set +a; cd "$APP_DIR"
    "$APP_DIR/.venv/bin/python" -m backend.copy_to_db --source data/source.db )
fi

echo "== systemd service"
cat > /etc/systemd/system/lolperformance.service <<EOF
[Unit]
Description=LoL Pro Player Stats (FastAPI)
After=network-online.target
Wants=network-online.target

[Service]
User=$APP_USER
Group=$APP_USER
WorkingDirectory=$APP_DIR
EnvironmentFile=/etc/lolperformance.env
ExecStart=$APP_DIR/.venv/bin/python run.py
Restart=on-failure
RestartSec=5
# Sandboxing: the app only needs to read its code and talk to RDS + Data Dragon.
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectKernelLogs=yes
ProtectControlGroups=yes
ProtectClock=yes
ProtectHostname=yes
RestrictSUIDSGID=yes
RestrictNamespaces=yes
RestrictRealtime=yes
LockPersonality=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
SystemCallArchitectures=native
CapabilityBoundingSet=
UMask=0077

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable lolperformance.service >/dev/null
systemctl restart lolperformance.service

echo "== smoke test"
for _ in $(seq 1 30); do
  curl -fsS http://127.0.0.1:8000/api/players >/dev/null 2>&1 && break
  sleep 2
done
curl -fsS http://127.0.0.1:8000/api/players; echo
curl -fsS -o /dev/null -w "index.html HTTP %{http_code}\n" http://127.0.0.1:8000/
curl -sS -o /dev/null -w "/docs HTTP %{http_code} (expect 404)\n" http://127.0.0.1:8000/docs
echo "service user: $(ps -o user= -C python | sort -u | tr '\n' ' ')"
systemctl is-active lolperformance.service
