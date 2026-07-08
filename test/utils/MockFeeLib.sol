// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

/**
 * @title MockFeeLib
 * @notice Echoes a fee derived from all quote arguments so DVN tests can
 *         assert both the delegation and the exact argument forwarding.
 */
contract MockFeeLib {
    function getFee(
        uint32 _dstEid,
        uint64 _confirmations,
        address _sender,
        bytes calldata _options
    )
        external pure
        returns (uint256)
    {
        return uint256(keccak256(abi.encode(_dstEid, _confirmations, _sender, _options)));
    }
}
