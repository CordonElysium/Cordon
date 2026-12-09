import { callServed, eq, served } from "../_shared/fakes.ts";
import { GAS_LIMIT, MAX_TICKET_VALUE, mirrorBehind, run, schedule } from "./index.ts";

const handler = served.at(-1)!;
const NOW = 1_800_000_000n;
const RELAY = "0x00000000000000000000000000000000000000a1";
const RELAY2 = "0x00000000000000000000000000000000000000a2";
const STOCK = "0x00000000000000000000000000000000000000b1";
const XSTOCK = "0x00000000000000000000000000000000000000c1";
const INBOX = "0x00000000000000000000000000000000000000d1";
const FEED = "0x00000000000000000000000000000000000000e1";
const relays = { NVDA: { relay: RELAY, stock: STOCK, feed: FEED } } as never;

type Q = { address: string; functionName: string; args?: unknown[] };
/** HyperEVM: an xStock with (last, next, at); submission fee = 10 x dataLength. */
const hyperEvm = (last: bigint, next: bigint, at: bigint) => ({
  getBlock: async () => ({ baseFeePerGas: 5n }),
  readContract: async ({ address, functionName, args }: Q) => {
    if (address === RELAY2) throw new Error("rpc down");
    if (address === RELAY) return functionName === "inbox" ? INBOX : XSTOCK;
    if (address === INBOX) return 10n * (args![0] as bigint);
    return { lastMultiplier: last, newMultiplier: next, newMultiplierActivationTime: at }[
      functionName
    ];
  },
});
/** Elysium: a mirror holding (nonce, uiMultiplier, newUIMultiplier, effectiveAt). */
const elysium = (nonce: bigint, current: bigint, next: bigint, at: bigint) => ({
  getGasPrice: async () => 7n,
  readContract: async ({ functionName }: Q) =>
    ({ nonce, uiMultiplier: current, newUIMultiplier: next, effectiveAt: at })[functionName],
});
const wallet = () => {
  const calls: { functionName: string; args: unknown[]; value: bigint }[] = [];
  return { calls, writeContract: async (c: never) => (calls.push(c), "0xtx" as `0x${string}`) };
};

Deno.test("the schedule is what the relay sends: in force, next, raw activation time", async () => {
  eq(await schedule(hyperEvm(1n, 2n, 0n) as never, XSTOCK as never, NOW), {
    current: 2n,
    next: 2n,
    at: 0n,
  });
  eq(await schedule(hyperEvm(1n, 2n, NOW) as never, XSTOCK as never, NOW), {
    current: 2n,
    next: 2n,
    at: NOW,
  });
  eq(await schedule(hyperEvm(1n, 2n, NOW + 1n) as never, XSTOCK as never, NOW), {
    current: 1n,
    next: 2n,
    at: NOW + 1n,
  });
});

Deno.test("the mirror is behind until it shows the same schedule", async () => {
  const want = { current: 2n, next: 2n, at: 0n };
  const behind = (m: ReturnType<typeof elysium>, w = want) =>
    mirrorBehind(m as never, STOCK as never, w);
  eq(await behind(elysium(0n, 2n, 2n, 0n)), true); // never synced
  eq(await behind(elysium(1n, 1n, 1n, 0n)), true); // old multiplier
  eq(await behind(elysium(1n, 2n, 2n, 0n)), false);
  eq(await behind(elysium(1n, 2n, 2n, NOW - 5n)), false); // the mirror keeps the time the xStock zeroed
  eq(await behind(elysium(1n, 2n, 2n, 0n), { current: 2n, next: 3n, at: NOW + 60n }), true); // dividend scheduled
  eq(await behind(elysium(1n, 2n, 3n, NOW + 60n), { current: 2n, next: 3n, at: NOW + 60n }), false);
});

Deno.test(
  "sends the price every run and the multiplier only when the mirror is behind",
  async () => {
    const w = wallet();
    const r = await run(
      relays,
      hyperEvm(2n, 2n, 0n) as never,
      elysium(1n, 2n, 2n, 0n) as never,
      w as never,
      NOW,
    );
    eq(
      r.sent.map((s) => s.push),
      ["price"],
    );
    const sub = 10n * (4n + 2n * 32n);
    eq(w.calls[0].args, [sub, GAS_LIMIT, 14n]);
    eq(w.calls[0].value, sub + GAS_LIMIT * 14n);

    const w2 = wallet();
    const r2 = await run(
      relays,
      hyperEvm(2n, 3n, NOW + 3600n) as never,
      elysium(1n, 2n, 2n, 0n) as never,
      w2 as never,
      NOW,
    );
    eq(
      r2.sent.map((s) => s.push),
      ["price", "multiplier"],
    );
    eq(w2.calls[1].functionName, "pushMultiplier");
    eq(w2.calls[1].args[0], 10n * (4n + 4n * 32n));
  },
);

Deno.test("one failing asset does not stop the others", async () => {
  const both = {
    BAD: { relay: RELAY2, stock: STOCK, feed: FEED },
    NVDA: { relay: RELAY, stock: STOCK, feed: FEED },
  };
  const w = wallet();
  const r = await run(
    both as never,
    hyperEvm(2n, 2n, 0n) as never,
    elysium(1n, 2n, 2n, 0n) as never,
    w as never,
    NOW,
  );
  eq(
    r.sent.map((s) => s.symbol),
    ["NVDA"],
  );
  eq(r.failed.length, 1);
  eq(r.failed[0].symbol, "BAD");
});

Deno.test("a ticket above the fee cap is not sent", async () => {
  const pricey = {
    getGasPrice: async () => MAX_TICKET_VALUE,
    readContract: elysium(1n, 2n, 2n, 0n).readContract,
  };
  const w = wallet();
  const r = await run(relays, hyperEvm(2n, 2n, 0n) as never, pricey as never, w as never, NOW);
  eq(w.calls.length, 0);
  eq(r.failed.length, 1);
});

Deno.test("does nothing when not configured", async () => {
  const res = await callServed(handler);
  eq(res.status, 200);
  eq((await res.json()).result, { skipped: "ELYSIUM_RELAYS unset" });
});
