// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {FdcDVNFeeLib} from "contracts/dvn/implementation/FdcDVNFeeLib.sol";

/**
 * @title FdcDVNFeeLibHarness
 * @notice Test-only subclass surfacing the OpenZeppelin initializer version,
 *         so a test can assert the implementation is locked at
 *         `type(uint64).max` — the postcondition the upgrade-safety validator
 *         does not itself verify once the constructor is waived.
 */
contract FdcDVNFeeLibHarness is FdcDVNFeeLib {
    function initializedVersion() external view returns (uint64) {
        return _getInitializedVersion();
    }
}
