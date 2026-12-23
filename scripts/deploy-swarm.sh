#!/usr/bin/env bash
#
# deploy-swarm.sh — Docker Swarm deployment helper
# Creates the overlay networks (backend, jupyter) and deploys the stack.
# Run from the repo root on a Swarm manager node.
#
set -euo pipefail

cd "$(dirname "$0")/.."

# Safely set a key=value in an env file without sed metacharacter issues.
safe_set_env() {
  local file="$1" key="$2" value="$3"
  _SSE_KEY="$key" _SSE_VAL="$value" awk '
    BEGIN { k=ENVIRON["_SSE_KEY"]; v=ENVIRON["_SSE_VAL"] }
    index($0, k"=") == 1 { print k "=" v; next }
    { print }
  ' "$file" > "${file}.tmp" && mv "${file}.tmp" "$file"
}

# safe_set_env, appending the key if the file lacks it
upsert_env() {
  local file="$1" key="$2" value="$3"
  if grep -q "^${key}=" "$file" 2>/dev/null; then
    safe_set_env "$file" "$key" "$value"
  else
    printf '%s=%s\n' "$key" "$value" >> "$file"
  fi
}

# Escape a value for safe use in sed replacement (with | delimiter).
sed_escape_val() { printf '%s\n' "$1" | sed 's/[&/\|]/\\&/g'; }

command -v rsync >/dev/null 2>&1 || { echo "ERROR: rsync is required. Install with: apt-get install rsync" >&2; exit 1; }

# Load top-level .env
if [ -f .env ]; then
  # shellcheck disable=SC1091
  set -o allexport; source .env; set +o allexport
else
  echo "ERROR: .env not found. Copy .env.example → .env and configure it first." >&2
  exit 1
fi

# Ensure required variables are set
: "${STACK_NAME:?STACK_NAME must be set in .env}"
: "${ROUTER_NAME:?ROUTER_NAME must be set in .env}"
: "${ROOT_DOMAIN:?ROOT_DOMAIN must be set in .env}"
: "${BACKEND_NETWORK_NAME:?BACKEND_NETWORK_NAME must be set in .env}"
: "${DATA_ROOT:?DATA_ROOT must be set in .env}"
JUPYTER_NETWORK_NAME="${JUPYTER_NETWORK_NAME:-open-webui_jupyter}"

# The stack ships a Tika 4 config
case "${TIKA_TAG:-}" in
  3.*|2.*)
    echo "ERROR: TIKA_TAG=${TIKA_TAG} in .env, but this stack requires Tika 4." >&2
    echo "       Set TIKA_TAG=4.1.0-1 (or remove the line to use the compose default)." >&2
    exit 1 ;;
esac

# Load postgres password from db.env — generate if still set to change_me
if [ -z "${POSTGRES_PASSWORD:-}" ] && [ -f env/db.env ]; then
  POSTGRES_PASSWORD=$(grep '^POSTGRES_PASSWORD=' env/db.env | cut -d= -f2-)
fi
if [ "${POSTGRES_PASSWORD:-}" = "change_me" ]; then
  # Safety: if a postgres data volume already exists, a new password will mismatch the existing DB
  if docker volume inspect "${STACK_NAME}_postgresdata" >/dev/null 2>&1; then
    echo "ERROR: POSTGRES_PASSWORD is 'change_me' but volume ${STACK_NAME}_postgresdata already exists." >&2
    echo "       The database was initialized with a different password." >&2
    echo "       Recover the original password and set it in env/db.env, env/owui.env, and env/mcp.env." >&2
    echo "       Or remove the volume to start fresh: docker volume rm ${STACK_NAME}_postgresdata" >&2
    exit 1
  fi
  POSTGRES_PASSWORD=$(openssl rand -base64 32 2>/dev/null | tr -d '/+=|\n' | head -c 24)
  if [ -z "$POSTGRES_PASSWORD" ]; then
    POSTGRES_PASSWORD=$(python3 -c "import secrets; print(secrets.token_urlsafe(24)[:24])" 2>/dev/null)
  fi
  [ -n "$POSTGRES_PASSWORD" ] || { echo "ERROR: Password generation failed — install openssl or python3" >&2; exit 1; }
  safe_set_env env/db.env POSTGRES_PASSWORD "$POSTGRES_PASSWORD"
  ESCAPED_PW=$(sed_escape_val "$POSTGRES_PASSWORD")
  sed -i.bak "s|postgresql://postgres:change_me@|postgresql://postgres:${ESCAPED_PW}@|g" env/owui.env && rm -f env/owui.env.bak
  sed -i.bak "s|postgresql://postgres:change_me@|postgresql://postgres:${ESCAPED_PW}@|g" env/mcp.env && rm -f env/mcp.env.bak
  echo "[+] Generated POSTGRES_PASSWORD and synced to env/db.env, env/owui.env, env/mcp.env"
