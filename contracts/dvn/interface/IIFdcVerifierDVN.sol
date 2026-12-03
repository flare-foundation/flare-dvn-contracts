// SPDX-License-Identifier: MIT
pragma solidity >=0.8.4 <0.9;

import {IFdcVerifierDVN} from "../../userInterfaces/IFdcVerifierDVN.sol";

/**
 * @title IIFdcVerifierDVN
 * @notice Internal interface for `FdcVerifierDVN`: the owner-gated governance
 *         surface (source configs, fee lib, fee withdrawal, message-library
 *         allowlist) plus one-time initialization, on top of the user-facing
 *         `IFdcVerifierDVN`.
 */
interface IIFdcVerifierDVN is IFdcVerifierDVN {

    /**
     * @notice Initializes the proxy's deployment parameters, owner, and
     *         send-side wiring. Callable once (UUPS). Fee-library and
     *         message-library wiring reuse the same helpers (and validation)
     *         as `setFeeLib`/`addMessageLibs`, and `ReceiveUln302` reuses
     *         `setReceiveUln302`'s; relay and local eid have no setters.
     * @param _relay The Relay holding the FDC Merkle root on this chain.
     * @param _receiveUln302 The LayerZero `ReceiveUln302` to forward votes to.
     * @param _localEid This chain's LayerZero endpoint id: the destination of
     *        every packet it verifies and the source of every job it logs.
     * @param _initialOwner The initial owner (governance; deployer during setup).
     * @param _feeLib The pricing fee lib (`setFeeLib` afterwards). Must be
     *        nonzero, so every proxy is born with a pricing hook configured.
     *        Only nonzero is checked; a hook that cannot price fails at quote
     *        time rather than at configuration time.
     * @param _messageLibs Message libraries allowlisted for `assignJob`
     *        (`addMessageLibs`/`removeMessageLibs` afterwards); may be empty.
     */
    function initialize(
        address _relay,
        address _receiveUln302,
        uint32 _localEid,
        address _initialOwner,
        address _feeLib,
        address[] calldata _messageLibs
    )
        external;

    /**
     * @notice Sets (or updates) the verification config of one or more source
     *         chains. An upsert, so a source's confirmations floor, FDC source
     *         id or source DVN can be corrected in place, without the
     *         verification gap a remove-then-add would open. All-or-nothing:
     *         one bad entry reverts the batch, and a repeated eid within one
     *         batch leaves the last entry in force.
     * @param _srcEids LayerZero endpoint ids of the source chains.
     * @param _configs The configurations, positionally matching `_srcEids`.
     * @dev Owner-timelocked because admitting or redefining a source can
     *      weaken verification; with a nonzero duration, anyone may execute
     *      the queued call after the delay. Batching makes one queued call
     *      cover a whole mesh onboarding instead of one per source.
     */
    function setSrcConfigs(
        uint32[] calldata _srcEids,
        SrcConfig[] calldata _configs
    )
        external;

    /**
     * @notice Removes one or more source configs, blocking new proofs until
     *         they are re-added. All-or-nothing: an unconfigured entry
     *         reverts the batch.
     * @param _srcEids LayerZero endpoint ids of the source chains.
     * @dev Immediate for incident response. Stored `ReceiveUln302` votes
     *      remain committable, so this is not a complete kill switch
     *      (AGENTS.md).
     */
    function removeSrcConfigs(
        uint32[] calldata _srcEids
    )
        external;

    /**
     * @notice Allows one or more message libraries to assign jobs.
     * @dev Owner-timelocked: an allowed library can assign jobs and is a
     *      `withdrawFee` target, so this extends trust.
     * @param _libs The message library addresses (e.g. `SendUln302`).
     */
    function addMessageLibs(
        address[] calldata _libs
    )
        external;

    /**
     * @notice Disallows one or more message libraries from assigning jobs.
     * @param _libs The message library addresses.
     * @dev Withdraw accrued fees before removal: `withdrawFee` requires the
     *      library to remain allowlisted; otherwise it must be temporarily
     *      re-added.
     */
    function removeMessageLibs(
        address[] calldata _libs
    )
        external;

    /**
     * @notice Withdraws fees accrued to this DVN inside a message library.
     * @dev Owner-timelocked: it moves accrued fees to an address chosen in the
     *      queued call.
     * @param _lib The message library holding the fees (must be allowlisted).
     * @param _to Recipient of the withdrawn fees.
     * @param _amount Amount to withdraw in wei.
     */
    function withdrawFee(
        address _lib,
        address _to,
        uint256 _amount
    )
        external;

    /**
     * @notice Replaces the pricing hook. It cannot be cleared, so there is no
     *         unpriced state to fall back to; a quote through the zero address
     *         would revert on empty return data rather than price anything.
     * @dev Owner-timelocked: it replaces the whole pricing contract in one
     *      call.
     * @param _feeLib The new fee lib address; zero reverts.
     */
    function setFeeLib(
        address _feeLib
    )
        external;

    /**
     * @notice Replaces the `ReceiveUln302` this DVN votes through, for a
     *         LayerZero receive-library migration. It cannot be cleared: a
     *         zero would make every `verifyPacket` revert.
     * @dev Owner-timelocked: it moves where every future vote lands. One
     *      pointer serves every source eid and every OApp, while LayerZero
     *      resolves libraries per (receiver, srcEid), so this follows a
     *      migration only when every serviced route accepts the new library
     *      as current or unexpired grace - never one OApp's private move.
     *      Votes already written stay in the old library: they still commit
     *      there while it remains valid, and need a fresh `verifyPacket`
     *      once it does not. Only the nonzero check is on-chain; the rest is
     *      an operator preflight (see the runbook).
     * @param _receiveUln302 The new receive library address; zero reverts.
     */
    function setReceiveUln302(
        address _receiveUln302
    )
        external;
}
