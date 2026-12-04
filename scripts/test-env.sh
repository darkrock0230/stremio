#!/bin/bash
set -e

echo "============================================"
echo "  Initializing test environment"
echo "============================================"

# Start background pre-pulling of Docker images immediately (parallel download over gigabit network)
echo "Pre-fetching docker images in background..."
docker pull -q redis:alpine >/dev/null 2>&1 &
docker pull -q mhdzumair/mediaflow-proxy:latest >/dev/null 2>&1 &
docker pull -q henrygd/beszel-agent:alpine >/dev/null 2>&1 &

# Install runtime dependencies (only if missing)
export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a
ulimit -n 65535 2>/dev/null || true
if ! command -v ffmpeg >/dev/null 2>&1; then
  echo "Installing ffmpeg..."
  sudo mkdir -p /etc/needrestart/conf.d 2>/dev/null || true
  echo "\$nrconf{restart} = 'a';" | sudo tee /etc/needrestart/conf.d/no-prompt.conf >/dev/null 2>&1 || true
  sudo rm -f /etc/apt/sources.list.d/google-chrome.list /etc/apt/sources.list.d/chrome.list 2>/dev/null || true
  sudo apt-get update -o Acquire::Retries=3 -qq || true
  sudo -E DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a apt-get install -y --no-install-recommends -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" ffmpeg 2>/dev/null || true
else
  echo "FFmpeg is already installed. Skipping apt update/install."
fi

# Configure streaming engine for E2E tests
echo "Setting up streaming engine..."
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
mkdir -p /home/runner/stremio
cd /home/runner/stremio
echo "Resolving latest engine version..."

# Resolve the latest available server version with fast-path check
DEFAULT_SERVER="https://dl.strem.io/server/v4.20.16/desktop/server.js"
KNOWN_LATEST="https://dl.strem.io/server/v4.22.6/desktop/server.js"
LATEST_SERVER=""

if curl --output /dev/null --silent --head --fail --connect-timeout 2 "$KNOWN_LATEST"; then
  LATEST_SERVER="$KNOWN_LATEST"
  echo "  Resolved latest engine: v4.22.6"
