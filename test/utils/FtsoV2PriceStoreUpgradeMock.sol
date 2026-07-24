// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {FtsoV2PriceStore} from "../../contracts/ftso/implementation/FtsoV2PriceStore.sol";

/**
 * @title FtsoV2PriceStoreUpgradeMock
 * @notice A realistic V2 upgrade target: appends new state and migrates it
 *         through a reinitializer guarded onlyOwnerOrSelf (owner for an
 *         immediate upgrade, self for a queued timelocked one executed as a
 *         proxy self-call), so tests can assert that `upgradeToAndCall` with
 *         data lands atomically and every existing storage domain survives.
 */
contract FtsoV2PriceStoreUpgradeMock is FtsoV2PriceStore {
    // Appended after all V1 sequential state.
    uint256 public newField;

    function initializeV2(
        uint256 _newField
    )
        external
        reinitializer(2)
    {
        // Without this guard an upgrade accidentally executed without
        // migration data would leave initializeV2 callable by anyone.
        require(msg.sender == owner() || msg.sender == address(this), "only owner or self");
        newField = _newField;
    }
}
