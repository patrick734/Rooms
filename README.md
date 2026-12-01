# Rooms ($ROOM)

Holder-only chat rooms for every coin on Elysium. Any coin can have a room that only its holders (or the host's key
holders) can enter, with live chat, access keys that share in the room's fees, in-app swaps that pay the host, and
verified on-chain PnL.

## Layout

```
contracts/          Foundry: RoomKeys, RoomAccess, SplitterFactory + RoomFeeSplitter, RoomsSwapRouter (tests in contracts/test)
db/migrations/      Postgres schema, applied in order by `npm run migrate`
packages/core/      Shared code: chain config, ABIs, database, sessions, room access rules, chat rules
web/                Next.js app: every screen, desktop and mobile, plus the REST API (src/app/api)
services/realtime/  Room chat sockets (run as many as needed; Redis carries messages between them)
services/indexer/   Reads the contracts, room coins and Uniswap v4 pools into Postgres; confirms swaps; rebuilds verified PnL
```

## How the pieces fit

- **Sign-in:** Privy (email, X, Farcaster or a wallet; embedded wallet for people without one). The wallet then signs
  a short message; the server checks it with viem, which covers plain wallets and smart wallets (ERC-1271 and ERC-6492)
  and sets an httpOnly session cookie.
- **Room access:** host, or at least one of the host's keys, or at least the host's threshold of the room's coin.
  Checked from indexed balances (with a direct `RoomAccess.canEnter` read as a fallback) when someone joins and again
  whenever their balance changes: the indexer publishes the change and the socket server drops them.
- **Chat:** browsers get a two-minute ticket from the web app and open a socket to the realtime service. Messages are
  checked (access, bans, mutes, slow mode, 5 per 10 seconds), stored in Postgres (partitioned by month) and fanned
  out through Redis. Hosts and mods can delete, mute, remove and set slow mode.
- **Chain:** Elysium mainnet (chain 99901, native coin HYPE). Room coins are Montra coins (or any ERC-20) that trade
  in Uniswap v4 pools against a quote asset: a tokenized stock or HYPE.
- **Keys (RoomKeys):** price `P0 + 0.075·P0·s + 0.001·P0·min(s,40)²` in HYPE, where `P0` is the start price set at
  deploy (`KEY_START_PRICE`; the web app reads the same value from `NEXT_PUBLIC_KEY_START_PRICE`); 8% fee (4% host, 2% protocol, 2% holders); a flip
  fee from 4% down to 0 over 24 hours that goes to holders; creator's first key locked; 2-5 minute creator-only
  window; at most 5 keys and 10% of supply per buy; 30-minute sell cooldown. Holder rewards stream over 3 days, so
  buying right before a payout earns little. Fee changes are timelocked (2 days) and hard-capped (10%).
- **Swaps (RoomsSwapRouter):** buys and sells go straight through the Uniswap v4 PoolManager in the coin's deepest
  pool (found from the PoolManager's `Initialize` events, which the indexer keeps in the `pools` table). The room fee
  is 1% of the quote side, sent to the host's fee splitter (a CREATE2 clone whose address is known before it's
  deployed). Quotes are exact: `quote` runs the same swap and reverts with the result. Fees in HYPE split 60% host,
  20% streamed to key holders, 20% treasury; fees in any other token split host and treasury.
- **Verified PnL:** a swap counts only once the indexer finds the router's `RoomSwap` event for that wallet in the
  receipt. Amounts come from the event, valued in USD at that moment, and PnL is average-cost in USD.
- **Prices:** read on-chain from the coin's pool (`slot0`), then to USD through a stablecoin pool (`USD_TOKENS`) or
  through HYPE, priced from a HYPE/stablecoin pool or Hyperliquid's spot mid. The indexer snapshots room coin prices
  every 10 minutes for sparklines and 24h change.

## Run it locally

Needs Node 22, Postgres 16 and Redis 7 (`docker compose up -d` starts both), and Foundry for the contracts.

```
cp .env.example web/.env.local      # then fill it in
npm install
npm run migrate
npm run seed                        # development data only
npm run dev                         # web on :3000
npm run realtime                    # chat sockets on :4001
npm run indexer                     # needs the contract addresses
```

Without `NEXT_PUBLIC_PRIVY_APP_ID`, set `DEV_LOGIN=1` to sign in as a seeded user (development only; refused in
production).

