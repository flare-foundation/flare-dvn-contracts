// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

/**
 * @title MockSendLib
 * @notice Records `withdrawFee` calls so DVN tests can assert the passthrough
 *         to the send library. Exposes only the signature the DVN dispatches.
 */
contract MockSendLib {
    address public lastTo;
    uint256 public lastAmount;
    uint256 public callCount;

    function withdrawFee(
        address _to,
        uint256 _amount
    )
        external
    {
        lastTo = _to;
        lastAmount = _amount;
        callCount++;
    }
}