fi
: "${POSTGRES_PASSWORD:?POSTGRES_PASSWORD not found. Set it in env/db.env}"

# Load searxng secret from searxng.env — generate if still set to change_me
if [ -z "${SEARXNG_SECRET:-}" ] && [ -f env/searxng.env ]; then
  SEARXNG_SECRET=$(grep '^SEARXNG_SECRET=' env/searxng.env | cut -d= -f2-)
fi
if [ "${SEARXNG_SECRET:-}" = "change_me" ]; then
  SEARXNG_SECRET=$(openssl rand -hex 32 2>/dev/null || python3 -c "import secrets; print(secrets.token_hex(32))")
  [ -n "$SEARXNG_SECRET" ] || { echo "ERROR: SEARXNG_SECRET generation failed — install openssl or python3" >&2; exit 1; }
  safe_set_env env/searxng.env SEARXNG_SECRET "$SEARXNG_SECRET"
  echo "[+] Generated SEARXNG_SECRET in env/searxng.env"
fi

# Generate WEBUI_SECRET_KEY if still set to change_me (safety net for direct invocation)
WEBUI_SECRET=$(grep '^WEBUI_SECRET_KEY=' env/owui.env 2>/dev/null | cut -d= -f2-)
if [ "${WEBUI_SECRET:-}" = "change_me" ]; then
  WEBUI_SECRET=$(openssl rand -hex 32 2>/dev/null || python3 -c "import secrets; print(secrets.token_hex(32))")
  [ -n "$WEBUI_SECRET" ] || { echo "ERROR: WEBUI_SECRET_KEY generation failed — install openssl or python3" >&2; exit 1; }
  safe_set_env env/owui.env WEBUI_SECRET_KEY "$WEBUI_SECRET"
  echo "[+] Generated WEBUI_SECRET_KEY in env/owui.env"
fi

# Jupyter token (safety net for direct invocation)
[ -f env/jupyter.env ] || { echo "ERROR: env/jupyter.env not found. Run ./bootstrap.sh --swarm (or copy env/jupyter.env.example)." >&2; exit 1; }
JUPYTER_TOKEN=$(grep '^JUPYTER_TOKEN=' env/jupyter.env 2>/dev/null | cut -d= -f2-)
if [ -z "${JUPYTER_TOKEN}" ] || [ "${JUPYTER_TOKEN}" = "change_me" ]; then
  JUPYTER_TOKEN=$(openssl rand -hex 32 2>/dev/null || python3 -c "import secrets; print(secrets.token_hex(32))")
  [ -n "$JUPYTER_TOKEN" ] || { echo "ERROR: JUPYTER_TOKEN generation failed: install openssl or python3" >&2; exit 1; }
  upsert_env env/jupyter.env JUPYTER_TOKEN "$JUPYTER_TOKEN"
  echo "[+] Generated JUPYTER_TOKEN in env/jupyter.env"
fi
if [ "$(grep '^CODE_INTERPRETER_JUPYTER_AUTH_TOKEN=' env/owui.env 2>/dev/null | cut -d= -f2-)" != "$JUPYTER_TOKEN" ]; then
  upsert_env env/owui.env CODE_INTERPRETER_JUPYTER_AUTH_TOKEN "$JUPYTER_TOKEN"
  echo "[+] Synced CODE_INTERPRETER_JUPYTER_AUTH_TOKEN into env/owui.env"
fi

