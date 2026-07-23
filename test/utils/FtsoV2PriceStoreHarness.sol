// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {FtsoV2PriceStore} from "contracts/ftso/implementation/FtsoV2PriceStore.sol";

/**
 * @title FtsoV2PriceStoreHarness
 * @notice Test-only subclass surfacing the OpenZeppelin initializer version,
 *         so a test can assert the implementation is locked at
 *         `type(uint64).max` — the postcondition the upgrade-safety validator
 *         does not itself verify once the constructor is waived.
 */
contract FtsoV2PriceStoreHarness is FtsoV2PriceStore {
    function initializedVersion() external view returns (uint64) {
        return _getInitializedVersion();
    }
}
