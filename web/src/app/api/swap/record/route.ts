import { NextResponse } from "next/server";
import { isAddress, isHash } from "viem";
import { CHAIN_ID, sql } from "@rooms/core";
import { HttpError, requireMe } from "@/server/auth";
import { body, handle } from "@/server/http";

/**
 * Note a swap the user just sent through a room. Nothing here is trusted: the indexer reads the router's RoomSwap
 * event from the receipt, fills in the amounts, and only then does it count toward verified PnL.
 */
export const POST = handle(async (req: Request) => {
  const me = await requireMe();
  const b = await body<{ txHash: string; roomId: string; coin: string; side: "buy" | "sell" }>(req);
  if (!isHash(b.txHash) || !isAddress(b.coin) || !/^\d+$/.test(String(b.roomId))) throw new HttpError(400, "Bad swap.");
  await sql()`
    insert into swaps (tx_hash, user_id, room_id, coin, side, quote_amount, token_amount, chain_id)
    values (${b.txHash.toLowerCase()}, ${me.id}, ${b.roomId}, ${b.coin.toLowerCase()}, ${b.side === "sell" ? "sell" : "buy"}, 0, 0, ${CHAIN_ID})
    on conflict do nothing`;
  return NextResponse.json({ ok: true });
});
