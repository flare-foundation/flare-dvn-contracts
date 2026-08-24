// SPDX-License-Identifier: MIT
pragma solidity >=0.8.4 <0.9;

import {IPausableWithRoles} from "../../userInterfaces/IPausableWithRoles.sol";

/**
 * @title IIPausableWithRoles
 * @notice Internal interface for `PausableWithRoles`: the owner-only
 *         role-management surface — timelocked except `removeUnpausers` —
 *         on top of the user-facing `IPausableWithRoles`.
 */
interface IIPausableWithRoles is IPausableWithRoles {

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
     * @notice Removes unpauser addresses. Owner-only and immediate: removal
     *         can only keep the system paused, so delaying it would protect
     *         a compromised unpauser instead of the system.
     * @param _unpausers The addresses to revoke the unpauser role from.
     */
    function removeUnpausers(
        address[] calldata _unpausers
    )
        external;
}
