import "server-only";
import { bestPool, decimalsOf, NATIVE, otherSide, sql, symbolOf, type Pool } from "@rooms/core";

/** What a room's trade panel needs before quoting: the coin's pool and its quote asset. Null when there's no pool yet. */
export type SwapInfo = { quote: string; quoteSymbol: string; quoteDecimals: number; coinDecimals: number; native: boolean };

export async function swapPool(coin: string): Promise<{ pool: Pool; info: SwapInfo } | null> {
  const pool = await bestPool(sql(), coin).catch(() => null);
  if (!pool) return null;
  const quote = otherSide(pool, coin);
  const [quoteSymbol, quoteDecimals, coinDecimals] = await Promise.all([symbolOf(quote), decimalsOf(quote), decimalsOf(coin)]);
  return { pool, info: { quote, quoteSymbol, quoteDecimals, coinDecimals, native: quote.toLowerCase() === NATIVE } };
}
