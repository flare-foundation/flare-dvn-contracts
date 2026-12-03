# Reference builds

Frozen Foundry `build-info` snapshots, one directory per implementation version
that is live on some chain. `validate-upgrade` compares every candidate against
them with `--requireReference`, so a storage-layout break fails CI by field name
before it can reach an upgrade. Each directory holds its snapshot alone — the
validator parses every file in it as build-info — which is why this record
lives beside the directories rather than inside them.

## Immutables

Each immutable in a snapshot is checked by name, read from that snapshot's
own AST, since AST ids are numbered per build: `__self` must hold the
implementation's own address, and the verifier's `endpoint` (from v2) the
chain config's `endpointV2`. An immutable with any other name fails the
match, so a version that adds one has to extend the check.

## Allowed renames

`FdcVerifierDVN` is validated with `--unsafeAllowRenames`, for one rename:
`SrcConfig.srcEndpointV2` became `srcDvn`, same slot and type, when the DVN
moved from proving `PacketSent` to proving its own `JobAssigned` log. The
validator's `@custom:oz-renamed-from` annotation cannot express it, since solc
keeps no documentation on struct members. The flag also hides two fields of
one type swapping names, so only the v1 comparison carries it: candidates are
compared against v2 without it. Drop it when no chain runs v1 and v1 leaves
the references.

## build-info-v2

| | |
|---|---|
| Source commit | `e4cb559b5a4396a4be2692d71e11c29b7d003a2b` |
| Snapshot | `deployment/build-info-v2/0e05df3ae30b561c.json` |
| sha256 | `22367ebbc9e4ad20ec04ca4288ca49e5d387de996cefafcbfcebac67adb497b2` |
| Compiler | solc 0.8.35, via-ir, optimizer 200 runs, cancun — the `foundry.toml` default profile, which `upgrade_validation` inherits |
| Toolchain | forge 1.8.3, commit `cae51ad458f6abb64852b7709eb784352429825d` |
| Build | `pnpm build:upgrade-info`, run on the source commit's tree. Reproducible in the same checkout path: a second build there matches the sha256. Build-info records absolute paths, so a build elsewhere has another digest, with the same executable code and storage layout |

The verifier that proves its own `JobAssigned` log. It keeps v1's storage,
with `SrcConfig.srcEndpointV2` renamed `srcDvn`, and adds the `endpoint`
immutable. The fee lib did not change, and its deployments stay on v1. The
snapshot is larger than v1's because the tree now also holds the mock OFT, its
script and more test helpers, which the build compiles: `--skip test --skip
script` leaves out only `*.t.sol` and `*.s.sol` files.

| Implementation | keccak256 of `deployedBytecode` | immutable ranges (offset, length) |
|---|---|---|
| `FdcVerifierDVN` | `0x66ac19d9be751c255fc68d0ed45266cf88898f8d18e0056d93c5fa72240efc42` | `endpoint` (3496, 32), (5161, 32); `__self` (5257, 32), (5445, 32) |

### Deployments

Matched by `pnpm verify_dvn <network>`, as for v1 below.

| Chain | Implementation | Address | Matched |
|---|---|---|---|
| Coston2 | `FdcVerifierDVN` | `0xf386Fc009F24DdaDbB94Db63e200210E9d3aE474` | 2026-11-30, 51/51 |
| Sepolia | `FdcVerifierDVN` | `0xf386Fc009F24DdaDbB94Db63e200210E9d3aE474` | 2026-11-30, 52/52 |
| Arbitrum Sepolia | `FdcVerifierDVN` | `0xf386Fc009F24DdaDbB94Db63e200210E9d3aE474` | 2026-11-30, 52/52 |

## build-info-v1

| | |
|---|---|
| Source commit | `7112ed35815101389203febde1546d80788e9f3a` |
| Snapshot | `deployment/build-info-v1/a3e95395eaa62516.json` |
| sha256 | `0d71458b7914d13b1f3e9c981ba3fb547cfea0f4960543c92d200bcaf9e5cf98` |
| Compiler | solc 0.8.35, via-ir, optimizer 200 runs, cancun — the `foundry.toml` default profile, which `upgrade_validation` inherits |
| Toolchain | forge 1.8.0-nightly, commit `eb4bf9b4a0ca13f5e3ed5b5be221f37bff56a4f9` |
| Build | `FOUNDRY_PROFILE=upgrade_validation forge clean && FOUNDRY_PROFILE=upgrade_validation forge build --skip test --skip script`, run on the source commit's tree. Reproducible: a rebuild with the recorded toolchain matches the sha256. The flags matter — without `--skip` the full build has a different checksum — and `pnpm build:upgrade-info` gained them in the commit that introduced this record, so the source commit's own script would not reproduce it |

Compiled runtime bytecode, read from the snapshot:

| Implementation | keccak256 of `deployedBytecode` | immutable ranges (offset, length) |
|---|---|---|
| `FdcVerifierDVN` | `0xa3bab0d6ddec6acaf296ef1982eee459b797a4c16bcbf769cec51d8f96eed3c5` | (4411, 32), (4597, 32) |
| `FdcDVNFeeLib` | `0xf8067a3346b26d698864ead5a0bcc75ef9ba3200f3d69747cb67c0ab3cf102fa` | (2584, 32), (2768, 32) |

On-chain code differs from the compiled bytes inside the immutable ranges:
UUPS's `__self`, filled with the implementation's own address at construction.
The compiled object holds zeros there, so a raw codehash comparison never
matches and proves nothing.

It can also differ in the metadata solc appends, which hashes the sources and
settings - remappings included - and so moves when a dependency is added for
an unrelated contract without a byte that runs changing. The comparison
therefore zeroes the immutable ranges and strips the metadata - recognized by
decoding it as the map solc writes, never by searching for it, since the bytes
it contains can occur in code - and ties a
deployed implementation's *executable code* to this snapshot: the code that
runs, and with it the storage layout the upgrade gate guards. The hashes above
are of the compiled object as built; an implementation built with other
remappings matches without hashing to them.

### Deployments

`pnpm verify_dvn <network>` performs that comparison against every
`build-info-v*/` and names the one it matched, so these rows are re-checkable
rather than a claim recorded once.

| Chain | Implementation | Address | Matched |
|---|---|---|---|
| Coston2 | `FdcDVNFeeLib` | `0xE6Cddc6C09a0364D5e2c0d39d878578Aa7fB1b8b` | 2026-09-10, 36/36 |
| Sepolia | `FdcDVNFeeLib` | `0xE6Cddc6C09a0364D5e2c0d39d878578Aa7fB1b8b` | 2026-09-10, 37/37 |
| Arbitrum Sepolia | `FdcDVNFeeLib` | `0xE6Cddc6C09a0364D5e2c0d39d878578Aa7fB1b8b` | 2026-09-29, 42/42 |

Each implementation carries the same address on all three chains. Only the
DVN proxy is deterministic by construction; the implementations and the
fee-lib proxy are nonce deployments that coincided because the canonical
account ran the same sequence on each. Nothing preserves that, so do not treat
a shared implementation address as an invariant - the comparison above is what
ties code to this snapshot. Arbitrum Sepolia shows how thin the coincidence is:
rehearsed with no destinations configured, its run skipped one transaction and
the DVN implementation came out one nonce earlier, at another address.

Arbitrum Sepolia's implementations match this snapshot's executable code but
not its metadata. They were built from a tree whose remappings had since
changed, which moves every contract's metadata without changing a byte that
runs.
