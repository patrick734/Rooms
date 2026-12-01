import Redis from "ioredis";
import { decodeEventLog, erc20Abi, parseAbiItem, type Log } from "viem";
import {
  ACCESS_CHANNEL,
  ADDRESSES,
  contractsDeployed,
  env,
  publicClient,
  roomChannel,
  sql,
  splitterFactoryAbi,
  applyContractLogs,
  coinMarket,
  decimalsOf,
  initializeEvent,
  swapRouterAbi,
  usdPrice,
  CHAIN_ID,
  type Applied,
} from "@rooms/core";

/**
 * Reads Rooms' contracts and the room coins' transfers into Postgres.
 *  - Waits CONFIRMATIONS blocks before reading, and every write is idempotent (keyed by tx hash + log index), so
 *    re-reading a range after a crash or a reorg never double-counts.
 *  - Coin balances are read from the chain (balanceOf at the batch's last block) for every holder a transfer touched,
 *    so they're absolute values, right even for holders from before we started tracking.
 *  - Every changed key or coin balance is published, so live rooms admit or drop people within seconds.
 */

const db = sql();
const client = publicClient();
const redis = process.env.REDIS_URL ? new Redis(process.env.REDIS_URL) : null;
const CONFIRMATIONS = BigInt(env("CONFIRMATIONS", "3"));
const START = BigInt(env("START_BLOCK", "0"));
const MAX_RANGE = BigInt(env("INDEX_RANGE", "2000"));
// Pause between block ranges while catching up (set on free public RPCs so they don't rate-limit us).
const PACE_MS = Number(env("INDEX_PACE_MS", "0"));
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));
const transferEvent = parseAbiItem("event Transfer(address indexed from, address indexed to, uint256 value)");
const feesDistributedEvent = parseAbiItem("event FeesDistributed(address indexed host, uint256 hostAmount, uint256 holdersAmount, uint256 treasuryAmount)");
const zero = "0x0000000000000000000000000000000000000000";

const lower = (a: string) => a.toLowerCase();
const publish = (channel: string, e: unknown) => redis?.publish(channel, JSON.stringify(e)).catch(() => {});

async function cursor(name: string): Promise<bigint> {
  const [r] = await db`select block from indexer_cursors where name = ${name}`;
  return r ? BigInt(r.block as string) : START - 1n;
}

const blockTimes = new Map<bigint, Date>();
async function timeOf(n: bigint): Promise<Date> {
  if (!blockTimes.has(n)) {
    const b = await client.getBlock({ blockNumber: n });
    blockTimes.set(n, new Date(Number(b.timestamp) * 1000));
    if (blockTimes.size > 5000) blockTimes.clear();
  }
  return blockTimes.get(n)!;
}

/** A "slow down" from the RPC (HTTP 429 or a rate-limit message), as opposed to a range that's too big. */
function rateLimited(e: unknown): boolean {
  for (let x = e as { status?: number; details?: string; message?: string; cause?: unknown } | undefined; x; x = x.cause as typeof x) {
    if (x.status === 429) return true;
    if (/rate.?limit|request limit reached|too many requests|\b429\b/i.test(`${x.details ?? ""} ${x.message ?? ""}`)) return true;
  }
  return false;
}

/**
 * getLogs over [from, to]. Rate limits are waited out (backing off up to 30s) and the same range retried; any other
 * refusal (usually "range too large") halves the range.
 */
async function logs(params: { address?: `0x${string}` | `0x${string}`[]; from: bigint; to: bigint; event?: typeof transferEvent | typeof feesDistributedEvent | typeof initializeEvent }, attempt = 0): Promise<Log[]> {
  try {
    return await client.getLogs({ ...(params.address ? { address: params.address } : {}), fromBlock: params.from, toBlock: params.to, ...(params.event ? { event: params.event } : {}) } as never);
  } catch (e) {
    if (rateLimited(e)) {
      if (attempt >= 8) throw e;
      await sleep(Math.min(30_000, 1000 * 2 ** attempt));
      return logs(params, attempt + 1);
    }
    if (params.to - params.from < 5n) throw e;
    const mid = (params.from + params.to) / 2n;
    return [...(await logs({ ...params, to: mid })), ...(await logs({ ...params, from: mid + 1n }))];
  }
}

// ------------------------------------------------------------------ Rooms contracts

async function roomOfHost(host: string): Promise<string | null> {
  const [r] = await db`select r.id from rooms r join users u on u.id = r.host_id where u.address = ${host} order by r.id limit 1`;
  return r ? String(r.id) : null;
}

