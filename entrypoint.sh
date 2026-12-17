#!/usr/bin/env bash
set -euo pipefail

PORT="${PORT:-10000}"
CARRIER_MODE="${CARRIER_MODE:-websocket}"
PING_INTERVAL_MINUTES="${PING_INTERVAL_MINUTES:-13}"

RAW_HOST="${PUBLIC_HOSTNAME:-${RENDER_EXTERNAL_URL:-}}"
RAW_HOST="${RAW_HOST#https://}"
RAW_HOST="${RAW_HOST#http://}"
PUBLIC_HOST="${RAW_HOST%%/*}"
if [ -z "$PUBLIC_HOST" ]; then
  PUBLIC_HOST="localhost"
  echo "[WARN] RENDER_EXTERNAL_URL / PUBLIC_HOSTNAME is not set."
fi

SECRET="${PROXY_SECRET:-}"
if [ -z "$SECRET" ]; then
  SECRET="$(python3 -c 'import secrets; print(secrets.token_hex(16))')"
  echo "[WARN] PROXY_SECRET is not set! Generated a temporary secret for this run."
  echo "[WARN] Set PROXY_SECRET=$SECRET in Render Environment Variables so your link stays permanent across restarts."
fi

# Accept 32-char hex, 34-char dd+hex, or deterministically convert any custom passphrase into 32-char hex
if [[ "$SECRET" =~ ^[0-9a-fA-F]{32}$ ]]; then
  MTPROXY_USER_SECRET="$(echo "$SECRET" | tr '[:upper:]' '[:lower:]')"
  TPROXY_SECRET="$MTPROXY_USER_SECRET"
elif [[ "$SECRET" =~ ^[dD][dD][0-9a-fA-F]{32}$ ]]; then
  TPROXY_SECRET="$(echo "$SECRET" | tr '[:upper:]' '[:lower:]')"
  MTPROXY_USER_SECRET="${TPROXY_SECRET:2}"
else
  MTPROXY_USER_SECRET="$(python3 -c 'import hashlib, sys; print(hashlib.sha256(sys.argv[1].encode("utf-8")).hexdigest()[:32])' "$SECRET")"
  TPROXY_SECRET="$MTPROXY_USER_SECRET"
  echo "[INFO] Converted custom PROXY_SECRET passphrase into 32-char hex secret: $TPROXY_SECRET"
fi

export PUBLIC_HOST_RESOLVED="$PUBLIC_HOST"
export CARRIER_MODE

mkdir -p /etc/tproxy-server /etc/caddy
chmod 0700 /etc/tproxy-server

python3 - "$TPROXY_SECRET" "$MTPROXY_USER_SECRET" <<'PY'
import hashlib, json, os, sys

tproxy_secret = sys.argv[1]
mtproxy_secret = sys.argv[2]
public_host = os.environ["PUBLIC_HOST_RESOLVED"]
carrier_mode = os.environ["CARRIER_MODE"]

token_key = hashlib.sha256(("tproxy-token-key:" + tproxy_secret).encode("utf-8")).digest()
with open("/etc/tproxy-server/token.key", "wb") as f:
    f.write(token_key)
os.chmod("/etc/tproxy-server/token.key", 0o600)

config_data = {
    "public_hostname": public_host,
    "base_path": "",
    "listen": "127.0.0.1:8080",
    "admin_listen": "127.0.0.1:8081",
    "public_dir": "/srv/tproxy-site",
    "token_key_file": "/etc/tproxy-server/token.key",
    "profiles_file": "/etc/tproxy-server/profiles.json",
}
with open("/etc/tproxy-server/config.json", "w", encoding="utf-8") as f:
    json.dump(config_data, f, indent=2)
os.chmod("/etc/tproxy-server/config.json", 0o600)

profiles_data = {
    "profiles": [
        {
            "name": "default",
            "secret": tproxy_secret,
            "backend": "127.0.0.1:2398",
            "carrier_mode": carrier_mode,
        }
    ]
}
with open("/etc/tproxy-server/profiles.json", "w", encoding="utf-8") as f:
    json.dump(profiles_data, f, indent=2)
