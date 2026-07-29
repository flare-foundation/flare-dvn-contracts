#!/usr/bin/env bash
set -euo pipefail

# Usage: deployment/scripts/deploy-dvn.sh <network> [forge args...]
# Example: deployment/scripts/deploy-dvn.sh coston2
           deployment/scripts/deploy-dvn.sh flare
#          deployment/scripts/deploy-dvn.sh flare --account dvn-deployer --sender 0x...
#          deployment/scripts/deploy-dvn.sh flare --ledger --sender 0x...
# Networks: coston2 | sepolia | base-sepolia | local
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

# Convert network to uppercase and build env var name (dashes become underscores)
NETWORK_UPPER=$(echo "$NETWORK" | tr '[:lower:]-' '[:upper:]_')
RPC_ENV_VAR="${NETWORK_UPPER}_RPC_URL"

# Load env
if [[ -f .env ]]; then
  set -a
  source .env
  set +a
fi

# Validate required envs (bash indirect expansion)
if [[ -z "${!RPC_ENV_VAR:-}" ]]; then
  echo "$RPC_ENV_VAR is required" >&2
  exit 2
fi
# A caller-supplied signer flag replaces the raw key entirely.
SIGNER_SUPPLIED=0
for arg in ${FORGE_ARGS[@]+"${FORGE_ARGS[@]}"}; do
  case "$arg" in
    --private-key|--private-keys|--interactive|--account|--accounts|--keystore|--keystores \
      |--ledger|--trezor|--aws|--gcp|--mnemonic*)
      SIGNER_SUPPLIED=1
      ;;
  esac
done

if [[ $SIGNER_SUPPLIED -eq 0 ]]; then
  if [[ -z "${DEPLOYER_PRIVATE_KEY:-}" ]]; then
    echo "DEPLOYER_PRIVATE_KEY is required unless a signer flag is given" >&2
    echo "  e.g. $0 $NETWORK --account <name> --sender <address>" >&2
    exit 2
  fi
  FORGE_ARGS+=(--private-key "$DEPLOYER_PRIVATE_KEY")
fi

# Run forge script
# Outputs to forge-deploy-output.txt in root so save-deployed-addresses.ts can pick it up
forge script deployment/scripts/DeployDvnStack.s.sol:DeployDvnStack \
  --rpc-url "${!RPC_ENV_VAR}" \
  --offline \
  --sig "run(string)" "$NETWORK" \
  --broadcast \
  ${FORGE_ARGS[@]+"${FORGE_ARGS[@]}"} | tee forge-deploy-output.txt

# The deployer key was only needed to sign the broadcast; drop it so the
# post-processing (and anything it loads) never inherits it. Harmless when a
# signer flag was used instead and the variable was never set.
unset DEPLOYER_PRIVATE_KEY

# pnpm exec runs the lockfile-pinned tsx from node_modules (no registry
# fetch); it fails loudly if dependencies are missing rather than downloading.
pnpm exec tsx deployment/scripts/save-deployed-addresses.ts
