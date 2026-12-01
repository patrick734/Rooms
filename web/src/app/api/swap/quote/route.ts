import { NextResponse } from "next/server";
import { BaseError, ContractFunctionRevertedError, encodeFunctionData, erc20Abi, formatUnits, isAddress, parseUnits, type Address } from "viem";
import { ADDRESSES, poolKey, publicClient, sql, swapRouterAbi } from "@rooms/core";
import { HttpError, requireMe } from "@/server/auth";
import { body, handle } from "@/server/http";
import { rateLimit } from "@/server/redis";
import { swapPool } from "@/server/swap";

const SLIPPAGE_BPS = BigInt(process.env.SWAP_SLIPPAGE_BPS || "100");

/**
 * A quote for a swap in the room coin's Uniswap v4 pool, through Rooms' router: the router runs the swap and
 * reverts with the result, so the quote is exact for the current block. The room fee (1% of the quote side) goes to
 * the host's fee splitter on-chain. Returns the transaction to send, and the approval it needs first, if any.
 */
export const POST = handle(async (req: Request) => {
  const me = await requireMe();
  if (!isAddress(ADDRESSES.swapRouter)) throw new HttpError(503, "In-room swaps open soon.");
  if (!(await rateLimit(`quote:${me.id}`, 30, 60))) throw new HttpError(429, "Too many quotes. Wait a minute.");
  const b = await body<{ room: string; side: "buy" | "sell"; amount: string }>(req);
  const [room] = await sql()`select r.id, r.coin_address, h.address as host from rooms r join users h on h.id = r.host_id where r.slug = ${b.room}`;
  if (!room?.coin_address || !isAddress(room.coin_address as string)) throw new HttpError(400, "This room has no coin linked.");
  const coin = room.coin_address as Address;
  const found = await swapPool(coin);
  if (!found) throw new HttpError(400, "This coin has no pool to trade in yet.");
  const { pool, info } = found;
  const buy = b.side !== "sell";

  let amountIn: bigint;
  try {
    amountIn = parseUnits(String(b.amount || "0"), buy ? info.quoteDecimals : info.coinDecimals);
  } catch {
    throw new HttpError(400, "Enter an amount.");
  }
  if (amountIn <= 0n) throw new HttpError(400, "Enter an amount.");

  const key = poolKey(pool);
  const client = publicClient();
  let amountOut: bigint;
  try {
    await client.simulateContract({ address: ADDRESSES.swapRouter, abi: swapRouterAbi, functionName: "quote", args: [key, coin, buy, amountIn], account: me.address as Address });
    throw new HttpError(502, "No quote right now.");
  } catch (e) {
    if (e instanceof HttpError) throw e;
    const rev = e instanceof BaseError ? e.walk((x) => x instanceof ContractFunctionRevertedError) : null;
    const data = rev instanceof ContractFunctionRevertedError ? rev.data : undefined;
    if (data?.errorName !== "QuoteResult") throw new HttpError(400, "Not enough liquidity in the pool for that amount.");
    amountOut = data.args?.[0] as bigint;
  }
  if (amountOut === 0n) throw new HttpError(400, "Not enough liquidity in the pool for that amount.");

  const minOut = (amountOut * (10_000n - SLIPPAGE_BPS)) / 10_000n;
  const deadline = BigInt(Math.floor(Date.now() / 1000) + 600);
  const input = buy ? info.quote : coin;
  const native = buy && info.native;
  const allowance = native
    ? amountIn
    : await client.readContract({ address: input as Address, abi: erc20Abi, functionName: "allowance", args: [me.address as Address, ADDRESSES.swapRouter] });

  return NextResponse.json({
    amountIn: amountIn.toString(),
    amountOut: amountOut.toString(),
    minOut: minOut.toString(),
    out: formatUnits(amountOut, buy ? info.coinDecimals : info.quoteDecimals),
    outSymbol: buy ? null : info.quoteSymbol,
    approve: allowance < amountIn ? { token: input, spender: ADDRESSES.swapRouter } : null,
    tx: {
      to: ADDRESSES.swapRouter,
      data: encodeFunctionData({ abi: swapRouterAbi, functionName: "swap", args: [key, coin, buy, amountIn, minOut, room.host as Address, deadline] }),
      value: native ? amountIn.toString() : "0",
    },
    roomId: String(room.id),
  });
});
