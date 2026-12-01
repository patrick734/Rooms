import { encodeAbiParameters, erc20Abi, hexToBigInt, keccak256, parseAbi, parseAbiItem, toHex, type Address, type Hex } from "viem";
import { ADDRESSES, lower, publicClient } from "./chain";
import { envList } from "./env";
import type { Sql } from "./db";

/**
 * Uniswap v4 on Elysium: the pools room coins trade in, their on-chain prices, and USD values.
 * Pools come from the `pools` table, which the indexer fills from the PoolManager's Initialize events.
 */

export const NATIVE: Address = "0x0000000000000000000000000000000000000000";

export const initializeEvent = parseAbiItem(
  "event Initialize(bytes32 indexed id, address indexed currency0, address indexed currency1, uint24 fee, int24 tickSpacing, address hooks, uint160 sqrtPriceX96, int24 tick)",
);

const extsloadAbi = parseAbi(["function extsload(bytes32 startSlot, uint256 nSlots) view returns (bytes32[])"]);

export type PoolKey = { currency0: Address; currency1: Address; fee: number; tickSpacing: number; hooks: Address };
export type Pool = PoolKey & { id: Hex };
export type PoolState = { sqrtPriceX96: bigint; tick: number; liquidity: bigint };

export function poolId(k: PoolKey): Hex {
  return keccak256(
    encodeAbiParameters(
      [{ type: "address" }, { type: "address" }, { type: "uint24" }, { type: "int24" }, { type: "address" }],
      [k.currency0, k.currency1, k.fee, k.tickSpacing, k.hooks],
    ),
  );
}

export const poolKey = (p: Pool): PoolKey => ({ currency0: p.currency0, currency1: p.currency1, fee: p.fee, tickSpacing: p.tickSpacing, hooks: p.hooks });

/** HYPE in either form: native, or wrapped. */
export const isHype = (a: string) => lower(a) === NATIVE || lower(a) === lower(ADDRESSES.weth);

/** Stablecoins on Elysium worth $1 (USD_TOKENS, comma separated). */
const usdTokens = () => envList("USD_TOKENS").map(lower);

// ------------------------------------------------------------------ cache

const memo = new Map<string, { at: number; v: unknown }>();
async function cached<T>(key: string, ttlMs: number, fn: () => Promise<T>): Promise<T> {
  const hit = memo.get(key);
  if (hit && Date.now() - hit.at < ttlMs) return hit.v as T;
  const v = await fn();
  memo.set(key, { at: Date.now(), v });
  if (memo.size > 5000) memo.clear();
  return v;
}

// ------------------------------------------------------------------ pools

/** Every known pool with `token` on one side. */
export async function poolsWith(db: Sql, token: string): Promise<Pool[]> {
  const t = lower(token);
  const rows = await db`select id, currency0, currency1, fee, tick_spacing, hooks from pools where currency0 = ${t} or currency1 = ${t}`;
  return rows.map((r) => ({
    id: r.id as Hex,
    currency0: r.currency0 as Address,
    currency1: r.currency1 as Address,
    fee: Number(r.fee),
    tickSpacing: Number(r.tick_spacing),
    hooks: r.hooks as Address,
  }));
}

/** slot0 and liquidity, read straight from the PoolManager's storage (StateLibrary layout: pools at slot 6). */
export async function poolState(id: Hex): Promise<PoolState> {
  return cached(`state:${id}`, 15_000, async () => {
    const slot = hexToBigInt(keccak256(encodeAbiParameters([{ type: "bytes32" }, { type: "uint256" }], [id, 6n])));
    const words = await publicClient().readContract({ address: ADDRESSES.poolManager, abi: extsloadAbi, functionName: "extsload", args: [toHex(slot, { size: 32 }), 4n] });
    const s0 = hexToBigInt(words[0]);
    const rawTick = Number((s0 >> 160n) & 0xffffffn);
    return {
      sqrtPriceX96: s0 & ((1n << 160n) - 1n),
      tick: rawTick >= 0x800000 ? rawTick - 0x1000000 : rawTick,
      liquidity: hexToBigInt(words[3]) & ((1n << 128n) - 1n),
    };
  });
}

/**
 * The deepest initialized pool for `token` (by in-range liquidity), optionally only against one of `against`.
 * This is where a room's coin trades.
 */
