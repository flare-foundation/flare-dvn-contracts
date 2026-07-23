// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

/**
 * @title MockRelay
 * @notice Minimal stand-in for the Flare `Relay` used by the DVN and price
 *         store tests. It does not inherit `IRelay`: the consumers dispatch
 *         by selector at runtime, so a contract exposing the same signatures
 *         is a valid target.
 */
contract MockRelay {
    bool public verifyReturn = true;
    uint256 public fee;
    bool public finalized = true;

    // When set, `verify` reenters `reenterTarget` with `reenterData` once
    // (reentrancy-guard tests).
    address public reenterTarget;
    bytes public reenterData;

    // Round schedule served by `stateData` (the store reads it at
    // initialization).
    uint32 public firstVotingRoundStartTs;
    uint8 public votingEpochDurationSeconds;

    // Everything the last `verify` call received, so tests can assert the
    // exact tuple forwarded to the Relay (protocol id, round, leaf, proof,
    // fee) instead of trusting a mock that ignores its arguments.
    uint256 public lastProtocolId;
    uint256 public lastVotingRound;
    bytes32 public lastLeaf;
    bytes32 public lastProofHash;
    uint256 public lastValue;
    uint256 public verifyCallCount;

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

    function setSchedule(
        uint32 _firstVotingRoundStartTs,
        uint8 _votingEpochDurationSeconds
    )
        external
    {
        firstVotingRoundStartTs = _firstVotingRoundStartTs;
        votingEpochDurationSeconds = _votingEpochDurationSeconds;
    }

    function setReenter(
        address _target,
        bytes calldata _data
    )
        external
    {
        reenterTarget = _target;
        reenterData = _data;
    }

    function verify(
        uint256 _protocolId,
        uint256 _votingRound,
        bytes32 _leaf,
        bytes32[] calldata _proof
    )
        external payable
        returns (bool)
    {
        lastProtocolId = _protocolId;
        lastVotingRound = _votingRound;
        lastLeaf = _leaf;
        lastProofHash = keccak256(abi.encode(_proof));
        lastValue = msg.value;
        verifyCallCount++;
        if (reenterTarget != address(0)) {
            address target = reenterTarget;
            reenterTarget = address(0);
            // solhint-disable-next-line avoid-low-level-calls
            (bool ok, bytes memory result) = target.call(reenterData);
            if (!ok) {
                // Bubble the inner revert so tests can assert it on the outer
                // call.
                // solhint-disable-next-line no-inline-assembly
                assembly ("memory-safe") {
                    revert(add(result, 0x20), mload(result))
                }
            }
        }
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

    function stateData()
        external view
        returns (
            uint8,
            uint32,
            uint8,
            uint32,
            uint16,
            uint16,
            uint32,
            bool,
            uint32,
            bool,
            uint32
        )
    {
        return (0, firstVotingRoundStartTs, votingEpochDurationSeconds, 0, 0, 0, 0, false, 0, false, 0);
    }
}
