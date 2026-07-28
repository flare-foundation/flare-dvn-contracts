#!/usr/bin/env bash
set -euo pipefail

# Usage: deployment/scripts/deploy-dvn.sh <network>
# Example: deployment/scripts/deploy-dvn.sh coston2
# Networks: coston2 | sepolia | base-sepolia | local

if [[ $# -ne 1 ]]; then
  echo "Usage: $0 <network>" >&2
  exit 2
fi

NETWORK="$1"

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
if [[ -z "${DEPLOYER_PRIVATE_KEY:-}" ]]; then
  echo "DEPLOYER_PRIVATE_KEY is required" >&2
  exit 2
fi

# Run forge script
# Outputs to forge-deploy-output.txt in root so save-deployed-addresses.ts can pick it up
forge script deployment/scripts/DeployDvnStack.s.sol:DeployDvnStack \
  --rpc-url "${!RPC_ENV_VAR}" \
  --private-key "$DEPLOYER_PRIVATE_KEY" \
  --offline \
  --sig "run(string)" "$NETWORK" \
  --broadcast | tee forge-deploy-output.txt

# The deployer key was only needed to sign the broadcast; drop it so the
# post-processing (and anything it loads) never inherits it.
unset DEPLOYER_PRIVATE_KEY

# pnpm exec runs the lockfile-pinned tsx from node_modules (no registry
# fetch); it fails loudly if dependencies are missing rather than downloading.
pnpm exec tsx deployment/scripts/save-deployed-addresses.ts
