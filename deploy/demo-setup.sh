#!/usr/bin/env bash
# Puts the app online on an Ubuntu server that already runs Caddy, Node 22 and pm2 (like the Elypad VPS), with demo
# data and demo sign-in. Safe to run again: it only creates what's missing, then pulls, builds and restarts.
#
#   DOMAIN=rooms.example.com ALIASES=www.rooms.example.com bash deploy/demo-setup.sh
#
# DOMAIN can be any hostname pointing at this server. *.sslip.io names resolve to the IP inside them, so they work
# without DNS changes, and Caddy gets an HTTPS certificate for them.
set -euo pipefail

DOMAIN="${DOMAIN:?Set DOMAIN, e.g. DOMAIN=rooms.18-224-166-132.sslip.io}"
APP="$(cd "$(dirname "$0")/.." && pwd)"
WEB_PORT="${WEB_PORT:-3200}"
RT_PORT="${RT_PORT:-4101}"
REDIS_DB="${REDIS_DB:-3}"

echo "== Postgres and Redis"
if ! command -v psql >/dev/null; then sudo apt-get update -qq && sudo apt-get install -y -qq postgresql; fi
if ! command -v redis-server >/dev/null; then sudo apt-get update -qq && sudo apt-get install -y -qq redis-server; fi
sudo systemctl enable --now postgresql >/dev/null
sudo systemctl enable --now redis-server >/dev/null

PASS_FILE="$HOME/.rooms-db-pass"
[ -f "$PASS_FILE" ] || (umask 077 && openssl rand -hex 16 > "$PASS_FILE")
DB_PASS="$(cat "$PASS_FILE")"
if ! sudo -u postgres psql -tAc "select 1 from pg_roles where rolname = 'rooms'" | grep -q 1; then
  sudo -u postgres psql -qc "create role rooms login password '$DB_PASS'"
fi
if ! sudo -u postgres psql -tAc "select 1 from pg_database where datname = 'rooms'" | grep -q 1; then
  sudo -u postgres createdb -O rooms rooms
fi

echo "== Environment (web/.env.local)"
SECRET_FILE="$HOME/.rooms-session-secret"
[ -f "$SECRET_FILE" ] || (umask 077 && openssl rand -hex 32 > "$SECRET_FILE")
umask 077
cat > "$APP/web/.env.local" <<ENV
DATABASE_URL=postgres://rooms:$DB_PASS@127.0.0.1:5432/rooms
REDIS_URL=redis://127.0.0.1:6379/$REDIS_DB
SESSION_SECRET=$(cat "$SECRET_FILE")
NEXT_PUBLIC_CHAIN_ID=99901
RPC_URLS=${RPC_URLS:-https://rpc.elysium.kinetiq.xyz}
NEXT_PUBLIC_RPC_URL=${PUBLIC_RPC_URL:-https://rpc.elysium.kinetiq.xyz}
NEXT_PUBLIC_KEYS_ADDRESS=${KEYS_ADDRESS:-}
NEXT_PUBLIC_ROOM_ACCESS_ADDRESS=${ROOM_ACCESS_ADDRESS:-}
NEXT_PUBLIC_SPLITTER_FACTORY_ADDRESS=${SPLITTER_FACTORY_ADDRESS:-}
NEXT_PUBLIC_SWAP_ROUTER_ADDRESS=${SWAP_ROUTER_ADDRESS:-}
NEXT_PUBLIC_KEY_START_PRICE=${KEY_START_PRICE:-}
START_BLOCK=${START_BLOCK:-0}
NEXT_PUBLIC_SITE_URL=https://$DOMAIN
NEXT_PUBLIC_REALTIME_URL=wss://$DOMAIN
ALLOWED_ORIGINS=https://$DOMAIN
WEB_PORT=$WEB_PORT
REALTIME_PORT=$RT_PORT
UPLOAD_DIR=$HOME/rooms-uploads
DEMO_LOGIN=1
ENV
umask 022

echo "== Install, migrate, sample data, build"
cd "$APP"
npm ci --no-audit --no-fund
set -a; . "$APP/web/.env.local"; set +a
(cd packages/core && npx tsx src/scripts/migrate.ts && npx tsx src/scripts/seed.ts && npx tsx src/scripts/seed-members.ts)
(cd web && npm run build)

echo "== Start with pm2"
pm2 startOrReload deploy/ecosystem.config.cjs --update-env
pm2 save >/dev/null

echo "== Caddy"
# A fresh Caddy install ships a catch-all welcome page on :80; set it aside so it doesn't swallow this site's traffic.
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
# Extra names (e.g. ALIASES=www.rooms.example.com) redirect to DOMAIN.
for alias in ${ALIASES:-}; do
  if ! sudo grep -q "^$alias {" /etc/caddy/Caddyfile; then
    sudo tee -a /etc/caddy/Caddyfile >/dev/null <<CADDY

$alias {
	redir https://$DOMAIN{uri} permanent
}
CADDY
  fi
done
sudo caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile >/dev/null
sudo systemctl reload caddy

echo
echo "Done: https://$DOMAIN (first load can take a few seconds while Caddy gets the certificate)"
