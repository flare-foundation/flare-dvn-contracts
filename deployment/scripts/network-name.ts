// A network is a chain, or `<chain>-staging` for that chain's staging stack.
// The chain picks the RPC, the chain id and the explorers; the whole name picks
// the config and the record. Kept apart from the scripts, which run on import,
// so it can be tested on its own.

const STAGING_SUFFIX = "-staging";

/** The chain a network deploys to: the name without its staging suffix. */
export function chainOf(network: string): string {
  return network.length > STAGING_SUFFIX.length && network.endsWith(STAGING_SUFFIX)
    ? network.slice(0, -STAGING_SUFFIX.length)
    : network;
}

/** The variable holding the chain's RPC URL, shared by both of its stacks. */
export function rpcEnvVar(network: string): string {
  return `${chainOf(network).toUpperCase().replaceAll("-", "_")}_RPC_URL`;
}