async function indexContracts(head: bigint) {
  let from = (await cursor("contracts")) + 1n;
  while (from <= head) {
    const to = from + MAX_RANGE - 1n < head ? from + MAX_RANGE - 1n : head;
    // Our three contracts first. Fee splits come from the splitters the factory made: the ones already known plus any
    // created in this very range, asked for by address (never a scan of every contract on the chain).
    const main = await logs({ address: [ADDRESSES.keys, ADDRESSES.roomAccess, ADDRESSES.splitterFactory], from, to });
    const splitterAddrs = new Set<string>((await db`select address from splitters`).map((r) => r.address as string));
    for (const l of main) {
      if (lower(l.address) !== lower(ADDRESSES.splitterFactory)) continue;
      try {
        const ev = decodeEventLog({ abi: splitterFactoryAbi, data: l.data, topics: l.topics }) as { eventName: string; args: Record<string, unknown> };
        if (ev.eventName === "SplitterCreated") splitterAddrs.add(lower(ev.args.splitter as string));
      } catch {
        // not an event we know
      }
    }
    const splits = splitterAddrs.size ? await logs({ address: [...splitterAddrs] as `0x${string}`[], event: feesDistributedEvent, from, to }) : [];
    const batch = [...main, ...splits];
    let applied: Applied = { touched: new Set(), ticks: [] };
    await db.begin(async (tx) => {
      applied = await applyContractLogs(tx as unknown as typeof db, batch, timeOf);
      await tx`insert into indexer_cursors (name, block) values ('contracts', ${to.toString()}) on conflict (name) do update set block = excluded.block`;
    });

    const { touched, ticks } = applied;
    for (const t of ticks) {
      const room = await roomOfHost(t.roomHost);
      if (room) await publish(roomChannel(room), t.tick);
    }
    for (const holder of touched) await publish(ACCESS_CHANNEL, { holder });
    if (batch.length) console.log(`contracts ${from}-${to}: ${batch.length} logs`);
    else if (head - to > MAX_RANGE && to % (MAX_RANGE * 25n) < MAX_RANGE) console.log(`catching up: block ${to}, ${head - to} to go`);
    from = to + 1n;
    if (PACE_MS && from <= head) await sleep(PACE_MS);
  }
}

// ------------------------------------------------------------------ room coins

async function indexCoins(head: bigint) {
  // Every room coin is tracked from the block we first see it.
  await db`insert into tracked_coins (coin, block) select distinct coin_address, ${(head - 1n).toString()}::bigint from rooms where coin_address is not null on conflict do nothing`;
  for (const row of await db`select coin, block from tracked_coins`) {
    const coin = row.coin as `0x${string}`;
    let from = BigInt(row.block as string) + 1n;
    while (from <= head) {
      const to = from + MAX_RANGE - 1n < head ? from + MAX_RANGE - 1n : head;
      const batch = await logs({ address: coin, from, to, event: transferEvent });
      const holders = new Set<string>();
      for (const l of batch) {
        const { args } = decodeEventLog({ abi: [transferEvent], data: l.data, topics: l.topics });
        if (args.from !== zero) holders.add(lower(args.from));
        if (args.to !== zero) holders.add(lower(args.to));
      }
      // Absolute balances at the end of the batch, read in one multicall.
      const list = [...holders];
      const res = list.length ? await balancesAt(coin, list, to) : [];
      await db.begin(async (tx) => {
        for (let i = 0; i < list.length; i++) {
          const r = res[i];
          if (r.status !== "success") continue;
          await tx`insert into coin_balances (coin, holder, balance) values (${lower(coin)}, ${list[i]}, ${String(r.result ?? 0n)})
                   on conflict (coin, holder) do update set balance = excluded.balance`;
        }
        await tx`update tracked_coins set block = ${to.toString()}::bigint where coin = ${row.coin as string}`;
      });
      for (const h of list) await publish(ACCESS_CHANNEL, { holder: h, coin: lower(coin) });
      if (batch.length) console.log(`coin ${coin} ${from}-${to}: ${batch.length} transfers, ${list.length} holders`);
      from = to + 1n;
      if (PACE_MS && from <= head) await sleep(PACE_MS);
    }
  }
}

