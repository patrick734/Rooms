#!/usr/bin/env bash
# Live setup (no demo): its own database (rooms_live), real sign-in through Privy, waitlist-first mode, the indexer,
# and nightly database backups. Asks for each setting once and keeps the answers in ~/.rooms-live.env (private).
# Run it again any time to update: it pulls nothing itself, so run `git pull` first.
#
#   cd ~/rooms && git pull && bash deploy/setup.sh
set -euo pipefail

APP="$(cd "$(dirname "$0")/.." && pwd)"
CONF="$HOME/.rooms-live.env"
WEB_PORT="${WEB_PORT:-3200}"
RT_PORT="${RT_PORT:-4101}"
REDIS_DB="${REDIS_DB:-4}"
DB_NAME="${DB_NAME:-rooms_live}"

touch "$CONF" && chmod 600 "$CONF"
# shellcheck disable=SC1090
. "$CONF"

ask() { # ask VAR "Question" default secret
  local var=$1 q=$2 def=${3:-} secret=${4:-}
  if [ -n "${!var:-}" ]; then return; fi
  local v
  if [ -n "$secret" ]; then read -rsp "$q: " v; echo; else read -rp "$q${def:+ [$def]}: " v; fi
  v=${v:-$def}
  printf -v "$var" '%s' "$v"
  printf '%s=%q\n' "$var" "$v" >> "$CONF"
}

echo "== Settings (saved in $CONF; edit or delete a line there to change it)"
ask DOMAIN "Domain (e.g. rooms.xyz)"
ask PRIVY_APP_ID "Privy App ID" "cmwrox1vk01mb0hjqixvfsfiy"
ask X_HANDLE "Project X handle (without @)"
ask PRIVY_APP_SECRET "Privy App Secret (kept private; Enter to skip if identity tokens are on)" "" secret
ask WAITLIST "Waitlist first? 1 = only admins and people you let in see the app, 0 = everyone gets in" "1"
ask ADMIN_ADDRESSES "Admin wallet address(es), comma-separated" "0x05f1d3984f32a9fcb2d019e78764a20bc57da13d"
ask RPC_URL "Private Elysium RPC URL (kept private; Enter to use the public one)" "" secret
ask X_BEARER_TOKEN "X API bearer token for follow checks (Enter to skip)" "" secret
echo "Contract addresses come from the deploy script's output (contracts/script/Deploy.s.sol). Enter to skip until deployed."
ask KEYS_ADDRESS "RoomKeys address" ""
ask ROOM_ACCESS_ADDRESS "RoomAccess address" ""
ask SPLITTER_FACTORY_ADDRESS "SplitterFactory address" ""
ask SWAP_ROUTER_ADDRESS "RoomsSwapRouter address" ""
ask KEY_START_PRICE "Key start price in HYPE wei (the KEY_START_PRICE the contracts were deployed with)" ""
ask START_BLOCK "Block the contracts were deployed at" "0"
ask POOLS_FROM_BLOCK "Block to read Uniswap v4 pools from (the PoolManager's deploy block; 0 reads all history)" "0"
ask USD_TOKENS "Stablecoin address(es) on Elysium for USD prices, comma-separated (Enter to price through HYPE)" ""
ask LEGAL_ENTITY "Legal name of who runs the site, for the terms (Enter to skip)" ""
ask LEGAL_EMAIL "Contact email shown in the terms (Enter to use your X handle instead)" ""
ask LEGAL_JURISDICTION "Governing law for the terms, e.g. England and Wales (Enter to skip)" ""
[ -n "$PRIVY_APP_ID" ] || { echo "A Privy App ID is required."; exit 1; }
if [ -n "$KEYS_ADDRESS" ] && [ -z "$KEY_START_PRICE" ]; then echo "Set KEY_START_PRICE to the value RoomKeys was deployed with."; exit 1; fi
INDEX_INTERVAL_MS=2000
INDEX_PACE_MS=0
if [ -z "$RPC_URL" ]; then
  INDEX_INTERVAL_MS=6000
  INDEX_PACE_MS=500
  echo "No private RPC URL: the indexer uses the public Elysium endpoint, paced to stay under its limits."
fi
PUBLIC_RPC=https://rpc.elysium.kinetiq.xyz

echo "== Postgres and Redis"
if ! command -v psql >/dev/null; then sudo apt-get update -qq && sudo apt-get install -y -qq postgresql; fi
if ! command -v redis-server >/dev/null; then sudo apt-get update -qq && sudo apt-get install -y -qq redis-server; fi
sudo systemctl enable --now postgresql >/dev/null
sudo systemctl enable --now redis-server >/dev/null
PASS_FILE="$HOME/.rooms-db-pass"
[ -f "$PASS_FILE" ] || (umask 077 && openssl rand -hex 16 > "$PASS_FILE")
DB_PASS="$(cat "$PASS_FILE")"
cd /tmp
if ! sudo -u postgres psql -tAc "select 1 from pg_roles where rolname = 'rooms'" | grep -q 1; then
  sudo -u postgres psql -qc "create role rooms login password '$DB_PASS'"
