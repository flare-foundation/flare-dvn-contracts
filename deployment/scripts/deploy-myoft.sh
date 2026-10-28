#!/usr/bin/env bash
set -euo pipefail
# Usage: deployment/scripts/deploy-myoft.sh <network> <owner> [forge args...]
# Networks: coston2 | sepolia | arbitrum-sepolia | flare | ethereum | local, or
# <chain>-staging to record the token beside that chain's staging stack
#
# Examples:
#   deployment/scripts/deploy-myoft.sh coston2 0xOwner --gcp --sender 0xDeployer
#   deployment/scripts/deploy-myoft.sh sepolia 0xOwner --account dvn-deployer --sender 0xDeployer
#
# Deploys the MyOFT test token, one instance per chain. Separate from
# deploy-dvn.sh because it shares none of its subject: no CREATE3, no pins, no
# governance handover, and nothing it touches is part of the DVN. What it does
# share is the signer classification, which is the part that has bitten us.
if [[ $# -lt 2 ]]; then
  echo "Usage: $0 <network> <owner> [forge args...]" >&2
  echo "  <owner> owns the token and is its endpoint delegate: the only account" >&2
  echo "  that can call setPeer on it, or setConfig for it on the endpoint." >&2
  exit 2
fi
NETWORK="$1"
OWNER="$2"
shift 2
FORGE_ARGS=(${@+"$@"})

if [[ ! "$OWNER" =~ ^0x[0-9a-fA-F]{40}$ ]]; then
  echo "owner must be an address, got: $OWNER" >&2
  exit 2
fi

# --resume replays the signed queue without re-running the script, so nothing
# is logged for the address recorder below - which would then read whatever the
# previous run left in the output file and record it again as this one.
for arg in ${FORGE_ARGS[@]+"${FORGE_ARGS[@]}"}; do
  if [[ "$arg" == --resume* ]]; then
    echo "--resume logs nothing for the address recorder. Re-run instead." >&2
    exit 2
  fi
done

# Both stacks on a chain share its RPC, as in deploy-dvn.sh.
CHAIN="${NETWORK%-staging}"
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

# The same classification deploy-dvn.sh uses, and the same refusal: a keystore
# variable left in the environment outranks an explicit --gcp or --ledger, and
# this script has no canonical-deployer check to catch the wrong signer after
# the fact.
# shellcheck source=deployment/scripts/signer-preflight.sh
source "$(dirname "${BASH_SOURCE[0]}")/signer-preflight.sh"
signer_preflight ${FORGE_ARGS[@]+"${FORGE_ARGS[@]}"} || exit $?

if [[ $SIGNER_SUPPLIED -eq 0 ]]; then
  if [[ -z "${DEPLOYER_PRIVATE_KEY:-}" ]]; then
    echo "DEPLOYER_PRIVATE_KEY is required unless a signer is supplied" >&2
    echo "  e.g. $0 $NETWORK $OWNER --gcp --sender <address>" >&2
    exit 2
  fi
  FORGE_ARGS+=(--private-key "$DEPLOYER_PRIVATE_KEY")
fi

# Teed where save-deployed-addresses.ts reads it. --slow is kept for the same
# reason as the DVN's: one deployment here, but a failure should stop rather
# than race anything the caller appended. --skip-simulation too: gas limits
# come from the chain, as for the DVN.
forge script deployment/scripts/DeployMyOFT.s.sol:DeployMyOFT \
  --rpc-url "${!RPC_ENV_VAR}" \
  --slow \
  --skip-simulation \
  --sig "run(string,address)" "$NETWORK" "$OWNER" \
  --broadcast \
  ${FORGE_ARGS[@]+"${FORGE_ARGS[@]}"} | tee forge-deploy-output.txt

unset DEPLOYER_PRIVATE_KEY

# Merged by name into deployment/deploys/<network>.json, so the DVN's entries
# are left alone and MyOFT is added beside them.
pnpm exec tsx deployment/scripts/save-deployed-addresses.ts
