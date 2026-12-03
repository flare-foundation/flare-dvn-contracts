// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {FdcVerifierDVN} from "contracts/dvn/implementation/FdcVerifierDVN.sol";

/**
 * @title FdcVerifierDVNHarness
 * @notice Test-only subclass that surfaces the OpenZeppelin initializer version.
 *         It runs `FdcVerifierDVN`'s constructor (which calls
 *         `_disableInitializers()`), so a test can assert the implementation is
 *         locked at `type(uint64).max` — the postcondition the upgrade-safety
 *         validator does not itself verify once the constructor is waived.
 */
contract FdcVerifierDVNHarness is FdcVerifierDVN {
    constructor(
        address _endpoint
    )
        FdcVerifierDVN(_endpoint)
    {}

    function initializedVersion() external view returns (uint64) {
        return _getInitializedVersion();
    }
}