/** balanceOf for many holders at one block: one multicall where Multicall3 exists, else one call each. */
async function balancesAt(coin: `0x${string}`, holders: string[], block: bigint): Promise<{ status: "success" | "failure"; result?: bigint }[]> {
  const calls = holders.map((h) => ({ address: coin, abi: erc20Abi, functionName: "balanceOf" as const, args: [h as `0x${string}`] as const }));
  if (process.env.MULTICALL !== "0") {
    try {
      return (await client.multicall({ contracts: calls, blockNumber: block })) as { status: "success" | "failure"; result?: bigint }[];
    } catch {
      // Fall through to single calls.
    }
  }
  return Promise.all(
    calls.map((c) =>
      client
        .readContract({ ...c, blockNumber: block })
        .then((result) => ({ status: "success" as const, result }))
        .catch(() => ({ status: "failure" as const })),
    ),
  );
}

// ------------------------------------------------------------------ v4 pools

const POOLS_FROM = BigInt(env("POOLS_FROM_BLOCK", "0"));
const POOLS_RANGE = BigInt(env("POOLS_RANGE", "50000"));

/** Every pool the PoolManager initializes, from POOLS_FROM_BLOCK on (once through history, then as they appear). */
async function indexPools(head: bigint) {
  const [c] = await db`select block from indexer_cursors where name = 'pools'`;
  let from = c ? BigInt(c.block as string) + 1n : POOLS_FROM;
  while (from <= head) {
    const to = from + POOLS_RANGE - 1n < head ? from + POOLS_RANGE - 1n : head;
    const batch = await logs({ address: ADDRESSES.poolManager, event: initializeEvent, from, to });
    await db.begin(async (tx) => {
      for (const l of batch) {
        const { args } = decodeEventLog({ abi: [initializeEvent], data: l.data, topics: l.topics });
        await tx`insert into pools (id, currency0, currency1, fee, tick_spacing, hooks, block)
                 values (${lower(args.id)}, ${lower(args.currency0)}, ${lower(args.currency1)}, ${args.fee}, ${args.tickSpacing}, ${lower(args.hooks)}, ${String(l.blockNumber)})
                 on conflict do nothing`;
      }
      await tx`insert into indexer_cursors (name, block) values ('pools', ${to.toString()}) on conflict (name) do update set block = excluded.block`;
    });
    if (batch.length) console.log(`pools ${from}-${to}: ${batch.length} new`);
    from = to + 1n;
    if (PACE_MS && from <= head) await sleep(PACE_MS);
  }
}

/** Every 10 minutes, the USD price of each room coin (for sparklines and 24h change); a week is kept. */
let lastPrices = 0;
async function snapshotPrices() {
  if (Date.now() - lastPrices < 600_000) return;
  lastPrices = Date.now();
  for (const r of await db`select distinct coin_address from rooms where coin_address is not null`) {
    const m = await coinMarket(db, r.coin_address as string).catch(() => null);
    if (m?.priceUsd != null && Number.isFinite(m.priceUsd)) {
      await db`insert into coin_prices (coin, at, price_usd) values (${lower(r.coin_address as string)}, now(), ${m.priceUsd}) on conflict do nothing`;
    }
  }
  await db`delete from coin_prices where at < now() - interval '7 days'`;
}

// ------------------------------------------------------------------ swaps and PnL

/**
 * Confirm swaps the app recorded. A swap counts only if its receipt holds a RoomSwap from our router for that user;
 * the amounts come from that event (never from the app), with the quote side's USD value at that moment.
 */
async function confirmSwaps() {
  const pending = await db`select s.tx_hash, s.user_id, u.address from swaps s join users u on u.id = s.user_id where s.status = 'pending' and s.created_at < now() - interval '10 seconds' limit 100`;
  const users = new Set<string>();
  for (const s of pending) {
    const r = await client.getTransactionReceipt({ hash: s.tx_hash as `0x${string}` }).catch(() => null);
    if (!r) {
      await db`update swaps set status = 'failed' where tx_hash = ${s.tx_hash as string} and created_at < now() - interval '1 hour'`;
      continue;
    }
    const ev = r.status === "success" && ADDRESSES.swapRouter
      ? r.logs
          .filter((l) => lower(l.address) === lower(ADDRESSES.swapRouter))
          .map((l) => {
            try {
              return { log: l, ...(decodeEventLog({ abi: swapRouterAbi, data: l.data, topics: l.topics }) as { eventName: string; args: Record<string, unknown> }) };
            } catch {
              return null;
            }
          })
          .find((e) => e?.eventName === "RoomSwap" && lower(e.args.user as string) === s.address)
      : undefined;
    if (!ev) {
      await db`update swaps set status = 'failed' where tx_hash = ${s.tx_hash as string}`;
      continue;
    }
    const a = ev.args as { coin: string; quote: string; buy: boolean; quoteAmount: bigint; coinAmount: bigint; fee: bigint };
    const [price, dec] = await Promise.all([usdPrice(db, a.quote).catch(() => null), decimalsOf(a.quote)]);
    const usd = price == null ? null : (Number(a.quoteAmount) / 10 ** dec) * price;
    await db`
      update swaps set status = 'confirmed', chain_id = ${CHAIN_ID}, coin = ${lower(a.coin)}, side = ${a.buy ? "buy" : "sell"}, quote = ${lower(a.quote)},
        quote_amount = ${a.quoteAmount.toString()}, token_amount = ${a.coinAmount.toString()}, fee_amount = ${a.fee.toString()}, usd = ${usd},
        log_index = ${ev.log.logIndex}
      where tx_hash = ${s.tx_hash as string}`;
    users.add(String(s.user_id));
  }
  for (const u of users) await rebuildPnl(u);
}

