// SPDX-License-Identifier: MIT
pragma solidity >=0.8.4 <0.9;

/**
 * @title IPausableWithRoles
 * @notice Role-gated pause switch: pausers can pause and unpausers can unpause
 *         immediately (incident response), while the owner manages both role
 *         sets through the timelock.
 * @dev Only entry points the implementation guards with the pause modifier are
 *      disabled while paused; other functions keep working.
 */
interface IPausableWithRoles {

    /**
     * @notice Emitted when the contract is paused.
     * @param account The pauser that triggered the pause.
     */
    event Paused(
        address indexed account
    );

    /**
     * @notice Emitted when the contract is unpaused.
     * @param account The unpauser that triggered the unpause.
     */
    event Unpaused(
        address indexed account
    );

    /**
     * @notice Emitted when a pauser is added.
     * @param account The pauser address.
     */
    event PauserAdded(
        address indexed account
    );

    /**
     * @notice Emitted when a pauser is removed.
     * @param account The pauser address.
     */
    event PauserRemoved(
        address indexed account
    );

    /**
     * @notice Emitted when an unpauser is added.
     * @param account The unpauser address.
     */
    event UnpauserAdded(
        address indexed account
    );

    /**
     * @notice Emitted when an unpauser is removed.
     * @param account The unpauser address.
     */
    event UnpauserRemoved(
        address indexed account
    );

    /**
     * @notice Reverts when a paused-guarded function is called while paused.
     */
    error IsPaused();

    /**
     * @notice Reverts when the caller is not a pauser.
     * @param account The caller address.
     */
    error NotPauser(
        address account
    );

    /**
     * @notice Reverts when the caller is not an unpauser.
     * @param account The caller address.
     */
    error NotUnpauser(
        address account
    );

    /**
     * @notice Reverts when the address is already a pauser.
     * @param account The address.
     */
    error PauserAlreadyAdded(
        address account
    );

    /**
     * @notice Reverts when the address is already an unpauser.
     * @param account The address.
     */
    error UnpauserAlreadyAdded(
        address account
    );

    /**
     * @notice Sets the pause flag immediately. Only callable by a pauser.
     */
    function pause() external;

    /**
     * @notice Clears the pause flag immediately. Only callable by an unpauser.
     */
    function unpause() external;

    /**
     * @notice Adds pauser addresses. Owner-only and timelocked.
     * @param _pausers The addresses to grant the pauser role.
     */
    function addPausers(
        address[] calldata _pausers
    )
        external;

    /**
     * @notice Removes pauser addresses. Owner-only and timelocked.
     * @param _pausers The addresses to revoke the pauser role from.
     */
    function removePausers(
        address[] calldata _pausers
    )
        external;

    /**
     * @notice Adds unpauser addresses. Owner-only and timelocked.
     * @param _unpausers The addresses to grant the unpauser role.
     */
    function addUnpausers(
        address[] calldata _unpausers
    )
        external;

    /**
     * @notice Removes unpauser addresses. Owner-only and timelocked.
     * @param _unpausers The addresses to revoke the unpauser role from.
     */
    function removeUnpausers(
        address[] calldata _unpausers
    )
        external;

    /**
     * @notice Returns whether the contract is paused.
     * @return True if paused.
     */
    function isPaused() external view returns (bool);

    /**
     * @notice Returns whether an address is a pauser.
     * @param _account The address to check.
     * @return True if the address is a pauser.
     */
    function isPauser(
        address _account
    )
        external view
        returns (bool);

    /**
     * @notice Returns whether an address is an unpauser.
     * @param _account The address to check.
     * @return True if the address is an unpauser.
     */
    function isUnpauser(
        address _account
    )
        external view
        returns (bool);

    /**
     * @notice Returns all pauser addresses.
     * @return The list of pausers.
     */
    function getPausers() external view returns (address[] memory);

    /**
     * @notice Returns all unpauser addresses.
     * @return The list of unpausers.
     */
    function getUnpausers() external view returns (address[] memory);
}
