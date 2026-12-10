// elysium-relay: every 30 minutes, for each xStock listed on Elysium, sends the HyperCore
// oracle price from HyperEVM (ElysiumRelay.pushPrice) and, when the Elysium MirrorXStock no
// longer matches the xStock's multiplier schedule, the schedule (pushMultiplier). The relay
// is permissionless; this key only pays HyperEVM gas plus the retryable tickets. A stalled
// relay shows up in the monitor as a stale oracle feed on Elysium.
// Env: ELYSIUM_RELAYS (packages/shared/deployments/99901.mirrors.json), HYPEREVM_RPC_URL,
// HYPEREVM_RELAY_KEY and ELYSIUM_RPC_URL. It reads Elysium through its own RPC, so it runs
// beside whichever deployment the backend serves; without ELYSIUM_RELAYS it does nothing.
import {
  createPublicClient,
  createWalletClient,
  http,
  parseAbi,
  type Address,
} from "npm:viem@2.56.9";
import { nonceManager, privateKeyToAccount } from "npm:viem@2.56.9/accounts";
import { db, need, serveWorker } from "../_shared/env.ts";

export const relayAbi = parseAbi([
  "function xStock() view returns (address)",
  "function inbox() view returns (address)",
  "function pushPrice(uint256 maxSubmissionCost, uint256 gasLimit, uint256 maxFeePerGas) payable returns (uint256)",
  "function pushMultiplier(uint256 maxSubmissionCost, uint256 gasLimit, uint256 maxFeePerGas) payable returns (uint256)",
]);
export const xStockAbi = parseAbi([
  "function lastMultiplier() view returns (uint256)",
  "function newMultiplier() view returns (uint256)",
  "function newMultiplierActivationTime() view returns (uint256)",
]);
export const mirrorAbi = parseAbi([
  "function nonce() view returns (uint64)",
  "function uiMultiplier() view returns (uint256)",
  "function newUIMultiplier() view returns (uint256)",
  "function effectiveAt() view returns (uint256)",
]);
export const inboxAbi = parseAbi([
  "function calculateRetryableSubmissionFee(uint256 dataLength, uint256 baseFee) view returns (uint256)",
]);

/** Elysium gas for the delivered call. Measured on mainnet 2026-12-10: a first
 *  MirrorXStock.sync used 112,931 and a MirrorFeed.push 95,740; 150k leaves a third spare.
 *  Unused gas is refunded to the relay key on Elysium. */
export const GAS_LIMIT = 150_000n;
/** Most one ticket may cost (0.01 HYPE; a normal one is well under 0.0001). A fee spike
 *  above it fails that push instead of draining the key. */
export const MAX_TICKET_VALUE = 10n ** 16n;
/** Calldata length of the delivered call: selector + 4 words (sync) or 2 words (push). */
const SYNC_LEN = 4n + 4n * 32n;
const PUSH_LEN = 4n + 2n * 32n;

type Relays = Record<string, { relay: Address; stock: Address; feed: Address }>;
type Call = { address: Address; abi: unknown; functionName: string; args?: unknown[] };
type Reader = { readContract: (a: Call) => Promise<unknown> };
type HyperEvm = Reader & { getBlock: () => Promise<{ baseFeePerGas: bigint | null }> };
type Elysium = Reader & { getGasPrice: () => Promise<bigint> };
type Writer = { writeContract: (a: Call & { value: bigint }) => Promise<`0x${string}`> };

/** The schedule ElysiumRelay would send now: the multiplier in force, the next one and
 *  the xStock's activation time (0 once rolled in). */
export async function schedule(hyper: Reader, xStock: Address, now: bigint) {
  const read = (functionName: string) =>
    hyper.readContract({ address: xStock, abi: xStockAbi, functionName });
  const [last, next, at] = (await Promise.all([
    read("lastMultiplier"),
    read("newMultiplier"),
    read("newMultiplierActivationTime"),
  ])) as bigint[];
  return { current: now < at ? last : next, next, at };
}

/** Whether the Elysium mirror is behind the xStock's schedule. The mirror keeps its last
 *  activation time when the xStock zeroes it, so a 0 is not compared. */
