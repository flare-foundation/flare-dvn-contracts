# Reference builds

Frozen Foundry `build-info` snapshots, one directory per implementation version
that is live on some chain. `validate-upgrade` compares every candidate against
them with `--requireReference`, so a storage-layout break fails CI by field name
before it can reach an upgrade. Each directory holds its snapshot alone — the
validator parses every file in it as build-info — which is why this record
lives beside the directories rather than inside them.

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

On-chain code differs from the compiled bytes only inside the immutable ranges:
UUPS's `__self`, filled with the implementation's own address at construction.
The compiled object holds zeros there, so the hashes above are what on-chain
code hashes to once those ranges are zeroed. A raw codehash comparison never
matches and proves nothing; the masked one ties a deployed implementation to
this exact compilation.

### Deployments

Filled in as implementations land. `pnpm verify_dvn <network>` performs the
masked comparison against every `build-info-v*/` and reports which one the
deployed implementation is.

| Chain | Implementation | Address | Masked hash matches |
|---|---|---|---|
| Coston2 | `FdcVerifierDVN` | — | pending |
| Coston2 | `FdcDVNFeeLib` | — | pending |
| Sepolia | `FdcVerifierDVN` | — | pending |
| Sepolia | `FdcDVNFeeLib` | — | pending |