# Sync tools-init credentials from owui.env whenever they differ
if [ -f env/tools-init.env ] && [ -f env/owui.env ]; then
  OWUI_EMAIL=$(grep '^WEBUI_ADMIN_EMAIL=' env/owui.env 2>/dev/null | cut -d= -f2-)
  OWUI_PASS=$(grep '^WEBUI_ADMIN_PASSWORD=' env/owui.env 2>/dev/null | cut -d= -f2-)
  TOOLS_EMAIL=$(grep '^OWUI_ADMIN_EMAIL=' env/tools-init.env 2>/dev/null | cut -d= -f2-)
  TOOLS_PASS=$(grep '^OWUI_ADMIN_PASSWORD=' env/tools-init.env 2>/dev/null | cut -d= -f2-)
  if [ -n "$OWUI_EMAIL" ] && [ "$OWUI_EMAIL" != "$TOOLS_EMAIL" ]; then
    safe_set_env env/tools-init.env OWUI_ADMIN_EMAIL "$OWUI_EMAIL"
    echo "[+] Synced OWUI_ADMIN_EMAIL into env/tools-init.env"
  fi
  if [ -n "$OWUI_PASS" ] && [ "$OWUI_PASS" != "$TOOLS_PASS" ]; then
    safe_set_env env/tools-init.env OWUI_ADMIN_PASSWORD "$OWUI_PASS"
    echo "[+] Synced OWUI_ADMIN_PASSWORD into env/tools-init.env"
  fi
fi

# Validate DATA_ROOT is reachable (must be mounted before deploy)
[ -d "${DATA_ROOT}" ] || { echo "ERROR: DATA_ROOT '${DATA_ROOT}' does not exist or is not mounted" >&2; exit 1; }

# Validate REDIS_DATA_ROOT if set (separate mount for redis directio performance)
if [ -n "${REDIS_DATA_ROOT:-}" ] && [ "${REDIS_DATA_ROOT}" != "${DATA_ROOT}" ]; then
  [ -d "${REDIS_DATA_ROOT}" ] || { echo "ERROR: REDIS_DATA_ROOT '${REDIS_DATA_ROOT}' does not exist or is not mounted" >&2; exit 1; }
fi

# Ensure service data directories exist on the shared filesystem
echo "[*] Ensuring service data directories exist..."
sudo mkdir -p "${DATA_ROOT}/open-webui/data"
sudo mkdir -p "${DATA_ROOT}/open-webui/postgres/init"
sudo mkdir -p "${DATA_ROOT}/open-webui/searxng/conf"
sudo mkdir -p "${DATA_ROOT}/open-webui/tika/conf"
sudo mkdir -p "${DATA_ROOT}/open-webui/mcposerver/conf"
sudo mkdir -p "${DATA_ROOT}/open-webui/tools"
sudo mkdir -p "${DATA_ROOT}/open-webui/jupyter"
sudo mkdir -p "${REDIS_DATA_ROOT:-${DATA_ROOT}}/open-webui/redis/data"

# Read overlay subnet from owui.env (FORWARDED_ALLOW_IPS is the source of truth)
# deploy-swarm.sh uses this CIDR to create the overlay network — no hardcoded subnet.
BACKEND_SUBNET=$(grep '^FORWARDED_ALLOW_IPS=' env/owui.env 2>/dev/null | cut -d= -f2- | tr -d "'\"")
if [ -z "${BACKEND_SUBNET}" ] || [ "${BACKEND_SUBNET}" = "127.0.0.1" ]; then
  echo "ERROR: FORWARDED_ALLOW_IPS in env/owui.env is not set to a valid overlay subnet" >&2
  echo "       The standalone default (127.0.0.1) cannot be used for Swarm." >&2
  echo "       Set it to the CIDR for the overlay network, e.g.: FORWARDED_ALLOW_IPS=10.0.100.0/24" >&2
  exit 1
fi
if ! echo "${BACKEND_SUBNET}" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$'; then
  echo "ERROR: FORWARDED_ALLOW_IPS='${BACKEND_SUBNET}' does not look like a valid CIDR (expected format: x.x.x.x/n)" >&2
  exit 1
fi
BACKEND_GATEWAY=$(echo "${BACKEND_SUBNET}" | sed 's|\.[0-9]*/.*|.1|')

