// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {FdcVerifierDVN} from "../../contracts/dvn/implementation/FdcVerifierDVN.sol";

/**
 * @title FdcVerifierUpgradeMock
 * @notice A trivial upgrade target: inherits the verifier and adds a `version`
 *         marker so tests can confirm an upgrade took effect and that existing
 *         storage survived.
 */
contract FdcVerifierUpgradeMock is FdcVerifierDVN {
    // Appended after all V1 sequential state; migrated via a reinitializer
    // (no `onlyOwner` — under a queued timelocked upgrade the migration
    // executes as a self-call).
    uint256 public newField;

    function initializeV2(
        uint256 _newField
    )
        external
        reinitializer(2)
    {
        newField = _newField;
    }

    function version() external pure returns (uint256) {
        return 2;
    }
}
