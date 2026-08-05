// SPDX-License-Identifier: MIT
pragma solidity ^0.8.35;

/**
 * @title ICreate3Factory
 * @notice flare-smart-contracts-v2's `Create3Factory`: CREATE3 deployment
 *         whose address depends only on (factory, caller, salt), with salts
 *         namespaced per caller. The contract lives in that repository; this
 *         is only the ABI the deploy script calls.
 */
interface ICreate3Factory {
    /**
     * @notice Deploys `_initCode` under the caller-scoped `_salt`; the init
     *         code does not influence the address. Reverts when the
     *         (deployer, salt) pair was already used, and when the init code
     *         returns no runtime code.
     * @return _deployed The address deployed to, equal to `computeAddress`.
     */
    function deploy(
        bytes32 _salt,
        bytes calldata _initCode
    )
        external payable
        returns (address _deployed);

    /**
     * @notice The address `_deployer` reaches with `_salt`, on every chain
     *         where the factory holds its canonical address.
     */
    function computeAddress(
        address _deployer,
        bytes32 _salt
    )
        external view
        returns (address);
}