# Warn if SEARXNG_BASE_URL still points to standalone default
SEARXNG_BASE_URL_VAL=$(grep '^SEARXNG_BASE_URL=' env/searxng.env 2>/dev/null | cut -d= -f2-)
if [ "${SEARXNG_BASE_URL_VAL}" = "http://localhost:8888/" ]; then
  echo "ERROR: SEARXNG_BASE_URL is still set to the standalone default (http://localhost:8888/)" >&2
  echo "       Set SEARXNG_BASE_URL=http://searxng:8080/ (or /searxng for Traefik subpath) in env/searxng.env" >&2
  exit 1
fi

echo "[*] Stack:          ${STACK_NAME}"
echo "[*] Domain:         ${ROUTER_NAME}.${ROOT_DOMAIN}"
echo "[*] Backend net:    ${BACKEND_NETWORK_NAME}"
echo "[*] Data root:      ${DATA_ROOT}"
echo ""

# Create overlay network (idempotent)
# Subnet and gateway are derived from FORWARDED_ALLOW_IPS in env/owui.env (validated above).
if docker network inspect "${BACKEND_NETWORK_NAME}" >/dev/null 2>&1; then
  echo "[~] Network ${BACKEND_NETWORK_NAME} already exists"
else
  docker network create \
    --driver overlay \
    --subnet="${BACKEND_SUBNET}" \
    --gateway="${BACKEND_GATEWAY}" \
    "${BACKEND_NETWORK_NAME}" \
    || { echo "ERROR: Failed to create network ${BACKEND_NETWORK_NAME} — check for subnet conflicts (${BACKEND_SUBNET})" >&2; exit 1; }
  echo "[+] Created network ${BACKEND_NETWORK_NAME}"
fi

# Isolated overlay for the jupyter kernel (idempotent)
if docker network inspect "${JUPYTER_NETWORK_NAME}" >/dev/null 2>&1; then
  echo "[~] Network ${JUPYTER_NETWORK_NAME} already exists"
else
  docker network create --driver overlay "${JUPYTER_NETWORK_NAME}" \
    || { echo "ERROR: Failed to create network ${JUPYTER_NETWORK_NAME}" >&2; exit 1; }
  echo "[+] Created network ${JUPYTER_NETWORK_NAME}"
fi

# Create external volumes (idempotent)
for vol in "${STACK_NAME}_postgresdata" "${STACK_NAME}_searxngcache"; do
  if docker volume inspect "$vol" >/dev/null 2>&1; then
    echo "[~] Volume $vol already exists"
  else
    docker volume create "$vol"
    echo "[+] Created volume $vol"
  fi
done

# Sync conf/tools to DATA_ROOT for the tools-init container
TOOLS_SRC="./conf/tools"
TOOLS_DST="${DATA_ROOT}/open-webui/tools"
if [ -d "$TOOLS_SRC" ]; then
  echo "[*] Syncing tools to ${TOOLS_DST}..."
  echo "[!] Note: --delete is active — files in ${TOOLS_DST} not present in ${TOOLS_SRC} will be removed"
  sudo mkdir -p "$TOOLS_DST"
  sudo rsync -av --delete --exclude='__pycache__' "$TOOLS_SRC/" "$TOOLS_DST/"
  sudo cp -f ./scripts/install-tools.sh "$TOOLS_DST/install-tools.sh"
  echo "[+] Tools synced"
  TOOLS_HASH=$(find "$TOOLS_SRC" ./scripts/install-tools.sh -type f ! -path '*__pycache__*' -print0 | sort -z | xargs -0 sha256sum | sha256sum | cut -c1-12)
  export TOOLS_HASH
fi

