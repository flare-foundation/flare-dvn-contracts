#!/usr/bin/env bash
set -euo pipefail

# Usage: deployment/scripts/prepare-dvn-upgrade.sh <network>
#
# Writes deployment/upgrades/<network>.json, the Safe batch in which the
# owner queues the upgrade of <network>'s DVN proxy to the implementation its
# record names, and the config's sources where one still names another
# address. It first rehearses the whole upgrade on a fork of the chain. Signs
# and sends nothing.

if [[ $# -ne 1 ]]; then
  echo "Usage: $0 <network>" >&2
  exit 2
fi

NETWORK="$1"
if [[ ! "$NETWORK" =~ ^[a-z0-9-]+$ ]]; then
  echo "Not a network name: $NETWORK" >&2
  exit 2
fi
# Before any check can fail, so a failed run never leaves an earlier
# candidate's batch to be signed.
BATCH="deployment/upgrades/$NETWORK.json"
UNCHECKED="deployment/upgrades/$NETWORK.unchecked.json"
rm -f "$BATCH" "$UNCHECKED" "$UNCHECKED.tmp"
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

# Nothing here signs.
unset DEPLOYER_PRIVATE_KEY

# The batch upgrades to whatever the record names, so that address must be a
# frozen reference build before anything is written. The verifier reads the
# artifacts, hence the build first.
forge build --offline
pnpm exec tsx deployment/scripts/verify-deployment.ts "$NETWORK" --implementation-only

# A simulation: the owner is impersonated on the fork, and nothing is signed.
forge script deployment/scripts/DeployDvnStack.s.sol:DeployDvnStack \
  --rpc-url "${!RPC_ENV_VAR}" \
  --offline \
  --sig "prepareUpgrade(string)" "$NETWORK"

# Transaction Builder warns on importing a batch without its checksum. The
# script writes the batch unchecked; it reaches the path that gets signed only
# by the rename, once checksummed, so an interrupted run leaves nothing there.
pnpm exec tsx deployment/scripts/checksum-safe-batch.ts "$UNCHECKED" \
  || { rm -f "$UNCHECKED"; exit 1; }
mv "$UNCHECKED" "$BATCH"
echo "Safe batch of the owner's calls: $BATCH"
