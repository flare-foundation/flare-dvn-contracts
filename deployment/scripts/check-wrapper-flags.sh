#!/usr/bin/env bash
set -uo pipefail

# Properties of the deploy wrappers that no Foundry test can reach, because
# they live in the wrapper rather than in the script it runs. Each is one
# deletion away from disappearing silently, and each is load-bearing for the
# documented recovery runbook or for deploying from the account the caller
# named.

WRAPPER="deployment/scripts/deploy-dvn.sh"
MOCK_WRAPPER="deployment/scripts/deploy-myoft.sh"
failed=0

check() { # description, grep pattern, [file]
  if grep -qE "$2" "${3:-$WRAPPER}"; then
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

# Gas limits from the chain's own estimate: forge's simulation prices by the
# compile target's rules, and a run on a repriced chain runs out of gas.
for wrapper in "$WRAPPER" "$MOCK_WRAPPER" "deployment/scripts/wire-myoft.sh"; do
  check "$(basename "$wrapper") passes --skip-simulation" '^[[:space:]]*--skip-simulation[[:space:]]*\\?[[:space:]]*$' "$wrapper"
done

# --resume replays the signed queue without re-simulating run(): none of the
# script's checks re-run and the address recorder gets nothing, after
# transactions may already have landed.
# Patterns are grepped against the wrapper's source, so $arg stays literal.
# shellcheck disable=SC2016
check "deploy-dvn.sh rejects --resume" '"\$arg"[[:space:]]*==[[:space:]]*--resume\*'
check "the --resume rejection exits nonzero" 'exit 2'

# The wrapper must actually consult the classifier, or the cases below prove
# nothing about a real run.
check "deploy-dvn.sh runs the signer preflight" '^signer_preflight '

# The gate before the record must read this run's addresses: without the
# flag it reads the record, which still holds the previous run's.
# shellcheck disable=SC2016
check "deploy-dvn.sh verifies this run's output" 'verify-deployment\.ts "\$NETWORK" --forge-output'
# The batch upgrades to whatever the record names, so that address is checked
# against the frozen builds before the batch is written.
# shellcheck disable=SC2016
check "prepare-dvn-upgrade.sh verifies the recorded implementation" \
  'verify-deployment\.ts "\$NETWORK" --implementation-only' "deployment/scripts/prepare-dvn-upgrade.sh"
# The path that gets signed only ever holds a checksummed batch: the script
# writes it unchecked elsewhere, and the rename after the checksum publishes
# it. An interrupted run can leave only the unchecked file and the checksum's
# partial write, which the next run clears before anything can fail.
# shellcheck disable=SC2016
check "prepare-dvn-upgrade.sh clears an interrupted run's files first" \
  '^rm -f "\$BATCH" "\$UNCHECKED" "\$UNCHECKED\.tmp"$' "deployment/scripts/prepare-dvn-upgrade.sh"
# shellcheck disable=SC2016
check "prepare-dvn-upgrade.sh checksums the unchecked batch" \
  'checksum-safe-batch\.ts "\$UNCHECKED"' "deployment/scripts/prepare-dvn-upgrade.sh"
# shellcheck disable=SC2016
check "prepare-dvn-upgrade.sh publishes the batch only by renaming it" \
  '^mv "\$UNCHECKED" "\$BATCH"$' "deployment/scripts/prepare-dvn-upgrade.sh"
if awk '/checksum-safe-batch\.ts "\$UNCHECKED"/ { c = NR } /^mv "\$UNCHECKED" "\$BATCH"$/ { m = NR } END { exit !(c && m && c < m) }' \
  deployment/scripts/prepare-dvn-upgrade.sh; then
  echo "ok    prepare-dvn-upgrade.sh renames only after the checksum"
else
  echo "FAIL  prepare-dvn-upgrade.sh renames only after the checksum" >&2
  failed=1
fi

# The mock's wrapper is a second front door to a deploy, with no
# canonical-deployer check behind it to catch a wrong signer after the fact -
# so the same classification has to run, and --resume has to be refused for the
# same reason: it logs nothing, and the recorder would re-read the last run's
# output and record that instead.
check "deploy-myoft.sh runs the signer preflight" '^signer_preflight ' "$MOCK_WRAPPER"
# shellcheck disable=SC2016
check "deploy-myoft.sh rejects --resume" '"\$arg"[[:space:]]*==[[:space:]]*--resume\*' "$MOCK_WRAPPER"
# Wiring sends from the token's owner, so the same signer hazard applies: a
# keystore variable outranking an explicit flag would sign these as the wrong
# account, and the script's own owner check would then stop it - after asking.
check "wire-myoft.sh runs the signer preflight" '^signer_preflight ' "deployment/scripts/wire-myoft.sh"

# ── Signer classification, executed rather than grepped ─────────────────────
#
# Forge binds ETH_KEYSTORE_ACCOUNT to --account and ETH_KEYSTORE to --keystore
# and resolves a keystore ahead of every other signer, so a stale variable
# outranks the flag on the command line. The wrapper cannot neutralize it -
# forge loads the environment file itself, afterwards, restoring anything
# unset here - so it refuses the combination instead. These cases pin that
# behaviour, and equally pin that ordinary arguments do not trip it.

# shellcheck source=deployment/scripts/signer-preflight.sh
source "$(dirname "${BASH_SOURCE[0]}")/signer-preflight.sh"

case_is() { # description, expected "rc:signer", env assignments..., -- args...
  local description="$1" expected="$2"
  shift 2
  local -a env_pairs=() args=()
  while [[ $# -gt 0 && "$1" != "--" ]]; do env_pairs+=("$1"); shift; done
  [[ $# -gt 0 ]] && shift
  args=("$@")

  local actual
  actual=$(
    unset ETH_KEYSTORE ETH_KEYSTORE_ACCOUNT
    for pair in ${env_pairs[@]+"${env_pairs[@]}"}; do export "${pair?}"; done
    SIGNER_SUPPLIED=0
    signer_preflight ${args[@]+"${args[@]}"} >/dev/null 2>&1
    echo "$?:$SIGNER_SUPPLIED"
  )
  if [[ "$actual" == "$expected" ]]; then
    echo "ok    $description"
  else
    echo "FAIL  $description (expected rc:signer $expected, got $actual)" >&2
    failed=1
  fi
}

# The bug this guard exists for: an explicitly named non-keystore signer
# alongside a keystore variable must stop the run, not proceed. Every spelling
# forge accepts counts, or the guard is only as good as the flag that happened
# to be tested.
case_is "--gcp with a keystore account is refused" "2:1" \
  ETH_KEYSTORE_ACCOUNT=stale -- --gcp --sender 0xabc
case_is "--ledger with a keystore path is refused" "2:1" \
  ETH_KEYSTORE=/tmp/ks -- --ledger --sender 0xabc
case_is "--interactive is refused (singular spelling)" "2:1" \
  ETH_KEYSTORE_ACCOUNT=stale -- --interactive
case_is "--interactives is refused (plural spelling)" "2:1" \
  ETH_KEYSTORE_ACCOUNT=stale -- --interactives 1

# ...but zero interactive keys is not a signer, in either spelling, so it may
# neither refuse the variable's run nor suppress the raw-key fallback.
case_is "--interactives 0 leaves the variable's signer alone" "0:1" \
  ETH_KEYSTORE_ACCOUNT=chosen -- --interactives 0
case_is "--interactives=0 leaves it alone too" "0:1" \
  ETH_KEYSTORE_ACCOUNT=chosen -- --interactives=0
case_is "--interactives 0 alone is not a signer" "0:0" -- --interactives 0
case_is "--interactives=0 alone is not a signer" "0:0" -- --interactives=0
case_is "--interactives 2 is still a signer" "2:1" \
  ETH_KEYSTORE_ACCOUNT=stale -- --interactives 2
case_is "--mnemonic-paths is refused" "2:1" \
  ETH_KEYSTORE_ACCOUNT=stale -- --mnemonic-paths /tmp/m
case_is "--gcp=value form is refused" "2:1" \
  ETH_KEYSTORE_ACCOUNT=stale -- --private-key=0xdead

# Short clusters must behave exactly like the long forms they abbreviate:
# forge parses -lv as -l -v, so it names a signer just as --ledger does.
case_is "the short -l form is refused" "2:1" \
  ETH_KEYSTORE_ACCOUNT=stale -- -l
case_is "the -lv cluster is refused" "2:1" \
  ETH_KEYSTORE_ACCOUNT=stale -- -lv
case_is "the -vt cluster is refused" "2:1" \
  ETH_KEYSTORE_ACCOUNT=stale -- -vt
case_is "the -i cluster is refused" "2:1" \
  ETH_KEYSTORE_ACCOUNT=stale -- -qi

# ...and a value attached to a value-taking short flag is not a cluster of
# flags. -D takes a level, so the t in "notes" is part of the value.
case_is "-Dnotes is not a signer despite the t" "0:1" \
  ETH_KEYSTORE_ACCOUNT=stale -- -Dnotes
case_is "-rURL is not a signer despite the r" "0:1" \
  ETH_KEYSTORE_ACCOUNT=stale -- -rhttp://localhost:8545

# A keystore flag and its own variable feed one field, so the flag wins and
# there is nothing to refuse.
case_is "--account with a keystore account is allowed" "0:1" \
  ETH_KEYSTORE_ACCOUNT=stale -- --account intended
case_is "--keystores with a keystore path is allowed" "0:1" \
  ETH_KEYSTORE=/tmp/ks -- --keystores /tmp/other

# Across fields forge itself refuses, citing a flag the caller never typed, so
# say which variable caused it while we still can.
case_is "--account with ETH_KEYSTORE is refused" "2:1" \
  ETH_KEYSTORE=/tmp/ks -- --account intended
case_is "--accounts with ETH_KEYSTORE is refused" "2:1" \
  ETH_KEYSTORE=/tmp/ks -- --accounts intended
case_is "--keystore with ETH_KEYSTORE_ACCOUNT is refused" "2:1" \
  ETH_KEYSTORE_ACCOUNT=stale -- --keystore /tmp/ks
case_is "--keystores with ETH_KEYSTORE_ACCOUNT is refused" "2:1" \
  ETH_KEYSTORE_ACCOUNT=stale -- --keystores /tmp/ks

# Auxiliary options supply no signing material, so they must neither abort a
# run that legitimately signs from the variable nor suppress the fallback key.
case_is "--mnemonic-indexes does not count as a signer" "0:1" \
  ETH_KEYSTORE_ACCOUNT=stale -- --mnemonic-indexes 0

# Without a variable set, everything proceeds; only the signer verdict differs.
case_is "--gcp alone is a signer" "0:1" -- --gcp
case_is "-l alone is a signer" "0:1" -- -l
case_is "a keystore variable alone is a signer" "0:1" ETH_KEYSTORE_ACCOUNT=only --
case_is "no signer at all" "0:0" -- --slow
case_is "--sender alone is not a signer" "0:0" -- --sender 0xabc
case_is "--mnemonic-indexes alone is not a signer" "0:0" -- --mnemonic-indexes 0
case_is "-Dnotes alone is not a signer" "0:0" -- -Dnotes

if [[ $failed -ne 0 ]]; then
  echo "" >&2
  echo "A deploy wrapper lost a guarantee the runbook depends on." >&2
  echo "Restore it, or update this check together with the runbook in docs/deployment.md." >&2
  exit 1
fi
