#!/usr/bin/env bash
set -euo pipefail
# Usage: deployment/scripts/wire-myoft.sh <network> <remote-network> [forge args...]
#
# Example:
#   deployment/scripts/wire-myoft.sh coston2 sepolia --account fsa-testnet-deployer --sender 0xOwner
#   deployment/scripts/wire-myoft.sh flare-staging ethereum-staging --gcp --sender 0xOwner
#
# Points <network>'s MyOFT at <remote-network>'s: the peer, the libraries, the
# message size cap, and the ULN config naming this chain's DVN. Run it once in
# each direction - a peer set on one side does not set the other.
#
# Every address comes from the records rather than the caller: the two tokens
# and the DVN from deployment/deploys/, the remote endpoint id from the remote
# chain's config. Typing them is the one part of this that has no check behind
# it.
if [[ $# -lt 2 ]]; then
  echo "Usage: $0 <network> <remote-network> [forge args...]" >&2
  exit 2
fi
NETWORK="$1"
REMOTE="$2"
shift 2
FORGE_ARGS=(${@+"$@"})

# Both stacks on a chain share its RPC, as in deploy-dvn.sh.
CHAIN="${NETWORK%-staging}"
if [[ "$CHAIN" == "${REMOTE%-staging}" ]]; then
  echo "a chain cannot be its own peer" >&2
  exit 2
fi

NETWORK_UPPER=$(echo "$CHAIN" | tr '[:lower:]-' '[:upper:]_')
RPC_ENV_VAR="${NETWORK_UPPER}_RPC_URL"

if [[ -f .env ]]; then
  set -a
  # shellcheck disable=SC1091
  source .env
  set +a
fi

if [[ -z "${!RPC_ENV_VAR:-}" ]]; then
  echo "$RPC_ENV_VAR is required" >&2
  exit 2
fi

# shellcheck source=deployment/scripts/signer-preflight.sh
source "$(dirname "${BASH_SOURCE[0]}")/signer-preflight.sh"
signer_preflight ${FORGE_ARGS[@]+"${FORGE_ARGS[@]}"} || exit $?

if [[ $SIGNER_SUPPLIED -eq 0 ]]; then
  echo "a signer is required: this sends transactions from the token's owner" >&2
  echo "  e.g. $0 $NETWORK $REMOTE --account <name> --sender <owner>" >&2
  exit 2
fi

# One reader for all four values, so a missing record names itself rather than
# arriving as a zero address the script would have to reject later.
# shellcheck disable=SC2016  # the JS is deliberately not expanded by the shell
read -r TOKEN PEER REMOTE_EID DVN <<EOF
$(node --input-type=module -e '
import { readFileSync } from "node:fs";
const [network, remote] = process.argv.slice(1);
const pick = (net, name) => {
  const path = `deployment/deploys/${net}.json`;
  let record;
  try {
    record = JSON.parse(readFileSync(path, "utf8"));
  } catch {
    throw new Error(`${path} is missing - deploy ${net} first`);
  }
  const found = record.find((c) => c.name === name);
  if (!found) throw new Error(`${name} is not recorded in ${path}`);
  return found.address;
};
const remoteEid = JSON.parse(readFileSync(`deployment/chain-config/${remote}.json`, "utf8")).localEid;
process.stdout.write([pick(network, "MyOFT"), pick(remote, "MyOFT"), remoteEid, pick(network, "FdcVerifierDVN")].join(" "));
' "$NETWORK" "$REMOTE")
EOF

echo "wiring $NETWORK -> $REMOTE (eid $REMOTE_EID)"
echo "  token $TOKEN"
echo "  peer  $PEER"
echo "  dvn   $DVN"

# Gas limits come from the chain, as in deploy-dvn.sh.
forge script deployment/scripts/WireMyOFT.s.sol:WireMyOFT \
  --rpc-url "${!RPC_ENV_VAR}" \
  --slow \
  --skip-simulation \
  --sig "run(string,address,uint32,address,address)" "$NETWORK" "$TOKEN" "$REMOTE_EID" "$PEER" "$DVN" \
  --broadcast \
  ${FORGE_ARGS[@]+"${FORGE_ARGS[@]}"}
