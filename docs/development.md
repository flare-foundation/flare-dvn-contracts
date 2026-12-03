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
CI job `validate-upgrade` runs the OpenZeppelin validator for present-version
hazards (constructor/initializer, unsafe operations, UUPS shape) and, with
`--requireReference`, for storage compatibility against the frozen reference
builds — see [The reference build](#the-reference-build) below. The constructor waiver suppresses the validator's constructor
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

## The reference build

`deployment/build-info-v1/` holds the frozen Foundry `build-info` of the first
production implementations, and `build-info-v2/` that of the verifier which
proves `JobAssigned`. `validate-upgrade` compares every candidate against
them with `--requireReference` — so a storage-layout break fails CI, by
field name, before it can reach an upgrade. Against v1 the verifier is
checked with renames allowed, for [one deliberate
rename](../deployment/reference-builds.md#allowed-renames). Which version each directory
describes, its checksum, compiler, toolchain and deployed addresses are recorded
in [`deployment/reference-builds.md`](../deployment/reference-builds.md).
`test/FdcVerifierDVNUpgradeFromV1.t.sol` also deploys v1's bytecode from it,
upgrades that proxy to the current implementation and reads its state back.

The gate is per contract and per reference. `--referenceBuildInfoDirs` only
makes snapshots available and compares nothing on its own, so each
(implementation, live version) pair is its own invocation in `package.json`.
When a further implementation version goes live, freeze it as the next
`build-info-vN/`, add its rows to the record and add invocations against it —
keeping the older ones for as long as any chain still runs them: a chain
upgrading straight from v1 to v3 needs v3 checked against v1, while a check
against v1 alone would miss v3 removing state that v2 added.

Two things to keep straight when freezing:

- The directory holds the snapshot alone; the validator parses every file in
  it as build-info. Its basename becomes the `--reference` prefix and must
  differ from `build-info`, or the run fails on a duplicate short name.
- `build:upgrade-info` skips tests and scripts. Their ASTs were over 80% of the
  snapshot and none of it is needed: the implementations' bytecode is
  byte-identical either way, and the build reproduces its checksum with the
  recorded toolchain in the same checkout path: build-info records absolute
  paths.

On-chain code differs from the compiled `deployedBytecode` only inside the
immutable ranges the snapshot lists — UUPS's `__self`, filled with the
implementation's own address at construction, and from v2 the verifier's
`endpoint`. Tying a deployed implementation to its snapshot therefore means
checking each immutable's value by name, read from the snapshot's own AST,
then zeroing those ranges on both sides and comparing, not comparing raw code
hashes.

Rehearsed on the real reference: an unchanged candidate passes, and a reorder
inside the `PauseState` namespace fails by name (`Deleted 'paused'` /
`Inserted 'paused'`) — the case `forge inspect` cannot see.
