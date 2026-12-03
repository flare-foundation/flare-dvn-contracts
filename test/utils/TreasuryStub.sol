// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

/**
 * @title TreasuryStub
 * @notice A treasury charging one flat fee, so a send can pay it in LZ token.
 */
contract TreasuryStub {
    uint256 public constant FEE = 5;

    function payFee(
        address,
        uint32,
        uint256,
        bool
    )
        external payable
        returns (uint256)
    {
        return FEE;
    }

    function getFee(
        address,
        uint32,
        uint256,
        bool
    )
        external pure
        returns (uint256)
    {
        return FEE;
    }
}
