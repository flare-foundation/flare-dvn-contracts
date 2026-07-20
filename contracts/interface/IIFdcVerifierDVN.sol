// SPDX-License-Identifier: MIT
pragma solidity >=0.8.4 <0.9;

import {IFdcVerifierDVN} from "../userInterfaces/IFdcVerifierDVN.sol";

/**
 * @title IIFdcVerifierDVN
 * @notice Internal interface for `FdcVerifierDVN`: the owner-gated governance
 *         surface (source configs, fee lib, fee withdrawal, message-library
 *         allowlist) plus one-time initialization, on top of the user-facing
 *         `IFdcVerifierDVN`.
 */
interface IIFdcVerifierDVN is IFdcVerifierDVN {

    /**
     * @notice Initializes the proxy's deployment parameters and owner. Callable
     *         once (UUPS).
     * @param _relay The Relay holding the FDC Merkle root on this chain.
     * @param _receiveUln302 The LayerZero `ReceiveUln302` to forward votes to.
     * @param _localEid This chain's LayerZero endpoint id (expected packet dst).
     * @param _initialOwner The initial owner (governance; deployer during setup).
     */
    function initialize(
        address _relay,
        address _receiveUln302,
        uint32 _localEid,
        address _initialOwner
    )
        external;

    /**
     * @notice Adds the verification config for a source chain. Reverts if the
     *         source is already configured; to update, remove it first.
     * @param _srcEid LayerZero endpoint id of the source chain.
     * @param _config The configuration.
     * @dev Timelocked (`onlyOwnerWithTimelock`): adding a source can weaken
     *      verification, so with a non-zero timelock duration the owner's call
     *      only queues, and anyone executes it after the delay.
     */
    function addSourceConfig(
        uint32 _srcEid,
        SourceConfig calldata _config
    )
        external;

    /**
     * @notice Removes a source chain's config; new proofs from that source are
     *         no longer accepted until a config is added again.
     * @param _srcEid LayerZero endpoint id of the source chain.
     * @dev Deliberately not timelocked so it can act immediately in an incident.
     *      Note this blocks only NEW votes: a vote already stored in
     *      `ReceiveUln302` (`hashLookup[..][dvn]`) survives removal and can
     *      still be consumed by `commitVerification`. It is therefore not a
     *      complete kill switch — see the incident-response notes in AGENTS.md.
     */
    function removeSourceConfig(
        uint32 _srcEid
    )
        external;

    /**
     * @notice Allows one or more message libraries to assign jobs.
     * @param _libs The message library addresses (e.g. `SendUln302`).
     */
    function addMessageLibs(
        address[] calldata _libs
    )
        external;

    /**
     * @notice Disallows one or more message libraries from assigning jobs.
     * @param _libs The message library addresses.
     * @dev Withdraw any accrued fees (`withdrawFee`) from a library BEFORE
     *      removing it: `withdrawFee` requires the library to be currently
     *      allowlisted, so a removed library must be temporarily re-added to
     *      collect its balance.
     */
    function removeMessageLibs(
        address[] calldata _libs
    )
        external;

    /**
     * @notice Withdraws fees accrued to this DVN inside a message library.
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
     * @notice Sets or clears the pricing hook. While unset, jobs are accepted
     *         and quoted at zero.
     * @param _feeLib The fee lib address, or zero to clear.
     */
    function setFeeLib(
        address _feeLib
    )
        external;
}
