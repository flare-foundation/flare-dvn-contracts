// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {FdcVerifierDVN} from "../../contracts/dvn/implementation/FdcVerifierDVN.sol";

/**
 * @title FdcVerifierNestedMigrationMock
 * @notice A V2 whose migration seeds a pause role — a realistic pattern — by
 *         making an **external self-call** to a second `onlyOwnerWithTimelock`
 *         function while a queued upgrade is executing.
 * @dev Exists to pin that `_beforeExecuteTimelockedCall` consumes the
 *      `executing` flag before the target body runs. If that consumption is
 *      removed, the flag stays set for the whole execution frame and this
 *      nested call is authorized with no queue entry and no owner check —
 *      `assert(msg.sender == address(this))` passes for a proxy self-call — so
 *      an attacker-chosen address gains a role through a queued upgrade,
 *      bypassing both the timelock and `onlyOwner`.
 */
contract FdcVerifierNestedMigrationMock is FdcVerifierDVN {
    // Appended after all V1 sequential state.
    address public seededPauser;

    constructor(
        address _endpoint
    )
        FdcVerifierDVN(_endpoint)
    {}

    function initializeV2(
        address _pauser
    )
        external
        reinitializer(2)
    {
        require(msg.sender == owner() || msg.sender == address(this), "only owner or self");
        seededPauser = _pauser;
        address[] memory pausers = new address[](1);
        pausers[0] = _pauser;
        // External, so it re-enters the modifier rather than running inline.
        this.addPausers(pausers);
    }
}
