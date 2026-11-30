#!/usr/bin/env bash
set -euo pipefail

# Usage: deployment/scripts/deploy-dvn.sh <network> [--implementation-only] [forge args...]
# Networks: coston2 | sepolia | arbitrum-sepolia | flare | ethereum | local, or
# <chain>-staging for that chain's staging stack
#
# Examples:
#   deployment/scripts/deploy-dvn.sh coston2
#   deployment/scripts/deploy-dvn.sh coston2 --account dvn-deployer --sender 0x...
#   deployment/scripts/deploy-dvn.sh coston2 --ledger --sender 0x...
#
# --implementation-only deploys a new verifier implementation for the
# deployed stack to upgrade to, and records it in place of the old one. Any
# account may sign it.
#
# Extra arguments are passed through to `forge script`. Supply your own signer
# flag and DEPLOYER_PRIVATE_KEY is neither required nor used, so a keystore or
# hardware wallet works without leaving the wrapper - and therefore without
# skipping the address recorder below.

if [[ $# -lt 1 ]]; then
  echo "Usage: $0 <network> [forge args...]" >&2
  exit 2
fi

NETWORK="$1"
shift
FORGE_ARGS=()
SCRIPT_SIG="run(string)"
VERIFY_MODE=()
for arg in ${@+"$@"}; do
  if [[ "$arg" == "--implementation-only" ]]; then
    SCRIPT_SIG="deployImplementation(string)"
    VERIFY_MODE=(--implementation-only)
  else
    FORGE_ARGS+=("$arg")
  fi
done

# --resume replays the signed broadcast queue without re-simulating run():
# the network and canonical-signer checks would not re-run, nothing would be
# logged for the address recorder, and it would then fail after transactions
# may already have landed. Recover by re-running instead - a rerun deploys a
# fresh fee lib, abandoning whatever the earlier attempt left - but only
# after every
# submitted receipt is resolved: an in-flight DVN transaction could consume
# the CREATE3 salt while the retry broadcasts.
for arg in ${FORGE_ARGS[@]+"${FORGE_ARGS[@]}"}; do
  if [[ "$arg" == --resume* ]]; then
    echo "--resume skips the script's own checks and the address recorder." >&2
    echo "Re-run the deployment instead - only after every submitted receipt is resolved" >&2
    echo "and the predicted DVN address is still codeless." >&2
    exit 2
  fi
done

# Build the chain's env var name (uppercase, dashes become underscores): both
# stacks on a chain share its RPC.
CHAIN="${NETWORK%-staging}"
NETWORK_UPPER=$(echo "$CHAIN" | tr '[:lower:]-' '[:upper:]_')
RPC_ENV_VAR="${NETWORK_UPPER}_RPC_URL"

# Load env
if [[ -f .env ]]; then
  set -a
  # shellcheck disable=SC1091
  source .env
  set +a
fi

# Validate required envs (bash indirect expansion)
if [[ -z "${!RPC_ENV_VAR:-}" ]]; then
  echo "$RPC_ENV_VAR is required" >&2
  exit 2
fi
# A caller-supplied signer replaces the raw key entirely. Which arguments count,
# and which combination is refused outright, live in signer-preflight.sh so the
# classification can be tested directly rather than inferred from a deployment.
# shellcheck source=deployment/scripts/signer-preflight.sh
source "$(dirname "${BASH_SOURCE[0]}")/signer-preflight.sh"
signer_preflight ${FORGE_ARGS[@]+"${FORGE_ARGS[@]}"} || exit $?

if [[ $SIGNER_SUPPLIED -eq 0 ]]; then
  if [[ -z "${DEPLOYER_PRIVATE_KEY:-}" ]]; then
    echo "DEPLOYER_PRIVATE_KEY is required unless a signer is supplied" >&2
    echo "  e.g. $0 $NETWORK --account <name> --sender <address>" >&2
    echo "  or:  $0 $NETWORK --ledger --sender <address>" >&2
    exit 2
  fi
  FORGE_ARGS+=(--private-key "$DEPLOYER_PRIVATE_KEY")
fi

# Run forge script
# Outputs to forge-deploy-output.txt in root so save-deployed-addresses.ts can pick it up
# --slow sends each transaction only after its predecessor confirmed and
# succeeded. Without it, an on-chain revert mid-sequence does not stop the
# rest: configuration calls to a proxy that never deployed succeed as no-ops
# against a codeless address, and the DVN proxy can land half-wired at its
# canonical address.
# --skip-simulation takes each gas limit from the chain's own estimate. forge's
# simulation prices by the compile target's rules, which a chain that has since
# repriced state outruns: on Sepolia it underprices a deployment about 7x.
forge script deployment/scripts/DeployDvnStack.s.sol:DeployDvnStack \
  --rpc-url "${!RPC_ENV_VAR}" \
  --offline \
  --slow \
  --skip-simulation \
  --sig "$SCRIPT_SIG" "$NETWORK" \
  --broadcast \
  ${FORGE_ARGS[@]+"${FORGE_ARGS[@]}"} | tee forge-deploy-output.txt

# The deployer key was only needed to sign the broadcast; drop it so the
# post-processing (and anything it loads) never inherits it. Harmless when a
# signer flag was used instead and the variable was never set.
unset DEPLOYER_PRIVATE_KEY

# Verify what actually landed before recording it: the broadcast is final
# either way, but the curated record must state verified chain state, not
# simulation output. A mismatch aborts here and the recorder never runs.
# --forge-output checks this run's addresses, not the record's.
# pnpm exec runs the lockfile-pinned tsx from node_modules (no registry
# fetch); it fails loudly if dependencies are missing rather than downloading.
pnpm exec tsx deployment/scripts/verify-deployment.ts "$NETWORK" --forge-output ${VERIFY_MODE[@]+"${VERIFY_MODE[@]}"}
pnpm exec tsx deployment/scripts/save-deployed-addresses.ts
