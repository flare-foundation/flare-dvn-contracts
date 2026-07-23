// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

/**
 * @title MockFtsoV2Payable
 * @notice A real deployed contract (not a `vm.mockCall` stub) with the
 *         production `payable` `getFeedByIdInWei` signature, for STATICCALL tests.
 * @dev Models the staticcall-relevant outcomes: a state-free zero-fee read, a
 *      fee-due path that writes state (unreachable under staticcall), and an
 *      optional always-write mode.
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
    // view declaration in IFtsoV2PriceStore, i.e. via STATICCALL.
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