# Sync conf/postgres/init to DATA_ROOT for the db container
PG_INIT_SRC="./conf/postgres/init"
PG_INIT_DST="${DATA_ROOT}/open-webui/postgres/init"
if [ -d "$PG_INIT_SRC" ]; then
  echo "[*] Syncing postgres init scripts to ${PG_INIT_DST}..."
  sudo mkdir -p "$PG_INIT_DST"
  sudo rsync -av "$PG_INIT_SRC/" "$PG_INIT_DST/"
  sudo chmod +x "${PG_INIT_DST}"/*.sh 2>/dev/null || true
  echo "[+] Postgres init scripts synced"
fi

# Sync conf/mcposerver to DATA_ROOT and inject postgres password
MCP_SRC="./conf/mcposerver"
MCP_DST="${DATA_ROOT}/open-webui/mcposerver/conf"
echo "[*] Syncing mcposerver config to ${MCP_DST}..."
sudo mkdir -p "$MCP_DST"
sudo rsync -av "$MCP_SRC/" "$MCP_DST/"
# Generate config.json from example on first deploy only — preserves user customisations on redeploy
if [ ! -f "${MCP_DST}/config.json" ]; then
  if [ -f "${MCP_DST}/config.json.example" ]; then
    sudo cp "${MCP_DST}/config.json.example" "${MCP_DST}/config.json"
    echo "[+] Generated config.json from example"
  else
    echo "ERROR: Neither config.json nor config.json.example found in ${MCP_DST}" >&2; exit 1
  fi
fi
# Replace an old postgres-mcp-server config; the password is re-injected below
if sudo grep -q '"postgres-mcp-server"' "${MCP_DST}/config.json" 2>/dev/null; then
  sudo cp "${MCP_DST}/config.json.example" "${MCP_DST}/config.json"
  echo "[+] Migrated mcposerver config.json from postgres-mcp-server to postgres-mcp"
fi
# postgres-mcp needs the uv overrides file (pglast pin, synced above); add it to a config written
# before it existed, keeping any other servers
if sudo grep -q '"postgres-mcp@' "${MCP_DST}/config.json" 2>/dev/null && \
   ! sudo grep -q 'uv-overrides.txt' "${MCP_DST}/config.json" 2>/dev/null; then
  sudo "$(command -v python3)" -c "
import json, sys
path = sys.argv[1]
with open(path) as f:
    data = json.load(f)
for server in data.get('mcpServers', {}).values():
    args = server.get('args', [])
    if any(isinstance(a, str) and a.startswith('postgres-mcp@') for a in args):
        server['args'] = ['--overrides', '/app/conf/uv-overrides.txt'] + args
with open(path, 'w') as f:
    json.dump(data, f, indent=2)
" "${MCP_DST}/config.json"
  echo "[+] Added the uv overrides file to mcposerver config.json"
fi
# Inject postgres password — Python handles all special characters safely, idempotent on re-deploy.
# Uses rfind('@') to locate the userinfo/host boundary, so passwords containing '@' are handled correctly.
sudo POSTGRES_PASSWORD="${POSTGRES_PASSWORD}" "$(command -v python3)" -c "
import json, os, sys
path = sys.argv[1]
pw = os.environ['POSTGRES_PASSWORD']
with open(path) as f:
    data = json.load(f)
def patch(obj):
    if isinstance(obj, dict): return {k: patch(v) for k, v in obj.items()}
    if isinstance(obj, list): return [patch(v) for v in obj]
    if isinstance(obj, str) and obj.startswith('postgresql://'):
        at = obj.rfind('@')
        if at != -1:
            after = obj[at+1:]
            scheme_user = obj[:at].rsplit(':', 1)[0]
            return scheme_user + ':' + pw + '@' + after
    return obj
with open(path, 'w') as f:
    json.dump(patch(data), f, indent=2)
" "${MCP_DST}/config.json"
echo "[+] mcposerver config synced and password injected"

# Sync conf/tika to DATA_ROOT for the tika container
TIKA_SRC="./conf/tika"
TIKA_DST="${DATA_ROOT}/open-webui/tika/conf"
if [ -d "$TIKA_SRC" ]; then
  echo "[*] Syncing tika config to ${TIKA_DST}..."
  sudo mkdir -p "$TIKA_DST"
  sudo rsync -av "$TIKA_SRC/" "$TIKA_DST/"
  # rsync runs without --delete; drop obsolete Tika 3 files
  sudo rm -rf "${TIKA_DST}/tika-config.xml" "${TIKA_DST}/customocr"
  echo "[+] Tika config synced"
fi

# Sync conf/searxng to DATA_ROOT for the searxng container
SEARXNG_SRC="./conf/searxng"
SEARXNG_DST="${DATA_ROOT}/open-webui/searxng/conf"
if [ -d "$SEARXNG_SRC" ]; then
  echo "[*] Syncing searxng config to ${SEARXNG_DST}..."
  sudo mkdir -p "$SEARXNG_DST"
  sudo rsync -av "$SEARXNG_SRC/" "$SEARXNG_DST/"
  # obsolete
  sudo rm -f "${SEARXNG_DST}/uwsgi.ini"
  echo "[+] SearXNG config synced"
fi

# Sync wait-for-services script
echo "[*] Syncing wait-for-services script..."
sudo mkdir -p "${DATA_ROOT}/open-webui/scripts"
sudo cp -f ./conf/wait-for-services.sh "${DATA_ROOT}/open-webui/scripts/wait-for-services.sh"
sudo chmod +x "${DATA_ROOT}/open-webui/scripts/wait-for-services.sh"
echo "[+] Wait script synced"

# Set correct ownership for service directories
echo "[*] Setting service directory ownership..."
sudo chown -R 999:999 "${DATA_ROOT}/open-webui/postgres"
sudo chown -R 977:977 "${DATA_ROOT}/open-webui/searxng"
sudo chown -R 999:999 "${REDIS_DATA_ROOT:-${DATA_ROOT}}/open-webui/redis/data"
sudo chown -R 1000:1000 "${DATA_ROOT}/open-webui/jupyter"

# Open WebUI migrations are not rolling-safe: stop all replicas when the tag changes.
# Every instance runs the migrations as it starts and nothing locks them, so on an
# upgrade or a first deploy one replica starts alone and the second follows once it is healthy.
OWUI_UPGRADE=0
OWUI_SERVICE="${STACK_NAME}_openwebui"
OWUI_IMAGE="ghcr.io/open-webui/open-webui:${OWUI_TAG:-0.14.0}"
if RUNNING_IMAGE=$(docker service inspect "$OWUI_SERVICE" --format '{{.Spec.TaskTemplate.ContainerSpec.Image}}' 2>/dev/null); then
  RUNNING_IMAGE="${RUNNING_IMAGE%%@*}"
  if [ "$RUNNING_IMAGE" != "$OWUI_IMAGE" ]; then
    echo "[!] Open WebUI image change: ${RUNNING_IMAGE} -> ${OWUI_IMAGE}"
    echo "[*] Back up the database first if you have not (README > Upgrading)."
    echo "[*] Scaling ${OWUI_SERVICE} to 0 so migrations run with no old replica attached..."
    docker service scale --detach=false "${OWUI_SERVICE}=0"
    OWUI_UPGRADE=1
  else
    # a run that timed out leaves one unhealthy replica on the new image: keep migrating with one
    state=$(docker service ps "$OWUI_SERVICE" --filter desired-state=running --format '{{.CurrentState}}' | head -1) || true
    case "$state" in Running*) ;; *) echo "[!] ${OWUI_SERVICE} has no healthy replica; migrating with one first"; OWUI_UPGRADE=1 ;; esac
  fi
else
  echo "[*] First deploy of ${OWUI_SERVICE}: one replica creates the database schema first"
  OWUI_UPGRADE=1
fi

if [ "$OWUI_UPGRADE" = 1 ]; then
  echo ""
  echo "[*] Deploying stack ${STACK_NAME} with one ${OWUI_SERVICE} replica to run the migrations..."
  OWUI_REPLICAS=1 docker stack deploy -c docker-stack-compose.yml "${STACK_NAME}"
  echo "[*] Waiting for it to be healthy (up to 30 minutes)..."
  migrated=0
  for _ in $(seq 1 180); do
    state=$(docker service ps "$OWUI_SERVICE" --filter desired-state=running --format '{{.CurrentState}}' | head -1) || true
    case "$state" in Running*) migrated=1; break ;; esac
    sleep 10
  done
  if [ "$migrated" != 1 ]; then
    echo "ERROR: ${OWUI_SERVICE} is not healthy on ${OWUI_IMAGE}; the second replica was not started." >&2
    echo "       docker service ps ${OWUI_SERVICE} --no-trunc ; docker service logs ${OWUI_SERVICE}" >&2
    exit 1
  fi
  echo "[+] Migrated. Bringing up the second replica..."
fi

echo ""
echo "[*] Deploying stack ${STACK_NAME}..."
docker stack deploy -c docker-stack-compose.yml "${STACK_NAME}"

echo ""
echo "[+] Deployed. Monitor with:  docker stack ps ${STACK_NAME}"
