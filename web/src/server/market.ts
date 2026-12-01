import "server-only";
import { coinMarket, lower, sql } from "@rooms/core";
import { redis } from "./redis";

export type Market = {
  priceUsd: number | null;
  mcUsd: number | null;
  change24h: number | null;
  volume24hUsd: number | null;
  /** Hourly closes for the last day, oldest first. */
  spark: number[];
};

async function cached<T>(key: string, ttl: number, fn: () => Promise<T>): Promise<T> {
  const r = redis();
  const hit = await r?.get(key).catch(() => null);
  if (hit) return JSON.parse(hit) as T;
  const v = await fn();
  await r?.set(key, JSON.stringify(v), "EX", ttl).catch(() => {});
  return v;
}

/**
 * Price and market cap from the coin's Uniswap v4 pool on-chain, and a 24h sparkline from the indexer's price
 * snapshots. Cached a minute. Null when the coin has no pool yet.
 */
export async function market(coin: string | null): Promise<Market | null> {
  if (!coin) return null;
  return cached(`market:${lower(coin)}`, 60, async () => {
    try {
      const m = await coinMarket(sql(), coin);
      if (!m) return null;
      const rows = await sql()`
        select distinct on (date_trunc('hour', at)) price_usd from coin_prices
        where coin = ${lower(coin)} and at > now() - interval '24 hours'
        order by date_trunc('hour', at), at desc`;
      const spark = rows.map((r) => Number(r.price_usd));
      const first = spark[0];
      return {
        priceUsd: m.priceUsd,
        mcUsd: m.mcUsd,
        change24h: first && m.priceUsd != null ? (m.priceUsd / first - 1) * 100 : null,
        volume24hUsd: null,
        spark: m.priceUsd != null ? [...spark, m.priceUsd] : spark,
      };
    } catch {
      return null;
    }
  });
}
