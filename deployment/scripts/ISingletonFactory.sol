// SPDX-License-Identifier: MIT
pragma solidity ^0.8.35;

/**
 * @title ISingletonFactory
 * @notice EIP-2470's factory, the deployment path for anything that must hold
 *         the same address on every chain. It sits at one address on every
 *         chain its pre-signed deployment transaction has been pushed to -
 *         which is a chain-by-chain fact to verify, not a given.
 */
interface ISingletonFactory {
    /**
     * @notice CREATE2-deploys `_initCode` under `_salt`.
     * @return _deployed The deployed address, or zero when already taken.
     */
    function deploy(
        bytes memory _initCode,
        bytes32 _salt
    )
        external
        returns (address _deployed);
}
