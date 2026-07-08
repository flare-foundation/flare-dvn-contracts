// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

/**
 * @title MockRelay
 * @notice Minimal stand-in for the Flare `Relay` used by DVN tests. It does not
 *         inherit `IRelay`: the DVN dispatches by selector at runtime, so a
 *         contract exposing the same signatures is a valid target.
 */
contract MockRelay {
    bool public verifyReturn = true;
    uint256 public fee;
    bool public finalized = true;

    function setVerifyReturn(
        bool _v
    )
        external
    {
        verifyReturn = _v;
    }

    function setFee(
        uint256 _f
    )
        external
    {
        fee = _f;
    }

    function setFinalized(
        bool _f
    )
        external
    {
        finalized = _f;
    }

    function verify(
        uint256,
        uint256,
        bytes32,
        bytes32[] calldata
    )
        external payable
        returns (bool)
    {
        return verifyReturn;
    }

    function protocolFeeInWei(
        uint256
    )
        external view
        returns (uint256)
    {
        return fee;
    }

    function isFinalized(
        uint256,
        uint256
    )
        external view
        returns (bool)
    {
        return finalized;
    }
}
