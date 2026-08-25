# Development guide

For changing this code rather than running it. Deploying is
[the deployment guide](./deployment.md); operating a live stack is
[the operator runbook](./operations.md), whose Upgrades section covers the
procedure this page's rules constrain.

## Storage and upgrade safety

Storage in both implementations must be preserved across upgrades: append only
to sequential storage, append only within each existing ERC-7201 namespace
schema, and give any new namespaced module a unique derived slot. The rule
binds once an implementation is live: the enumerable eid sets were appended
last, before any deployment, and `test/SequentialStorageLayout.t.sol` pins
every slot and offset - the sets' two slots each included - so a later
change has to be deliberate. The blocking
CI job `validate-upgrade` currently runs the OpenZeppelin validator **without a
reference build**: it checks present-version hazards (constructor/initializer,
unsafe operations, UUPS shape) but does not yet diff storage against a deployed
implementation. The constructor waiver suppresses the validator's constructor
check, so the `testImplementationCannotBeInitialized` tests — not the validator
— guard `_disableInitializers()`. The validator reads the annotated ERC-7201
namespace schemas; `test/StorageNamespaces.t.sol` separately asserts the
hand-derived timelock and pause slots are correct, pairwise distinct, and
collision-free with the proxy slots, and pins every field's slot and offset
inside both.

## Populating state a new version adds

A proxy upgrade runs no constructor
and cannot re-run `initialize`, so an appended field reads zero until something
writes it. Ship the migration in the new implementation under
`reinitializer(N)` and pass it as `upgradeToAndCall` data, so the
implementation swap and the write land in one transaction. Four things are easy
to get wrong, and `test/utils/FdcVerifierUpgradeMock.sol` is the worked
example:

- **Do not gate it `onlyOwner`.** A timelocked `upgradeToAndCall` is replayed
  by `executeTimelockedCall` as a proxy self-call, so `msg.sender` inside the
  migration the proxy delegates into is the proxy itself. Guard
  `msg.sender == owner() || msg.sender == address(this)`.
- **The guard is mandatory, not defensive.** An upgrade executed without
  migration data leaves the reinitializer version unspent, so the function
  stays callable by anyone and the caller picks the value.
  `testMigrationReinitializerRejectsStranger` pins this.
- **Annotate it `@custom:oz-upgrades-validate-as-initializer`.** The validator
  skips a reinitializer by default and says so on every run, so an unannotated
  migration goes unchecked.
- **Idempotence is not a substitute** unless the migration derives what it
  writes from existing state. A caller-supplied value cannot be idempotent, and
  a hand-rolled `require(field == 0)` breaks when zero is the intended value.

## Capturing the reference build

**At the first production deployment, do this before anything else.** Copy
`artifacts-upgrades/build-info` for the deployed implementations into a
tracked, version-named directory: CI artifacts expire in a day and
`artifacts-upgrades/` is untracked, so the window closes with the broadcast and
reference validation becomes impossible for every later upgrade. Then add it to
the gate, per contract:

```sh
npx openzeppelin-upgrades-core validate artifacts-upgrades/build-info \
  --contract contracts/dvn/implementation/FdcDVNFeeLib.sol:FdcDVNFeeLib \
  --referenceBuildInfoDirs deployment/build-info-v1 \
  --reference build-info-v1:FdcDVNFeeLib \
  --requireReference
```

The reference directory's basename becomes the `--reference` prefix and must
differ from `build-info`, or the run fails on a duplicate short name. Rehearsed
against a snapshot of a build that was never deployed: an unchanged candidate
passes, and both a sequential reorder and a reorder inside the `PauseState`
namespace fail by name (`Deleted 'pausers'` / `Inserted 'pausers'`).
