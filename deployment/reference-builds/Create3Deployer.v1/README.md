# Create3Deployer v1 - frozen-build reference

`input.json` is the exact solc standard-JSON input that reproduces the
frozen creation code in `deployment/scripts/Create3DeployerCode.sol`. Those
bytes are the definition - every proxy address derives from them through
CREATE2 - so they must stay reproducible after the source tree moves on:
dependency bumps, remapping changes or comment edits all move the metadata
hash at the end of the bytecode, and with it the address.

Reproduce with solc `0.8.35+commit.47b9dedd` (the binary forge manages
under `~/.svm/0.8.35/`):

```bash
solc --standard-json input.json > output.json
```

Expected, under the contract's `evm` section in the output:

- creation code: 829 bytes, keccak256
  `0xfbfa7a9d3d306f48894e752bab649f2185c16eb9fb8c4641249250fa45650e79`
- runtime code: 803 bytes, keccak256
  `0x1e7149aa56cbfb78f5559312c8a648569ebf95caa9d9380bb301ac6e1a9d4667`,
  pinned as `CREATE3_DEPLOYER_CODE_HASH` in `DeployDvnStack.s.sol`
- through the EIP-2470 factory under the salt
  `keccak256("flare.dvn.Create3Deployer.v1")`, the creation code lands at
  `0x4FAE96038011841666FCE9F1AB9A651aB324fC97`, pinned as
  `CREATE3_DEPLOYER`

The input embeds the compilation unit's six sources verbatim together with
the exact remappings, optimizer, `viaIR`, EVM version and metadata
settings; sources and remappings feed the metadata hash, so a reproduction
must use them unchanged. Verified byte-for-byte against the frozen blob on
2026-08-03.

If `Create3Deployer.sol` ever changes after a deployment, freeze the new
build as a new version - new salt, new directory - rather than editing
this one: these bytes describe contracts already on-chain.
