// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

/**
 * @title FlatFeeLib
 * @notice Quotes one fixed fee, so a test through a real send library can
 *         predict what accrues to the DVN.
 */
contract FlatFeeLib {
    uint256 public constant FEE = 7777;

    function getFee(
        uint32,
        uint64,
        address,
        bytes calldata
    )
        external pure
        returns (uint256)
    {
        return FEE;
    }
}
