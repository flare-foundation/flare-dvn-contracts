// SPDX-License-Identifier: MIT
pragma solidity >=0.8.4 <0.9;

/**
 * @title IOwnableWithTimelock
 * @notice Generic interface for ownable timelocked call execution.
 * @dev Two properties callers must plan around, neither visible in the ABI.
 *
 *      A guarded call **either applies or queues**, and both return success with
 *      no state change to distinguish them. Any return value of a queued call is
 *      the zero value. A multisig or script cannot tell which happened without a
 *      second read - `getExecuteTimelockedCallTimestamp` or the target's own
 *      getter - so treat a successful transaction as "applied or queued" until
 *      confirmed.
 *
 *      Execution self-calls the proxy, so `msg.sender` is the contract. The
 *      `executing` flag is consumed by the outer call, which means **a queued
 *      call whose migration data invokes another guarded function is not
 *      executable**: the nested call sees `executing == false`, tries to queue,
 *      and reverts because the caller is the proxy rather than the owner. It
 *      matters because a zero duration takes the immediate branch, so the same
 *      migration data can rehearse green on a testnet and fail on a timelocked
 *      mainnet. Guard migration entry points on owner-or-self rather than on the
 *      timelock.
 */
interface IOwnableWithTimelock {

    /**
     * @notice Emitted when a call is timelocked and can be executed later.
     * @param encodedCall ABI encoded call data.
     * @param encodedCallHash Hash of encoded call.
     * @param allowedAfterTimestamp Earliest timestamp when call is executable.
     */
    event CallTimelocked(
        bytes encodedCall,
        bytes32 encodedCallHash,
        uint256 allowedAfterTimestamp
    );

    /**
     * @notice Emitted when a timelocked call is executed.
     * @param encodedCallHash Hash of encoded call.
     */
    event TimelockedCallExecuted(
        bytes32 encodedCallHash
    );

    /**
     * @notice Emitted when a timelocked call is canceled.
     * @param encodedCallHash Hash of encoded call.
     */
    event TimelockedCallCanceled(
        bytes32 encodedCallHash
    );

    /**
     * @notice Emitted when timelock duration is updated.
     * @param timelockDurationSeconds New timelock duration in seconds.
     */
    event TimelockDurationSet(
        uint256 timelockDurationSeconds
    );

    /**
     * @notice Reverts when the encoded call has no queued timelock entry.
     */
    error TimelockInvalidSelector();

    /**
     * @notice Reverts when timelocked call execution is attempted too early.
     */
    error TimelockNotAllowedYet();

    /**
     * @notice Reverts when requested timelock duration exceeds maximum.
     */
    error TimelockDurationTooLong();

    /**
     * @notice Reverts when a call is queued with a nonzero value. Execution
     *         replays only the recorded calldata (never value), so queued
     *         value would be trapped in the contract.
     */
    error TimelockValueNotAllowed();

    /**
     * @notice Reverts on any `renounceOwnership` call; ownership is permanent.
     */
    error RenounceDisabled();

    /**
     * @notice Executes a queued call once its recorded ETA has passed.
     * @param _encodedCall ABI encoded call data.
     * @dev Permissionless after the ETA recorded when the call was queued (not
     *      the current timelock duration).
     */
    function executeTimelockedCall(
        bytes calldata _encodedCall
    )
        external;

    /**
     * @notice Cancels a queued timelocked call.
     * @param _encodedCall ABI encoded call data.
     */
    function cancelTimelockedCall(
        bytes calldata _encodedCall
    )
        external;

    /**
     * @notice Sets the timelock duration for owner-controlled calls, through the
     *         current owner-timelock path (this call is itself protected).
     * @param _timelockDurationSeconds Timelock duration in seconds.
     */
    function setTimelockDuration(
        uint256 _timelockDurationSeconds
    )
        external;

    /**
     * @notice Returns timestamp when a timelocked call may be executed.
     * @param _encodedCall ABI encoded call data.
     * @return _allowedAfterTimestamp Earliest execution timestamp.
     */
    function getExecuteTimelockedCallTimestamp(
        bytes calldata _encodedCall
    )
        external view
        returns (uint256 _allowedAfterTimestamp);

    /**
     * @notice Returns the configured timelock duration in seconds.
     * @return Timelock duration in seconds.
     */
    function getTimelockDurationSeconds() external view returns (uint256);
}
