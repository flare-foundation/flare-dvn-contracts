// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

/**
 * @title MockFtsoV2Payable
 * @notice A REAL deployed contract (not a `vm.mockCall` stub) with the
 *         production `payable` `getFeedByIdInWei` signature, mirroring the
 *         FtsoV2 -> FastUpdater behavior the `IFtsoV2` view projection relies
 *         on: reads are state-free when no fee is due, the fee path both
 *         requires payment and writes state (unreachable under staticcall),
 *         and an optional always-write mode mimics a custom feed that is
 *         unsafe to read in static context even at zero fee.
 */
contract MockFtsoV2Payable {
    uint256 public feeWei;
    uint256 public collectedFees;
    bool public alwaysWriteState;
    uint256 public callCount;

    uint256 private feedValue;
    uint64 private feedTimestamp;

    function setFeed(
        uint256 _value,
        uint64 _timestamp
    )
        external
    {
        feedValue = _value;
        feedTimestamp = _timestamp;
    }

    function setFeeWei(
        uint256 _feeWei
    )
        external
    {
        feeWei = _feeWei;
    }

    function setAlwaysWriteState(
        bool _alwaysWriteState
    )
        external
    {
        alwaysWriteState = _alwaysWriteState;
    }

    // The production signature is payable; the fee lib reads it through the
    // IFtsoV2 view projection, i.e. via STATICCALL.
    function getFeedByIdInWei(
        bytes21
    )
        external payable
        returns (
            uint256 _value,
            uint64 _timestamp
        )
    {
        if (alwaysWriteState) {
            callCount++; // a custom feed writing state even at zero fee
        }
        if (feeWei > 0) {
            require(msg.value >= feeWei, "insufficient fee");
            collectedFees += msg.value; // fee transfer stand-in: a state write
        }
        return (feedValue, feedTimestamp);
    }
}
