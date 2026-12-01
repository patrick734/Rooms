import { createPublicClient, defineChain, fallback, http, type Address, type PublicClient } from "viem";
import { envList } from "./env";

/** Elysium mainnet: Kinetiq's Hyperliquid L2, with HYPE as the native coin. */
export const elysium = defineChain({
  id: 99901,
  name: "Elysium",
  nativeCurrency: { name: "HYPE", symbol: "HYPE", decimals: 18 },
  rpcUrls: { default: { http: ["https://rpc.elysium.kinetiq.xyz"] } },
  blockExplorers: { default: { name: "Elysium Explorer", url: "https://elysium.kinetiq.xyz/explorer" } },
  contracts: { multicall3: { address: "0xcA11bde05977b3631167028862bE2a173976CA11" } },
});

export const CHAIN_ID = Number(process.env.NEXT_PUBLIC_CHAIN_ID || elysium.id);

/** The chain the app runs on: Elysium, or a local test chain with the same native coin when CHAIN_ID differs. */
export const chain =
  CHAIN_ID === elysium.id
    ? elysium
    : defineChain({
        ...elysium,
        id: CHAIN_ID,
        name: "Local",
        rpcUrls: { default: { http: [process.env.NEXT_PUBLIC_RPC_URL || "http://127.0.0.1:8545"] } },
        blockExplorers: undefined,
      });

/** Display names, so copy never hardcodes the chain. */
export const NETWORK_NAME = chain.name;
export const NATIVE_SYMBOL = chain.nativeCurrency.symbol;
export const EXPLORER_URL = chain.blockExplorers?.default.url ?? "";

export const ADDRESSES = {
  keys: (process.env.NEXT_PUBLIC_KEYS_ADDRESS || "") as Address,
  roomAccess: (process.env.NEXT_PUBLIC_ROOM_ACCESS_ADDRESS || "") as Address,
  splitterFactory: (process.env.NEXT_PUBLIC_SPLITTER_FACTORY_ADDRESS || "") as Address,
  swapRouter: (process.env.NEXT_PUBLIC_SWAP_ROUTER_ADDRESS || "") as Address,
  /** Uniswap v4 PoolManager on Elysium (rooms' coins trade in its pools). */
  poolManager: (process.env.NEXT_PUBLIC_POOL_MANAGER_ADDRESS || "0xE2e105d3F7209A9DA11f83cCf3E7398a753823F1") as Address,
  /** Wrapped HYPE on Elysium. */
  weth: (process.env.NEXT_PUBLIC_WETH_ADDRESS || "0x0269031ace34a7821e9D9980d087c35cE7c19EEF") as Address,
};

export const contractsDeployed = () => /^0x[0-9a-fA-F]{40}$/.test(ADDRESSES.keys);

let client: PublicClient | null = null;

/** Server-side client over every configured RPC, falling back in order when one fails. */
export function publicClient(): PublicClient {
  if (client) return client;
  const urls = envList("RPC_URLS", process.env.NEXT_PUBLIC_RPC_URL || chain.rpcUrls.default.http[0]);
  client = createPublicClient({
    chain,
    transport: fallback(urls.map((u) => http(u, { timeout: 15_000, retryCount: 2 })), { rank: false }),
    // Multicall batching needs Multicall3, which Elysium has; set MULTICALL=0 on a bare local chain.
    batch: { multicall: process.env.MULTICALL !== "0" },
  }) as PublicClient;
  return client;
}

export const lower = (a: string) => a.toLowerCase();