Contracts:

```
cd contracts
npm install                         # OpenZeppelin
forge test
OWNER=0x... TREASURY=0x... KEY_START_PRICE=<HYPE wei> \
  forge script script/Deploy.s.sol --rpc-url https://rpc.elysium.kinetiq.xyz --account <keystore> --broadcast
```

The script prints the four addresses, the start price and the start block for the env file.

## Mainnet

Rooms runs on Elysium. Addresses go in `contracts/deployments/` once deployed.

**$ROOM.** The protocol's share of every key trade (2%) and of HYPE swap fees (20%) goes to `TREASURY`. Deploy the
contracts first with a multisig as treasury; once $ROOM launches on Montra, point the treasury at a buyback-and-burn
vault for its pool, so protocol fees buy $ROOM back and burn it.

The contracts haven't had a third-party audit, so:

- Make `OWNER` a Safe multisig (the deploy script refuses to run on mainnet without `OWNER` and `TREASURY`).
- The owner can't touch user funds: it can only change fee splits (2-day timelock, hard-capped at 10%), the
  protocol fee recipient and the 2-5 minute creator window. The swap router has no owner at all.
- Get an audit as soon as there's real value in key markets, and run a bug bounty after it.

## Renaming

The name lives in three env values: `NEXT_PUBLIC_BRAND_NAME`, `NEXT_PUBLIC_BRAND_DOMAIN` and
`NEXT_PUBLIC_BRAND_TAGLINE`. Change them and rebuild; nothing in the code mentions the name. The contracts use neutral
names (RoomKeys, RoomAccess, RoomFeeSplitter) so a rename never needs a redeploy. Internal identifiers (the `@rooms`
package scope, cookie and token names) aren't shown to users.

## Demo server

`deploy/demo-setup.sh` puts the app online on an Ubuntu server that already runs Caddy, Node 22 and pm2, with sample
data and demo sign-in (a "DEMO" strip shows on every page; it switches itself off once a Privy App ID is set):

```
git clone <this repo> ~/rooms
cd ~/rooms && DOMAIN=rooms.18-224-166-132.sslip.io bash deploy/demo-setup.sh
```

It installs Postgres and Redis if missing, writes `web/.env.local`, migrates, seeds, builds, starts `rooms-web`
(port 3200) and `rooms-realtime` (port 4101) under pm2 and adds the domain to Caddy. Run the same command again to
update. `*.sslip.io` names resolve to the IP inside them, so no DNS change is needed for a test address.

## Going live

`deploy/setup.sh` replaces the demo on the same server: its own database (`rooms_live`, no sample data), real
sign-in through Privy, waitlist-first mode, the indexer and nightly backups.

```
cd ~/rooms && git pull && bash deploy/setup.sh
```

It asks once for the Privy App ID, the project's X handle, admin wallet addresses, the contract addresses and key
start price from the deploy script, and optionally a private Elysium RPC URL, an X API bearer token (follow checks) and
stablecoin addresses for USD prices. It keeps the answers in `~/.rooms-live.env` (private; edit or delete a line to
change it). Run the same command again after each `git pull` to update.

- **Waitlist-first** (`WAITLIST_MODE=1`): visitors see only `/waitlist`, share links, terms and privacy until an
  admin gives them access. Hosts already set up keep access.
- **Admin review** at `/admin/waitlist` (wallets in `ADMIN_ADDRESSES`): top 20 with invite counts, same-network
  clusters, pending follows; hold or clear a rank, give or remove app access.
- **Share links** `/s/CODE` show a preview card (`/api/og/CODE`: inviter, founder number, rank, spots left, code).
- **Health check** `/api/health` reports the database and Redis.
- **Backups** run at 03:17 into `~/rooms-backups`, kept 14 days. Restore with
  `gunzip -c FILE.sql.gz | psql "$DATABASE_URL"`.

## Production notes

- Postgres behind a pooler (transaction mode), Redis managed, the web app, realtime and indexer as separate services.
- Several RPC URLs in `RPC_URLS` (comma-separated) for fallback.
- `ALLOWED_ORIGINS` on the realtime service, set to the site's origin.
- The indexer runs `ensure_partitions()` hourly so next month's message and notification partitions always exist.