export async function mirrorBehind(
  elysium: Reader,
  stock: Address,
  want: { current: bigint; next: bigint; at: bigint },
) {
  const read = (functionName: string) =>
    elysium.readContract({ address: stock, abi: mirrorAbi, functionName });
  const [n, current, next, at] = (await Promise.all([
    read("nonce"),
    read("uiMultiplier"),
    read("newUIMultiplier"),
    read("effectiveAt"),
  ])) as bigint[];
  return (
    n === 0n || current !== want.current || next !== want.next || (want.at !== 0n && at !== want.at)
  );
}

export async function run(
  relays: Relays,
  hyper: HyperEvm,
  elysium: Elysium,
  wallet: Writer,
  now = BigInt(Math.floor(Date.now() / 1000)),
) {
  // Fees with 2x headroom; unspent fees are refunded to this key on Elysium.
  const baseFee = ((await hyper.getBlock()).baseFeePerGas ?? 0n) * 2n;
  const maxFeePerGas = (await elysium.getGasPrice()) * 2n;
  const sent: { symbol: string; push: "price" | "multiplier"; tx: string }[] = [];
  const failed: { symbol: string; error: string }[] = [];
  // Each asset on its own: one failing push must not leave the others' feeds to go stale.
  for (const [symbol, { relay, stock }] of Object.entries(relays)) {
    try {
      const inbox = (await hyper.readContract({
        address: relay,
        abi: relayAbi,
        functionName: "inbox",
      })) as Address;
      const send = async (push: "price" | "multiplier", len: bigint) => {
        const sub = (await hyper.readContract({
          address: inbox,
          abi: inboxAbi,
          functionName: "calculateRetryableSubmissionFee",
          args: [len, baseFee],
        })) as bigint;
        const value = sub + GAS_LIMIT * maxFeePerGas;
        if (value > MAX_TICKET_VALUE) throw new Error(`ticket fee ${value} wei above cap`);
        const tx = await wallet.writeContract({
          address: relay,
          abi: relayAbi,
          functionName: push === "price" ? "pushPrice" : "pushMultiplier",
          args: [sub, GAS_LIMIT, maxFeePerGas],
          value,
        });
        sent.push({ symbol, push, tx });
      };
      await send("price", PUSH_LEN);
      const xStock = (await hyper.readContract({
        address: relay,
        abi: relayAbi,
        functionName: "xStock",
      })) as Address;
      if (await mirrorBehind(elysium, stock, await schedule(hyper, xStock, now)))
        await send("multiplier", SYNC_LEN);
    } catch (e) {
      // RPC URLs can carry API keys: keep them out of logs and the response.
      failed.push({
        symbol,
        error: String(e)
          .replace(/https?:\/\/\S+/g, "<url>")
          .slice(0, 300),
      });
    }
  }
  if (failed.length) console.error("elysium-relay failures", failed);
  return { assets: Object.keys(relays).length, sent, failed };
}

serveWorker(async () => {
  const raw = Deno.env.get("ELYSIUM_RELAYS");
  if (!raw) return { skipped: "ELYSIUM_RELAYS unset" };
  // Workers are reachable with the public anon key and every run spends HYPE: one run per
  // cron window, whoever calls.
  const { data: allowed, error } = await db().rpc("rate_take", {
    key: "worker:elysium-relay",
    max_count: 1,
    window_seconds: 1740,
  });
  if (error || allowed !== true) return { skipped: "ran in the last 29 minutes" };
  const transport = http(need("HYPEREVM_RPC_URL"));
  const hyperChain = {
    id: 999,
    name: "HyperEVM",
    nativeCurrency: { name: "HYPE", symbol: "HYPE", decimals: 18 },
    rpcUrls: { default: { http: [] } },
  } as const;
  const hyper = createPublicClient({ chain: hyperChain, transport });
  const wallet = createWalletClient({
    chain: hyperChain,
    account: privateKeyToAccount(need("HYPEREVM_RELAY_KEY") as `0x${string}`, { nonceManager }),
    transport,
  });
  const elysium = createPublicClient({ transport: http(need("ELYSIUM_RPC_URL")) });
  return run(JSON.parse(raw), hyper as never, elysium as never, wallet as never);
});
