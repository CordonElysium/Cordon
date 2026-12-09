/** Robinhood Chain mainnet: the default network while no deployment names another. */
export const ROBINHOOD_CHAIN_ID = 4663;
/** Elysium mainnet (Kinetiq's Arbitrum chain on HyperEVM; gas is HYPE). */
export const ELYSIUM_CHAIN_ID = 99901;

const ETH = { name: "Ether", symbol: "ETH", decimals: 18 } as const;
const HYPE = { name: "HYPE", symbol: "HYPE", decimals: 18 } as const;

/** The networks Cordon deploys to; the deployment's chainId picks one. */
const NETWORKS: Record<number, { name: string; nativeCurrency: typeof ETH | typeof HYPE }> = {
  4663: { name: "Robinhood Chain", nativeCurrency: ETH },
  46630: { name: "Robinhood Chain Testnet", nativeCurrency: ETH },
  99901: { name: "Elysium", nativeCurrency: HYPE },
  99801: { name: "Elysium Testnet", nativeCurrency: HYPE },
};

/**
 * viem/wagmi-compatible chain definition. The RPC URL comes from the caller's
 * environment so no provider key is ever baked into the bundle.
 */
export function cordonChain(rpcUrl?: string, id: number = ROBINHOOD_CHAIN_ID) {
  const http = rpcUrl ? [rpcUrl] : [];
  const n = NETWORKS[id] ?? { name: `Chain ${id}`, nativeCurrency: ETH };
  return { id, ...n, rpcUrls: { default: { http } } } as const;
}
