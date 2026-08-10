#!/usr/bin/env bash
set -euo pipefail

# Two properties of deploy-dvn.sh that no Foundry test can reach, because they
# live in the wrapper rather than in the script it runs. Both are one deletion
# away from disappearing silently, and both are load-bearing for the documented
# recovery runbook, so CI asserts they are still there.

WRAPPER="deployment/scripts/deploy-dvn.sh"
failed=0

check() { # description, grep pattern
  if grep -qE "$2" "$WRAPPER"; then
    echo "ok    $1"
  else
    echo "FAIL  $1" >&2
    failed=1
  fi
}

# Serialized broadcast: each transaction is sent only after its predecessor
# confirmed and succeeded, so an on-chain revert stops the run instead of
# letting later transactions land against missing state.
check "deploy-dvn.sh passes --slow" '^[[:space:]]*--slow[[:space:]]*\\?[[:space:]]*$'

# --resume replays the signed queue without re-simulating run(): none of the
# script's checks re-run and the address recorder gets nothing, after
# transactions may already have landed.
# Patterns are grepped against the wrapper's source, so $arg stays literal.
# shellcheck disable=SC2016
check "deploy-dvn.sh rejects --resume" '"\$arg"[[:space:]]*==[[:space:]]*--resume\*'
check "the --resume rejection exits nonzero" 'exit 2'

if [[ $failed -ne 0 ]]; then
  echo "" >&2
  echo "$WRAPPER lost a flag guarantee the deploy runbook depends on." >&2
  echo "Restore it, or update this check together with the runbook in AGENTS.md." >&2
  exit 1
fi
