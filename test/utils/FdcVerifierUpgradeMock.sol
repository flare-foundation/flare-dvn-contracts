// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {FdcVerifierDVN} from "../../contracts/implementation/FdcVerifierDVN.sol";

/**
 * @title FdcVerifierUpgradeMock
 * @notice A trivial upgrade target: inherits the verifier and adds a `version`
 *         marker so tests can confirm an upgrade took effect and that existing
 *         storage survived.
 */
contract FdcVerifierUpgradeMock is FdcVerifierDVN {
    function version() external pure returns (uint256) {
        return 2;
    }
}
