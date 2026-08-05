// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

/**
 * @title KeylessCreate2DeployerCode
 * @notice The keyless CREATE2 deployer's runtime code, byte for byte as it
 *         sits on-chain (read from Flare and Ethereum, identical), so a test
 *         can `vm.etch` the real deployer at its canonical address. The
 *         deploy script pins its code hash, so a lookalike would not do; and
 *         since the deployer is stateless, its runtime code is all there is
 *         to place.
 */
library KeylessCreate2DeployerCode {
    bytes internal constant RUNTIME =
        hex"7fffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff"
        hex"e03601600081602082378035828234f58015156039578182fd5b808252505050"
        hex"6014600cf3";
}