os.chmod("/etc/tproxy-server/profiles.json", 0o600)

mtproxy_cfg = f'''PORT = 2398
LISTEN_ADDR_IPV4 = "127.0.0.1"
LISTEN_ADDR_IPV6 = ""
TLS_DOMAIN = "www.cloudflare.com"
USERS = {{
    "default": "{mtproxy_secret}",
}}
MODES = {{
    "classic": True,
    "secure": True,
    "tls": False,
}}
'''
with open("/opt/mtprotoproxy/config.py", "w", encoding="utf-8") as f:
    f.write(mtproxy_cfg)
PY

cat > /etc/caddy/Caddyfile <<EOF
{
    auto_https off
    admin off
}

:${PORT} {
    reverse_proxy 127.0.0.1:8080
}
EOF

wait_for_port() {
  local host="$1"
  local port="$2"
  local name="$3"
  python3 - "$host" "$port" "$name" <<'PY'
import socket, sys, time
host, port, name = sys.argv[1], int(sys.argv[2]), sys.argv[3]
for _ in range(40):
    try:
        with socket.create_connection((host, port), timeout=1):
            sys.exit(0)
    except OSError:
        time.sleep(0.25)
print(f"[ERROR] Timed out waiting for {name} on {host}:{port}", file=sys.stderr)
sys.exit(1)
PY
}

echo "[INFO] Starting mtprotoproxy backend on 127.0.0.1:2398..."
(cd /opt/mtprotoproxy && exec python3 mtprotoproxy.py) &
MT_PID=$!
wait_for_port 127.0.0.1 2398 "mtprotoproxy"

echo "[INFO] Starting tproxy-server relay on 127.0.0.1:8080..."
/usr/local/bin/tproxy-server -config /etc/tproxy-server/config.json &
TP_PID=$!
wait_for_port 127.0.0.1 8080 "tproxy-server"

caddy run --config /etc/caddy/Caddyfile --adapter caddyfile &
CADDY_PID=$!

# Render anti-sleep self-ping loop
KEEPALIVE_PID=""
if [ "$PUBLIC_HOST" != "localhost" ]; then
  python3 - "$PUBLIC_HOST" "$PING_INTERVAL_MINUTES" <<'PY' &
import sys, time, urllib.request
host = sys.argv[1]
try:
    minutes = max(1, int(sys.argv[2]))
except ValueError:
    minutes = 13
url = f"https://{host}/"
time.sleep(30)
while True:
    try:
        with urllib.request.urlopen(url, timeout=15) as resp:
            resp.read(64)
    except Exception:
        pass
    time.sleep(minutes * 60)
PY
  KEEPALIVE_PID=$!
fi

echo "============================================================"
echo "Telegram WEB Proxy on Render is READY!"
echo "Host         : ${PUBLIC_HOST}"
echo "Carrier Mode : ${CARRIER_MODE}"
echo "Ping Every   : ${PING_INTERVAL_MINUTES} min"
echo "Secret       : ${TPROXY_SECRET}"
echo "Web Link     : https://t.me/webproxy?server=${PUBLIC_HOST}&secret=${TPROXY_SECRET}"
echo "App Link     : tg://webproxy?server=${PUBLIC_HOST}&secret=${TPROXY_SECRET}"
echo "============================================================"

cleanup() {
  kill "$CADDY_PID" "$TP_PID" "$MT_PID" ${KEEPALIVE_PID:+"$KEEPALIVE_PID"} 2>/dev/null || true
}
trap cleanup EXIT INT TERM

wait -n "$MT_PID" "$TP_PID" "$CADDY_PID"
STATUS=$?
if ! kill -0 "$MT_PID" 2>/dev/null; then
  echo "[ERROR] mtprotoproxy exited with status $STATUS"
elif ! kill -0 "$TP_PID" 2>/dev/null; then
  echo "[ERROR] tproxy-server exited with status $STATUS"
elif ! kill -0 "$CADDY_PID" 2>/dev/null; then
  echo "[ERROR] caddy exited with status $STATUS"
fi
exit 1