export async function bestPool(db: Sql, token: string, against: "any" | "usd" | "hype" = "any"): Promise<(Pool & PoolState) | null> {
  return cached(`best:${lower(token)}:${against}`, 60_000, async () => {
    const t = lower(token);
    const usd = usdTokens();
    const ok = (a: string) => (against === "any" ? true : against === "usd" ? usd.includes(lower(a)) : isHype(a));
    const pools = (await poolsWith(db, t)).filter((p) => ok(otherSide(p, t)));
    let best: (Pool & PoolState) | null = null;
    for (const p of pools) {
      const s = await poolState(p.id).catch(() => null);
      if (!s || s.sqrtPriceX96 === 0n || s.liquidity === 0n) continue;
      if (!best || s.liquidity > best.liquidity) best = { ...p, ...s };
    }
    return best;
  });
}

/** The pool's other side. */
export const otherSide = (p: PoolKey, token: string): Address => (lower(p.currency0) === lower(token) ? p.currency1 : p.currency0);

// ------------------------------------------------------------------ tokens

export async function decimalsOf(token: string): Promise<number> {
  if (lower(token) === NATIVE) return 18;
  return cached(`dec:${lower(token)}`, 86_400_000, async () =>
    Number(await publicClient().readContract({ address: token as Address, abi: erc20Abi, functionName: "decimals" }).catch(() => 18)),
  );
}

export async function symbolOf(token: string): Promise<string> {
  if (lower(token) === NATIVE) return publicClient().chain?.nativeCurrency.symbol ?? "HYPE";
  return cached(`sym:${lower(token)}`, 86_400_000, async () =>
    String(await publicClient().readContract({ address: token as Address, abi: erc20Abi, functionName: "symbol" }).catch(() => "TOKEN")),
  );
}

// ------------------------------------------------------------------ prices

/** Price of `token` in units of the pool's other side (both in whole units, decimals applied). */
export async function priceIn(p: Pool & PoolState, token: string): Promise<number> {
  const [d0, d1] = await Promise.all([decimalsOf(p.currency0), decimalsOf(p.currency1)]);
  const r = Number(p.sqrtPriceX96) / 2 ** 96;
  const p0in1 = r * r * 10 ** (d0 - d1);
  return lower(p.currency0) === lower(token) ? p0in1 : p0in1 === 0 ? 0 : 1 / p0in1;
}

/** HYPE in USD: a HYPE/stablecoin pool on Elysium when USD_TOKENS is set, else Hyperliquid's spot mid. */
export async function hypeUsd(db: Sql): Promise<number | null> {
  return cached("hype-usd", 60_000, async () => {
    if (usdTokens().length) {
      for (const h of [NATIVE, ADDRESSES.weth]) {
        const p = await bestPool(db, h, "usd");
        if (p) return priceIn(p, h);
      }
    }
    try {
      const r = await fetch(process.env.HYPERLIQUID_INFO_URL || "https://api.hyperliquid.xyz/info", {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ type: "allMids" }),
        signal: AbortSignal.timeout(6000),
      });
      const mids = (await r.json()) as Record<string, string>;
      const v = Number(mids.HYPE);
      return Number.isFinite(v) && v > 0 ? v : null;
    } catch {
      return null;
    }
  });
}

/** USD value of one whole `asset`: $1 for stablecoins, HYPE's price, or through the asset's pool with a stablecoin or HYPE. */
export async function usdPrice(db: Sql, asset: string): Promise<number | null> {
  const a = lower(asset);
  if (usdTokens().includes(a)) return 1;
  if (isHype(a)) return hypeUsd(db);
  return cached(`usd:${a}`, 60_000, async () => {
    if (usdTokens().length) {
      const p = await bestPool(db, a, "usd");
      if (p) return priceIn(p, a);
    }
    const h = await bestPool(db, a, "hype");
    if (!h) return null;
    const hype = await hypeUsd(db);
    return hype == null ? null : (await priceIn(h, a)) * hype;
  });
}

/** A room coin's market: its pool, the quote asset, and prices. */
export async function coinMarket(db: Sql, coin: string) {
  const pool = await bestPool(db, coin);
  if (!pool) return null;
  const quote = otherSide(pool, coin);
  const [priceQuote, quoteUsd, quoteSymbol, supply, decimals] = await Promise.all([
    priceIn(pool, coin),
    usdPrice(db, quote),
    symbolOf(quote),
    publicClient().readContract({ address: coin as Address, abi: erc20Abi, functionName: "totalSupply" }).catch(() => null),
    decimalsOf(coin),
  ]);
  const priceUsd = quoteUsd == null ? null : priceQuote * quoteUsd;
  return {
    pool,
    quote,
    quoteSymbol,
    priceQuote,
    priceUsd,
    mcUsd: priceUsd == null || supply == null ? null : (Number(supply) / 10 ** decimals) * priceUsd,
  };
}
