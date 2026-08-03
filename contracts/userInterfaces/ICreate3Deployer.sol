// SPDX-License-Identifier: MIT
pragma solidity >=0.8.4 <0.9;

/**
 * @title ICreate3Deployer
 * @notice Deterministic deployment whose address is independent of the deployed
 *         contract's creation code, so the same (deployer, salt) pair yields the
 *         same address on every chain even when constructor arguments differ.
 */
interface ICreate3Deployer {


    /**
     * @notice Reverts when this deployer and salt already hold a contract.
     *         Failures inside the deployment itself surface as OpenZeppelin's
     *         `Create3EmptyBytecode` or `FailedDeployment`, or as the
     *         constructor's own revert, which `Create3` re-raises.
     *         Addresses are single-use: the child deploys from nonce 1 once.
     * @param salt The salt as supplied by the caller, before namespacing.
     */
    error SaltAlreadyUsed(
        bytes32 salt
    );

    /**
     * @notice Reverts when the creation code ran successfully but returned no
     *         runtime code. Accepting that would spend the salt's single use
     *         on an empty account: `deploy` would report the address free
     *         while a retry dies inside OpenZeppelin. Reverting instead rolls
     *         the whole deployment back, so the salt stays usable.
     */
    error EmptyRuntimeCode();



    /**
     * @notice Deploys `_creationCode` at an address fixed by the caller and
     *         `_salt` alone.
     * @param _salt Caller-chosen salt; namespaced by `msg.sender`, so one
     *        account's salts cannot be claimed by another.
     * @param _creationCode Init code, constructor arguments appended. Unlike
     *        CREATE2 this does not affect the address.
     * @return _deployed The address deployed to, equal to `addressOf`.
     */
    function deploy(
        bytes32 _salt,
        bytes calldata _creationCode
    )
        external
        returns (address _deployed);

    /**
     * @notice The address `_deployer` reaches with `_salt`, whether or not
     *         anything is deployed there yet.
     * @param _deployer The account that would call `deploy`.
     * @param _salt The salt it would pass.
     */
    function addressOf(
        address _deployer,
        bytes32 _salt
    )
        external view
        returns (address);
}