/** Realized PnL per coin in USD, by average cost: each sell earns its USD value minus the average cost of the coins sold. */
export async function rebuildPnl(userId: string) {
  const swaps = await db`
    select coin, side, usd, token_amount, created_at from swaps
    where user_id = ${userId} and status = 'confirmed' and chain_id = ${CHAIN_ID} and usd is not null order by created_at, log_index`;
  for (const [period, days] of [["7d", 7], ["30d", 30], ["all", 36500]] as const) {
    const book = new Map<string, { tokens: bigint; cost: number }>();
    const cutoff = Date.now() - days * 86_400_000;
    let pnl = 0;
    let trades = 0;
    let wins = 0;
    let best: { coin: string; pct: number } | null = null;
    for (const s of swaps) {
      const b = book.get(s.coin as string) ?? { tokens: 0n, cost: 0 };
      const usd = Number(s.usd);
      const tok = BigInt(String(s.token_amount));
      if (s.side === "buy") {
        b.tokens += tok;
        b.cost += usd;
      } else if (b.tokens > 0n) {
        const sold = tok > b.tokens ? b.tokens : tok;
        const basis = (b.cost * Number(sold)) / Number(b.tokens);
        // Only the part of the sale backed by tracked buys counts.
        const proceeds = (usd * Number(sold)) / Number(tok);
        if (new Date(s.created_at as string).getTime() >= cutoff) {
          const gain = proceeds - basis;
          pnl += gain;
          trades++;
          if (gain > 0) wins++;
          const p = basis > 0 ? (gain / basis) * 100 : 0;
          if (!best || p > best.pct) best = { coin: s.coin as string, pct: p };
        }
        b.tokens -= sold;
        b.cost -= basis;
      }
      book.set(s.coin as string, b);
    }
    const [sym] = best ? await db`select symbol from coins where address = ${best.coin}` : [];
    await db`
      insert into pnl_stats (user_id, period, pnl_usd, win_rate, trades, best_coin, best_pct, updated_at)
      values (${userId}, ${period}, ${pnl.toFixed(2)}, ${trades ? wins / trades : 0}, ${trades}, ${(sym?.symbol as string) ?? null}, ${best?.pct ?? null}, now())
      on conflict (user_id, period) do update set pnl_usd = excluded.pnl_usd, win_rate = excluded.win_rate, trades = excluded.trades,
        best_coin = excluded.best_coin, best_pct = excluded.best_pct, updated_at = now()`;
  }
}

// ------------------------------------------------------------------ loop

async function tick() {
  const latest = await client.getBlockNumber();
  const head = latest - CONFIRMATIONS;
  if (contractsDeployed()) await indexContracts(head);
  await indexCoins(head);
  await indexPools(head);
  await confirmSwaps();
  await snapshotPrices();
  if (Date.now() - lastPartitions > 3_600_000) {
    await db`select ensure_partitions(2)`;
    lastPartitions = Date.now();
  }
}
let lastPartitions = 0;

const INTERVAL = Number(env("INDEX_INTERVAL_MS", "2000"));
console.log(`indexer: chain ${client.chain?.id}, contracts ${contractsDeployed() ? ADDRESSES.keys : "not deployed"}, from block ${START}`);
for (;;) {
  try {
    await tick();
  } catch (e) {
    console.error("tick failed", (e as Error).message);
  }
  await new Promise((r) => setTimeout(r, INTERVAL));
}
