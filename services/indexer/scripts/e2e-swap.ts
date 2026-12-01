/**
 * End-to-end check of in-room swaps on a local chain, with the real indexer running beside it.
 *
 *   anvil --balance 10000000 &
 *   (cd contracts && forge script script/local/LocalSwap.s.sol --tc LocalSwap --rpc-url http://127.0.0.1:8545 --broadcast --private-key <anvil key 0>)
 *   then run this with the printed addresses in the env (see LOCAL_* below), DATABASE_URL on an empty migrated database,
 *   NEXT_PUBLIC_CHAIN_ID=31337, MULTICALL=0 and the indexer running with the same env.
 *
 * It checks pool discovery, on-chain prices in USD, an exact quote, a buy and a sell through the router with the 1%
 * fee reaching the host's splitter, and that the indexer confirms both from RoomSwap and builds USD PnL.
 */
import { createWalletClient, encodeFunctionData, erc20Abi, http, parseUnits, ContractFunctionRevertedError, BaseError, type Address } from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { ADDRESSES, bestPool, chain, coinMarket, poolKey, publicClient, sql, splitterFactoryAbi, swapRouterAbi, usdPrice, CHAIN_ID, NATIVE } from "@rooms/core";

const env = (k: string) => {
  const v = process.env[k];
  if (!v) throw new Error(`set ${k}`);
  return v as Address;
};
const COIN = env("LOCAL_COIN");
const STOCK = env("LOCAL_STOCK");
const USER_KEY = (process.env.LOCAL_USER_KEY || "0x59c6995e998f97a5a0044966f0945389dc9e86dae88c7a8412f4603b6b78690d") as `0x${string}`;
const HOST = "0x3c44cdddb6a900fa2b585dd299e03d12fa4293bc" as Address;

const db = sql();
const client = publicClient();
const user = privateKeyToAccount(USER_KEY);
const wallet = createWalletClient({ account: user, chain, transport: http(chain.rpcUrls.default.http[0]) });
let failed = 0;
const check = (ok: boolean, what: string, got?: unknown) => {
  console.log(`${ok ? "ok  " : "FAIL"} ${what}${got === undefined ? "" : `  (${typeof got === "bigint" ? got.toString() : JSON.stringify(got)})`}`);
  if (!ok) failed++;
};
const near = (a: number, b: number, tol = 0.01) => Math.abs(a - b) <= Math.abs(b) * tol;
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));

async function waitFor<T>(what: string, fn: () => Promise<T | null | undefined | false>, ms = 60_000): Promise<T> {
  const end = Date.now() + ms;
  for (;;) {
    const v = await fn();
    if (v) return v;
    if (Date.now() > end) throw new Error(`timed out waiting for ${what}`);
    await sleep(1000);
  }
}

async function quote(buy: boolean, amountIn: bigint): Promise<bigint> {
  const pool = (await bestPool(db, COIN))!;
  try {
    await client.simulateContract({ address: ADDRESSES.swapRouter, abi: swapRouterAbi, functionName: "quote", args: [poolKey(pool), COIN, buy, amountIn], account: user.address });
  } catch (e) {
    const rev = e instanceof BaseError ? e.walk((x) => x instanceof ContractFunctionRevertedError) : null;
    if (rev instanceof ContractFunctionRevertedError && rev.data?.errorName === "QuoteResult") return rev.data.args?.[0] as bigint;
    throw e;
  }
  throw new Error("quote did not revert");
}

async function swap(buy: boolean, amountIn: bigint, out: bigint, roomId: string): Promise<`0x${string}`> {
  const pool = (await bestPool(db, COIN))!;
  const input = buy ? STOCK : COIN;
  await client.waitForTransactionReceipt({ hash: await wallet.writeContract({ address: input, abi: erc20Abi, functionName: "approve", args: [ADDRESSES.swapRouter, amountIn] }) });
  const minOut = (out * 9900n) / 10_000n;
  const deadline = BigInt(Math.floor(Date.now() / 1000) + 600);
  const hash = await wallet.sendTransaction({
    to: ADDRESSES.swapRouter,
    data: encodeFunctionData({ abi: swapRouterAbi, functionName: "swap", args: [poolKey(pool), COIN, buy, amountIn, minOut, HOST, deadline] }),
  });
  const r = await client.waitForTransactionReceipt({ hash });
  check(r.status === "success", `${buy ? "buy" : "sell"} transaction succeeds`);
  // What the record route stores: just the hash and who sent it.
  const [u] = await db`select id from users where address = ${user.address.toLowerCase()}`;
  await db`insert into swaps (tx_hash, user_id, room_id, coin, side, quote_amount, token_amount, chain_id)
           values (${hash.toLowerCase()}, ${u.id}, ${roomId}, ${COIN.toLowerCase()}, ${buy ? "buy" : "sell"}, 0, 0, ${CHAIN_ID})`;
  return hash;
}

// ------------------------------------------------------------------ setup

const [host] = await db`insert into users (address, handle) values (${HOST}, 'host_e2e') on conflict (address) do update set handle = excluded.handle returning id`;
await db`insert into users (address, handle) values (${user.address.toLowerCase()}, 'user_e2e') on conflict do nothing`;
await db`insert into coins (address, symbol, name) values (${COIN.toLowerCase()}, 'ROOM', 'Room coin') on conflict do nothing`;
const [room] = await db`insert into rooms (host_id, slug, title, coin_address) values (${host.id}, 'e2e-room', 'E2E', ${COIN.toLowerCase()})
                        on conflict (slug) do update set coin_address = excluded.coin_address returning id`;