else
  BASELINE_URL=$(curl -s --connect-timeout 3 https://raw.githubusercontent.com/Stremio/stremio-shell/master/server-url.txt || true)
  BASE_MINOR=$(echo "$BASELINE_URL" | grep -oP 'v4\.\K[0-9]+' || echo "22")
  CEILING=$((BASE_MINOR + 2))
  for (( MINOR=CEILING; MINOR>=BASE_MINOR; MINOR-- )); do
    for PATCH in {6..0}; do
      URL="https://dl.strem.io/server/v4.${MINOR}.${PATCH}/desktop/server.js"
      if curl --output /dev/null --silent --head --fail --connect-timeout 1 --max-time 2 "$URL"; then
        LATEST_SERVER="$URL"
        echo "  Resolved: v4.${MINOR}.${PATCH}"
        break 2
      fi
    done
  done
fi

if [ -z "$LATEST_SERVER" ]; then
  LATEST_SERVER="${BASELINE_URL:-$DEFAULT_SERVER}"
  echo "  Using baseline version: $LATEST_SERVER"
fi

curl -fsSL --retry 3 --connect-timeout 5 -o server.js "$LATEST_SERVER" || wget -qO server.js "$DEFAULT_SERVER" || true
if [ ! -s server.js ]; then
  echo "Warning: Retrying server.js download with curl..."
  curl -fsSL -o server.js "$DEFAULT_SERVER" || true
fi

echo "Configuring engine endpoints..."
sed -i -E 's/enginefs\.baseUrl\s*=\s*.*/enginefs.baseUrl = "https:\/\/stremio.avkstream.qzz.io";/g' server.js

echo "Hyper-tuning engine parameters for maximum line speed and zero latency..."
python3 - << 'PY_TUNER'
import re

with open("server.js", "r", encoding="utf-8") as f:
    code = f.read()

# 1. Stream & engine timeouts (comma-safe without trailing semicolons)
code = re.sub(r'STREAM_TIMEOUT\s*=\s*[0-9eE.]*', 'STREAM_TIMEOUT = 60000', code)
code = re.sub(r'ENGINE_TIMEOUT\s*=\s*[0-9eE.]*', 'ENGINE_TIMEOUT = 300000', code)

# 2. Swarm discovery capacity (peerSearch: min 100, max 400 peers)
code = re.sub(r'max:\s*(150|200|250)', 'max: 400', code)
code = re.sub(r'min:\s*40', 'min: 100', code)

# 3. Parallel piece burst window for instant seeking (32MB window: 8 to 16 pieces)
old_crit = 'this._critical = 0 | Math.min(1048576 / pieceLength, 4)'
new_crit = 'this._critical = Math.max(8, Math.min(16, Math.ceil(33554432 / pieceLength)))'
code = code.replace(old_crit, new_crit)

# 4. Uncapped burst flood (100MB flood on start to prevent 500ms debounce pauses)
code = re.sub(r'flood:\s*0,', 'flood: 104857600,', code)

# 5. Preserve adaptive pipelined requests curve (50 requests for 1 peer -> 44 for 2 -> 5 for 30+ peers)
# Hardcoding a flat number slows 1-2 peer swarms and chokes slow residential peers under 35+ queued blocks.

# 6. Balanced hotswap threshold (only deprioritizes peers crawling under 64 KB/s instead of dropping 100-250 KB/s peers)
code = code.replace('SPEED_THRESHOLD = 3 * piece.BLOCK_SIZE', 'SPEED_THRESHOLD = 4 * piece.BLOCK_SIZE')

# 7. Asynchronous SSD read concurrency (bagpipe 2 -> 8)
code = code.replace('this._readpipe = new bagpipe(2)', 'this._readpipe = new bagpipe(8)')

# 8. Enable 512MB in-memory LRU piece cache per torrent (keeps active pieces in RAM while persisting to 64GB SSD)
code = code.replace('virtual: !0,', 'virtual: !0, storageMemoryCache: 536870912,', 1)

# 9. Merge default UDP/HTTP trackers + DHT with addon trackers instead of discarding built-in trackers
code = code.replace('sources: trackers', 'sources: Array.from(new Set(trackers.concat(defaults.peerSearch.sources || [])))', 1)

# 10. Disable Nagle algorithm on streaming HTTP sockets (comma-safe inside minified expression)
code = code.replace(
    'res.setHeader("Cache-Control", "max-age=0, no-cache")',
    '(res.socket && res.socket.setNoDelay && res.socket.setNoDelay(!0), res.setHeader("X-Accel-Buffering", "no"), res.setHeader("Cache-Control", "max-age=0, no-cache"))'
)

# 11. Short-circuit /device-info GPU probes on CPU-only cloud runner (instant response, prevents ffmpeg probe storms)
code = code.replace('hwAccelProfiler(port, onHardwareAcceleration)', 'onHardwareAcceleration(!1)', 1)

with open("server.js", "w", encoding="utf-8") as f:
    f.write(code)
print("Engine core hyper-tuned successfully!")
PY_TUNER

echo "Configuring runtime settings for balanced SSD caching + RAM sliding window..."
mkdir -p ~/.stremio-server/stremio-cache
cat << 'SETTINGS_EOF' > ~/.stremio-server/server-settings.json
{
  "cacheRoot": "/home/runner/.stremio-server",
  "cacheSize": 68719476736,
  "btMaxConnections": 400,
  "btHandshakeTimeout": 10000,
  "btRequestTimeout": 8000,
  "btConnectionTimeout": 8000,
  "btDownloadSpeedSoftLimit": 9007199254740991,
  "btDownloadSpeedHardLimit": 9007199254740991,
  "btMinPeersForStable": 3
}
SETTINGS_EOF

echo "Installing lifecycle and monitoring scripts..."
cp "$SCRIPT_DIR/service-runner.sh" /home/runner/stremio/
cp "$SCRIPT_DIR/recycle-service.sh" /home/runner/stremio/
cp "$SCRIPT_DIR/resource-monitor.sh" /home/runner/stremio/
chmod +x /home/runner/stremio/*.sh

echo "Cleaning up stale processes..."
pkill -f "service-runner.sh" 2>/dev/null || true
pkill -f "resource-monitor.sh" 2>/dev/null || true
pkill -f "node server.js" 2>/dev/null || true
pkill -f "log_server.js" 2>/dev/null || true

echo "Starting service runner and resource monitor..."
nohup /home/runner/stremio/service-runner.sh > /dev/null 2>&1 &
nohup /home/runner/stremio/resource-monitor.sh > /dev/null 2>&1 &

# Dynamic fast check for engine readiness
for i in {1..20}; do
  if curl -s -m 1 http://127.0.0.1:11470/settings >/dev/null 2>&1; then
    echo "  Streaming engine online."
    break
  fi
  sleep 0.25
done

# Optimize Linux TCP stack and congestion control for maximum streaming throughput
echo "Tuning network stack for high-throughput streaming..."
sudo sysctl -w net.core.rmem_max=16777216 2>/dev/null || true
sudo sysctl -w net.core.wmem_max=16777216 2>/dev/null || true
sudo sysctl -w net.ipv4.tcp_rmem="4096 87380 16777216" 2>/dev/null || true
sudo sysctl -w net.ipv4.tcp_wmem="4096 65536 16777216" 2>/dev/null || true
sudo sysctl -w net.core.netdev_max_backlog=16384 2>/dev/null || true
sudo sysctl -w net.core.somaxconn=8192 2>/dev/null || true
sudo sysctl -w net.ipv4.tcp_max_syn_backlog=8192 2>/dev/null || true
sudo sysctl -w net.ipv4.tcp_tw_reuse=1 2>/dev/null || true
sudo sysctl -w net.ipv4.tcp_fin_timeout=15 2>/dev/null || true
sudo sysctl -w net.ipv4.tcp_slow_start_after_idle=0 2>/dev/null || true
sudo sysctl -w net.ipv4.tcp_fastopen=3 2>/dev/null || true
sudo sysctl -w net.ipv4.ip_local_port_range="1024 65535" 2>/dev/null || true
sudo modprobe tcp_bbr 2>/dev/null || true
sudo sysctl -w net.core.default_qdisc=fq 2>/dev/null || true
sudo sysctl -w net.ipv4.tcp_congestion_control=bbr 2>/dev/null || true

# Start local high-speed Redis container (1GB RAM LRU cache, persistence disabled for zero disk stall)
echo "Starting Redis cache for media proxy..."
docker network create mediaflow-net 2>/dev/null || true
docker rm -f mediaflow-redis 2>/dev/null || true
docker run -d --restart always --name mediaflow-redis --network mediaflow-net -p 6379:6379 \
  redis:alpine redis-server --maxmemory 1024mb --maxmemory-policy allkeys-lru --save "" || true

# Start media proxy service (6 Gunicorn/Uvicorn workers across 4 vCPUs + deeper HLS/DASH prebuffer + Redis)
echo "Starting media proxy..."
docker rm -f mediaflow 2>/dev/null || true
docker run -d --restart always --name mediaflow --network mediaflow-net -p 8888:8888 \
  -e API_PASSWORD="${MEDIAFLOW_PASS}" \
  -e GUNICORN_WORKERS=6 \
  -e REDIS_URL="redis://mediaflow-redis:6379" \
  -e HLS_PREBUFFER_SEGMENTS=10 \
  -e HLS_PREBUFFER_CACHE_SIZE=100 \
  -e DASH_PREBUFFER_SEGMENTS=10 \
  -e DASH_PREBUFFER_CACHE_SIZE=100 \
  -e DASH_PREFETCH_MAX_CONCURRENT=2 \
  -e TRANSCODE_VIDEO_PRESET=veryfast \
  -e FORWARDED_ALLOW_IPS=* \
  -e DISABLE_DOCS=true \
  mhdzumair/mediaflow-proxy:latest || true

# Start monitoring agent (Beszel)
echo "============================================"
echo "  Configuring Beszel monitoring agent"
echo "============================================"

# Sanitize Hub URL (strip whitespace and trailing slashes)
CLEAN_HUB_URL="${BESZEL_HUB_URL:-https://beszel-60o8.onrender.com}"
CLEAN_HUB_URL=$(echo "$CLEAN_HUB_URL" | tr -d '\r' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e 's:/*$::')
if [[ "$CLEAN_HUB_URL" != http://* && "$CLEAN_HUB_URL" != https://* ]]; then
  CLEAN_HUB_URL="https://${CLEAN_HUB_URL}"
fi

CLEAN_KEY=$(echo "$BESZEL_KEY" | tr -d '\r' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
CLEAN_TOKEN=$(echo "$BESZEL_TOKEN" | tr -d '\r' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')

echo "Beszel Hub URL    : ${CLEAN_HUB_URL}"
if [ -n "$CLEAN_KEY" ]; then
  echo "Beszel Public Key : Configured (${CLEAN_KEY:0:16}...)"
else
  echo "WARNING: BESZEL_KEY is empty! Please verify repository Secrets/Variables."
fi

if [ -n "$CLEAN_TOKEN" ]; then
  echo "Beszel Token      : Configured (${CLEAN_TOKEN:0:8}...)"
else
  echo "WARNING: BESZEL_TOKEN is empty! Please verify repository Secrets/Variables."
fi

# Pre-warm Render web service endpoint (free-tier wake up)
echo "Testing/pre-warming Beszel Hub endpoint..."
curl -s -m 12 -o /dev/null "${CLEAN_HUB_URL}" 2>/dev/null || true

# Manage persistent fingerprint across ephemeral runners
mkdir -p /home/runner/beszel_agent_data
if [ -n "$BESZEL_FINGERPRINT" ]; then
  FP=$(echo "$BESZEL_FINGERPRINT" | tr -d '\r' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
  echo "Using configured BESZEL_FINGERPRINT."
elif [ -n "$CLEAN_TOKEN" ]; then
  # Derive deterministic stable fingerprint based on the system token
  FP=$(echo -n "${CLEAN_TOKEN}" | sha256sum | awk '{print $1}')
  echo "Using token-derived deterministic fingerprint."
else
  FP="f4c9c1b9d4e5f6a7b8c9d0e1f2a3b4c5d6e7f8a9b0c1d2e3f4a5b6c7d8e9f0a1"
  echo "Using fallback default fingerprint."
fi
echo "$FP" > /home/runner/beszel_agent_data/fingerprint
echo "Beszel Fingerprint: ${FP:0:16}..."

docker rm -f beszel-agent 2>/dev/null || true
docker run -d --restart always --name beszel-agent \
  --network host \
  --privileged \
  -v /dev:/dev:ro \
  -v /var/run/docker.sock:/var/run/docker.sock:ro \
  -v /home/runner/beszel_agent_data:/var/lib/beszel-agent \
  -e KEY="${CLEAN_KEY}" \
  -e TOKEN="${CLEAN_TOKEN}" \
  -e HUB_URL="${CLEAN_HUB_URL}" \
  henrygd/beszel-agent:alpine || true

echo "Verifying Beszel agent startup..."
sleep 1
docker logs --tail 10 beszel-agent 2>&1 || true
echo "============================================"

# Start log endpoint
echo "Starting log endpoint..."
cat << 'EOF' > /home/runner/log_server.js
const http = require('http');
const fs = require('fs');
const url = require('url');

const expectedPass = process.env.MEDIAFLOW_PASS;

const server = http.createServer((req, res) => {
    const query = url.parse(req.url, true).query;
    if (query.pass !== expectedPass) {
        res.writeHead(401, { 'Content-Type': 'text/plain' });
        res.end('Unauthorized');
        return;
    }
    
    res.writeHead(200, { 'Content-Type': 'text/plain; charset=utf-8' });
    if (fs.existsSync('/home/runner/stremio/stremio.log')) {
        const stream = fs.createReadStream('/home/runner/stremio/stremio.log');
        stream.pipe(res);
    } else {
        res.end('Log not available yet.');
    }
});

server.listen(8080, () => {
    console.log('Log endpoint listening on port 8080');
});
EOF
nohup node /home/runner/log_server.js > /home/runner/log_server.log 2>&1 &

# Setup tunnel
echo "Setting up tunnel..."
if ! command -v cloudflared >/dev/null 2>&1; then
  echo "Downloading standalone cloudflared binary..."
  sudo curl -fsSL --retry 3 --connect-timeout 5 -o /usr/local/bin/cloudflared https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64 2>/dev/null || true
  sudo chmod +x /usr/local/bin/cloudflared 2>/dev/null || true
fi

echo "Starting tunnel service..."
pkill -f "cloudflared" 2>/dev/null || true
sudo cloudflared service install "${CF_TUNNEL_TOKEN}" 2>/dev/null || true
sudo sed -i 's/RestartSec=[0-9]*/RestartSec=100ms/g' /etc/systemd/system/cloudflared*.service 2>/dev/null || true
sudo systemctl daemon-reload 2>/dev/null || true
sudo systemctl restart cloudflared 2>/dev/null || \
nohup cloudflared tunnel run --protocol auto --token "${CF_TUNNEL_TOKEN}" > /home/runner/cloudflared.log 2>&1 &

echo "============================================"
echo "  Test environment ready"
echo "  Endpoint: https://stremio.avkstream.qzz.io"
echo "============================================"
