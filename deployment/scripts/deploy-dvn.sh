#!/usr/bin/env bash
set -euo pipefail

# Usage: deployment/scripts/deploy-dvn.sh <network> [forge args...]
# Networks: coston2 | sepolia | base-sepolia | local
#
# Examples:
#   deployment/scripts/deploy-dvn.sh coston2
#   deployment/scripts/deploy-dvn.sh coston2 --account dvn-deployer --sender 0x...
#   deployment/scripts/deploy-dvn.sh coston2 --ledger --sender 0x...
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
FORGE_ARGS=(${@+"$@"})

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

# Convert network to uppercase and build env var name (dashes become underscores)
NETWORK_UPPER=$(echo "$NETWORK" | tr '[:lower:]-' '[:upper:]_')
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
# A caller-supplied signer replaces the raw key entirely. Every spelling forge
# accepts counts: long and short flags, the --flag=value form (hence the
# trailing *), and the two keystore environment variables. Miss one and the
# caller is told a raw key is required while holding a perfectly good signer.
# --sender is deliberately absent: it names an address without supplying
# signing material.
SIGNER_SUPPLIED=0
for arg in ${FORGE_ARGS[@]+"${FORGE_ARGS[@]}"}; do
  case "$arg" in
    --private-key*|--account*|--keystore*|--mnemonic*|--interactive* \
      |--ledger|--trezor|--aws|--gcp|--turnkey|--unlocked \
      |--browser|--session-interactive|--session-trezor)
      SIGNER_SUPPLIED=1
      ;;
    -[!-]*)
      # A short cluster: forge parses -lv as -l -v and -i1 as -i 1, so look
      # inside it rather than matching the whole argument. A cluster carrying an
      # unrelated i, l or t would be treated as a signer and leave the key off;
      # that direction fails loudly with a usable message, appending it silently
      # does not.
      case "$arg" in *[ilt]*) SIGNER_SUPPLIED=1 ;; esac
      ;;
  esac
done
if [[ -n "${ETH_KEYSTORE:-}" || -n "${ETH_KEYSTORE_ACCOUNT:-}" ]]; then
  SIGNER_SUPPLIED=1
fi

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
forge script deployment/scripts/DeployDvnStack.s.sol:DeployDvnStack \
  --rpc-url "${!RPC_ENV_VAR}" \
  --offline \
  --slow \
  --sig "run(string)" "$NETWORK" \
  --broadcast \
  ${FORGE_ARGS[@]+"${FORGE_ARGS[@]}"} | tee forge-deploy-output.txt

# The deployer key was only needed to sign the broadcast; drop it so the
# post-processing (and anything it loads) never inherits it. Harmless when a
# signer flag was used instead and the variable was never set.
unset DEPLOYER_PRIVATE_KEY

# Verify what actually landed before recording it: the broadcast is final
# either way, but the curated record must state verified chain state, not
# simulation output. A mismatch aborts here and the recorder never runs.
# pnpm exec runs the lockfile-pinned tsx from node_modules (no registry
# fetch); it fails loudly if dependencies are missing rather than downloading.
pnpm exec tsx deployment/scripts/verify-deployment.ts "$NETWORK"
pnpm exec tsx deployment/scripts/save-deployed-addresses.ts