const roomId = String(room.id);

// ------------------------------------------------------------------ pools and prices

await waitFor("the indexer to read 4 pools", async () => Number((await db`select count(*)::int as n from pools`)[0].n) >= 4);
check(true, "indexer read every pool from Initialize events");

const best = await bestPool(db, COIN);
check(!!best && [best.currency0, best.currency1].map((a) => a.toLowerCase()).includes(STOCK.toLowerCase()), "coin's deepest pool is the stock pool", best?.id);
check((await usdPrice(db, NATIVE)) !== null && near((await usdPrice(db, NATIVE))!, 40), "HYPE is $40 through the HYPE/USD pool", await usdPrice(db, NATIVE));
check(near((await usdPrice(db, STOCK))!, 150), "stock is $150 through its USD pool", await usdPrice(db, STOCK));
const m = await coinMarket(db, COIN);
check(!!m && near(m.priceQuote, 1) && m.quoteSymbol === "STK", "coin is 1 STK", m && { p: m.priceQuote, s: m.quoteSymbol });
check(!!m && near(m.priceUsd!, 150), "coin is $150", m?.priceUsd);
const supply = await client.readContract({ address: COIN, abi: erc20Abi, functionName: "totalSupply" });
check(!!m && near(m.mcUsd!, (Number(supply) / 1e18) * 150), "market cap is supply × price", m?.mcUsd);

// ------------------------------------------------------------------ buy

const splitter = await client.readContract({ address: ADDRESSES.splitterFactory, abi: splitterFactoryAbi, functionName: "predict", args: [HOST] });
const spend = parseUnits("100", 18);
const out = await quote(true, spend);
// 1% room fee, then 0.3% pool fee, against ~10,000 of each token: x·R / (R + x) with x = 99 × 0.997.
const x = 99 * 0.997;
check(near(Number(out) / 1e18, (x * 10_000) / (10_000 + x), 0.001), "buy quote matches the pool's math after the 1% room fee", out);
const before = await client.readContract({ address: COIN, abi: erc20Abi, functionName: "balanceOf", args: [user.address] });
const buyHash = await swap(true, spend, out, roomId);
const after = await client.readContract({ address: COIN, abi: erc20Abi, functionName: "balanceOf", args: [user.address] });
check(after - before === out, "the buy delivers exactly the quote", after - before);
const fee = await client.readContract({ address: STOCK, abi: erc20Abi, functionName: "balanceOf", args: [splitter] });
check(fee === parseUnits("1", 18), "1 STK room fee reached the host's splitter", fee);
check((await client.readContract({ address: STOCK, abi: erc20Abi, functionName: "balanceOf", args: [ADDRESSES.swapRouter] })) === 0n, "router keeps nothing");

const b = await waitFor("the buy to be confirmed", async () => (await db`select * from swaps where tx_hash = ${buyHash.toLowerCase()} and status <> 'pending'`)[0]);
check(b.status === "confirmed", "indexer confirmed the buy from RoomSwap", b.status);
check(BigInt(b.quote_amount) === spend && BigInt(b.token_amount) === out && b.quote === STOCK.toLowerCase(), "amounts come from the event", { q: b.quote_amount, t: b.token_amount });
check(near(Number(b.usd), 15000), "buy valued at $15,000", b.usd);

// ------------------------------------------------------------------ sell half

const sellAmt = out / 2n;
const sellOut = await quote(false, sellAmt);
const sellHash = await swap(false, sellAmt, sellOut, roomId);
const s = await waitFor("the sell to be confirmed", async () => (await db`select * from swaps where tx_hash = ${sellHash.toLowerCase()} and status <> 'pending'`)[0]);
check(s.status === "confirmed" && s.side === "sell", "indexer confirmed the sell", s.status);
check(BigInt(s.quote_amount) === sellOut, "sell proceeds (after fee) match the quote", s.quote_amount);

const [u] = await db`select id from users where address = ${user.address.toLowerCase()}`;
const pnl = await waitFor("PnL", async () => (await db`select * from pnl_stats where user_id = ${u.id} and period = '30d'`)[0]);
const expected = Number(s.usd) - 15000 / 2;
check(Number(pnl.trades) === 1 && near(Number(pnl.pnl_usd), expected, 0.001), "30d PnL in USD: proceeds minus half the cost", { pnl: pnl.pnl_usd, expected: expected.toFixed(2) });
check(Number(pnl.pnl_usd) < 0, "a round trip through fees is a small loss", pnl.pnl_usd);

// A swap with no RoomSwap for this user never counts.
const fake = await wallet.sendTransaction({ to: user.address, value: 1n });
await client.waitForTransactionReceipt({ hash: fake });
await db`insert into swaps (tx_hash, user_id, room_id, coin, side, quote_amount, token_amount, chain_id) values (${fake.toLowerCase()}, ${u.id}, ${roomId}, ${COIN.toLowerCase()}, 'buy', 0, 0, ${CHAIN_ID})`;
const f = await waitFor("the fake swap to be judged", async () => (await db`select status from swaps where tx_hash = ${fake.toLowerCase()} and status <> 'pending'`)[0]);
check(f.status === "failed", "a transaction without a RoomSwap is rejected", f.status);

console.log(failed ? `\n${failed} check(s) failed` : "\nall checks passed");
await db.end();
process.exit(failed ? 1 : 0);
