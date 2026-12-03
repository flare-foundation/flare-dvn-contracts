// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {FdcVerifierDVN} from "../../contracts/dvn/implementation/FdcVerifierDVN.sol";

/**
 * @title FdcVerifierUpgradeMock
 * @notice A trivial upgrade target: inherits the verifier and adds a `version`
 *         marker so tests can confirm an upgrade took effect and that existing
 *         storage survived.
 */
contract FdcVerifierUpgradeMock is FdcVerifierDVN {
    // Appended after all V1 sequential state; migrated via a reinitializer
    // guarded onlyOwnerOrSelf: owner covers an immediate upgrade (msg.sender
    // is preserved), self covers a queued timelocked upgrade executed as a
    // proxy self-call.
    uint256 public newField;

    constructor(
        address _endpoint
    )
        FdcVerifierDVN(_endpoint)
    {}

    /// @custom:oz-upgrades-validate-as-initializer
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

    function version() external pure returns (uint256) {
        return 2;
    }
}