fi
if ! sudo -u postgres psql -tAc "select 1 from pg_database where datname = '$DB_NAME'" | grep -q 1; then
  sudo -u postgres createdb -O rooms "$DB_NAME"
fi
cd "$APP"

echo "== Environment (web/.env.local)"
SECRET_FILE="$HOME/.rooms-session-secret"
[ -f "$SECRET_FILE" ] || (umask 077 && openssl rand -hex 32 > "$SECRET_FILE")
umask 077
cat > "$APP/web/.env.local" <<ENV
DATABASE_URL=postgres://rooms:$DB_PASS@127.0.0.1:5432/$DB_NAME
REDIS_URL=redis://127.0.0.1:6379/$REDIS_DB
SESSION_SECRET=$(cat "$SECRET_FILE")
NEXT_PUBLIC_CHAIN_ID=99901
RPC_URLS=${RPC_URL:+$RPC_URL,}$PUBLIC_RPC
NEXT_PUBLIC_RPC_URL=$PUBLIC_RPC
NEXT_PUBLIC_KEYS_ADDRESS=$KEYS_ADDRESS
NEXT_PUBLIC_ROOM_ACCESS_ADDRESS=$ROOM_ACCESS_ADDRESS
NEXT_PUBLIC_SPLITTER_FACTORY_ADDRESS=$SPLITTER_FACTORY_ADDRESS
NEXT_PUBLIC_SWAP_ROUTER_ADDRESS=$SWAP_ROUTER_ADDRESS
NEXT_PUBLIC_KEY_START_PRICE=$KEY_START_PRICE
START_BLOCK=$START_BLOCK
POOLS_FROM_BLOCK=$POOLS_FROM_BLOCK
USD_TOKENS=$USD_TOKENS
NEXT_PUBLIC_SITE_URL=https://$DOMAIN
NEXT_PUBLIC_BRAND_DOMAIN=$DOMAIN
NEXT_PUBLIC_REALTIME_URL=wss://$DOMAIN
NEXT_PUBLIC_PRIVY_APP_ID=$PRIVY_APP_ID
PRIVY_APP_SECRET=$PRIVY_APP_SECRET
NEXT_PUBLIC_PROJECT_X_HANDLE=$X_HANDLE
NEXT_PUBLIC_LEGAL_ENTITY="$LEGAL_ENTITY"
NEXT_PUBLIC_LEGAL_EMAIL=$LEGAL_EMAIL
NEXT_PUBLIC_LEGAL_JURISDICTION="$LEGAL_JURISDICTION"
X_BEARER_TOKEN=$X_BEARER_TOKEN
ADMIN_ADDRESSES=$ADMIN_ADDRESSES
ALLOWED_ORIGINS=https://$DOMAIN
WEB_PORT=$WEB_PORT
REALTIME_PORT=$RT_PORT
UPLOAD_DIR=$HOME/rooms-uploads-live
WAITLIST_MODE=$WAITLIST
INDEXER=1
INDEX_INTERVAL_MS=$INDEX_INTERVAL_MS
INDEX_PACE_MS=$INDEX_PACE_MS
ENV
umask 022

echo "== Install, migrate, build"
npm ci --no-audit --no-fund
set -a; . "$APP/web/.env.local"; set +a
(cd packages/core && npx tsx src/scripts/migrate.ts)
(cd web && npm run build)

echo "== Start with pm2 (replaces the demo processes)"
pm2 startOrReload deploy/ecosystem.config.cjs --update-env
pm2 save >/dev/null

echo "== Caddy"
if sudo grep -q "/usr/share/caddy" /etc/caddy/Caddyfile; then
  sudo mv /etc/caddy/Caddyfile /etc/caddy/Caddyfile.default.bak
  sudo touch /etc/caddy/Caddyfile
fi
if ! sudo grep -q "^$DOMAIN {" /etc/caddy/Caddyfile; then
  sudo tee -a /etc/caddy/Caddyfile >/dev/null <<CADDY

$DOMAIN {
	encode zstd gzip
	handle /ws* {
		reverse_proxy 127.0.0.1:$RT_PORT
	}
	handle {
		reverse_proxy 127.0.0.1:$WEB_PORT
	}
}
CADDY
fi
sudo caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile >/dev/null
sudo systemctl reload caddy

echo "== Nightly backups (03:17, kept 14 days in ~/rooms-backups)"
mkdir -p "$HOME/rooms-backups"
( crontab -l 2>/dev/null | grep -v "# rooms-backup" ; echo "17 3 * * * DB_NAME=$DB_NAME bash $APP/deploy/backup.sh >> $HOME/rooms-backups/backup.log 2>&1 # rooms-backup" ) | crontab -

echo
echo "Live: https://$DOMAIN  (health check: https://$DOMAIN/api/health)"
echo "Admin review queue: https://$DOMAIN/admin/waitlist (sign in with an admin wallet)"
