// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {FdcDVNFeeLib} from "../../contracts/dvn/implementation/FdcDVNFeeLib.sol";

/**
 * @title FdcDVNFeeLibUpgradeMock
 * @notice A realistic V2 upgrade target: appends new state and migrates it
 *         through a reinitializer (no `onlyOwner` — under a queued timelocked
 *         upgrade the migration executes as a self-call), so tests can assert
 *         that `upgradeToAndCall` with data lands atomically and every
 *         existing storage domain survives.
 */
contract FdcDVNFeeLibUpgradeMock is FdcDVNFeeLib {
    // Appended after all V1 sequential state.
    uint256 public newField;

    function initializeV2(
        uint256 _newField
    )
        external
        reinitializer(2)
    {
        newField = _newField;
    }
}
