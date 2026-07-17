// SPDX-License-Identifier: MIT
pragma solidity >=0.8.4 <0.9;

import {IEVMTransaction} from "flare-periphery/src/flare/IEVMTransaction.sol";
import {IRelay} from "flare-periphery/src/flare/IRelay.sol";
import {ILayerZeroDVN} from "@layerzerolabs/lz-evm-messagelib-v2/contracts/uln/interfaces/ILayerZeroDVN.sol";
import {IFdcDVNFeeLib} from "./IFdcDVNFeeLib.sol";

/**
 * @title IFdcVerifierDVN
 * @notice Public interface for the Flare FDC-backed LayerZero V2 DVN.
 * One contract per chain serves both DVN roles. On the send side the send
 * library prices and assigns verification jobs (`getFee`/`assignJob`, from
 * `ILayerZeroDVN`). On the receive side the contract verifies Flare FDC
 * `EVMTransaction` proofs of source `PacketSent` logs against the local
 * `Relay` Merkle root and forwards the packets to LayerZero's `ReceiveUln302`.
 * Supported source chains are configured per LayerZero endpoint id.
 */
interface IFdcVerifierDVN is ILayerZeroDVN {

    /**
     * @notice Verification parameters for one supported source chain. A source
     *         is accepted while its config is present (`fdcSourceId` non-zero).
     * @param fdcSourceId FDC source id attested for that chain (e.g. `testETH`).
     * @param sourceEndpointV2 LayerZero EndpointV2 address on the source chain
     *        (the expected `PacketSent` emitter).
     * @param requiredConfirmations Minimum source-chain confirmations an FDC
     *        proof must request; stronger proofs are accepted and their proven
     *        value is forwarded to `ReceiveUln302`.
     */
    struct SourceConfig {
        bytes32 fdcSourceId;
        address sourceEndpointV2;
        uint16 requiredConfirmations;
    }

    /**
     * @notice Emitted when a packet's FDC proof is verified and forwarded to
     *         `ReceiveUln302`.
     * @param packetKey Packet key, `keccak256(headerHash, payloadHash)`.
     * @param fdcVotingRound FDC voting round that finalized the attestation.
     * @param receiver Destination OApp (packet receiver).
     * @param srcEid LayerZero source endpoint id.
     * @param dstEid LayerZero destination endpoint id.
     * @param sender Source OApp (packet sender).
     * @param nonce Per-pathway packet nonce.
     * @param payloadHash `keccak256(guid + message)` handed to `ReceiveUln302`.
     */
    event Verified(
        bytes32 indexed packetKey,
        uint64 indexed fdcVotingRound,
        bytes32 indexed receiver,
        uint32 srcEid,
        uint32 dstEid,
        bytes32 sender,
        uint64 nonce,
        bytes32 payloadHash
    );

    /**
     * @notice Emitted when a source chain's verification config is added.
     * @param srcEid LayerZero endpoint id of the source chain.
     * @param config The added configuration.
     */
    event SourceConfigAdded(
        uint32 indexed srcEid,
        SourceConfig config
    );

    /**
     * @notice Emitted when a source chain's verification config is removed; new
     *         proofs from that source are no longer accepted (a vote already
     *         stored in `ReceiveUln302` survives — see the incident runbook).
     * @param srcEid LayerZero endpoint id of the source chain.
     */
    event SourceConfigRemoved(
        uint32 indexed srcEid
    );

    /**
     * @notice Emitted when a message library is allowed to assign jobs.
     * @param lib The message library address.
     */
    event MessageLibAdded(
        address indexed lib
    );

    /**
     * @notice Emitted when a message library is disallowed from assigning jobs.
     * @param lib The message library address.
     */
    event MessageLibRemoved(
        address indexed lib
    );

    /**
     * @notice Emitted when accrued fees are withdrawn from a message library.
     * @param lib The message library holding the fees.
     * @param to Recipient of the withdrawn fees.
     * @param amount Amount withdrawn in wei.
     */
    event FeeWithdrawn(
        address indexed lib,
        address indexed to,
        uint256 amount
    );

    /**
     * @notice Emitted when the pricing hook is set or cleared.
     * @param feeLib The new fee lib (zero address clears it; jobs are then
     *        quoted at zero).
     */
    event FeeLibSet(
        address feeLib
    );

    /**
     * @notice Reverts when the FDC proof fails Merkle verification on the Relay.
     */
    error InvalidProof();

    /**
     * @notice Reverts when the attestation type is not `EVMTransaction`.
     */
    error InvalidAttestationType();

    /**
     * @notice Reverts when the attestation source id does not match the packet
     *         source chain's configured FDC source id.
     */
    error WrongSourceId();

    /**
     * @notice Reverts when the proof requests fewer confirmations than the
     *         packet source chain's configured minimum.
     * @param have The confirmations requested in the FDC proof.
     * @param minimum The source config's required minimum.
     */
    error WrongConfirmations(
        uint16 have,
        uint16 minimum
    );

    /**
     * @notice Reverts when an active `ReceiveUln302` vote already covers the
     *         packet at least as strongly as the submitted proof; the whole
     *         transaction (including the Relay fee) reverts instead of paying
     *         for a no-op. Re-verification stays possible once the vote is
     *         consumed by `commitVerification`.
     * @param storedConfirmations The active vote's confirmations.
     */
    error AlreadyVerified(
        uint64 storedConfirmations
    );

    /**
     * @notice Reverts a send-side quote/assignment when the requested
     *         confirmations exceed what an FDC proof can encode (`uint16`), so
     *         this DVN could never satisfy the commit for that OApp.
     * @param confirmations The requested confirmations.
     */
    error ConfirmationsExceedFdcMax(
        uint64 confirmations
    );

    /**
     * @notice Reverts when the requested log is missing or its index does not
     *         match the returned event.
     */
    error MissingRequestedLog();

    /**
     * @notice Reverts when the requested or returned log count is not exactly one.
     * @param have The observed count.
     */
    error UnexpectedRequestedLogCount(
        uint256 have
    );

    /**
     * @notice Reverts when the attested transaction did not succeed.
     * @param status The observed transaction status.
     */
    error TransactionFailed(
        uint8 status
    );

    /**
     * @notice Reverts when no `PacketSent` log is present.
     */
    error PacketSentLogMissing();

    /**
     * @notice Reverts when the attested log was removed by a chain reorganization.
     */
    error LogRemoved();

    /**
     * @notice Reverts when the log emitter is not the packet source chain's
     *         configured EndpointV2.
     * @param have The observed emitter address.
     */
    error WrongEmitter(
        address have
    );

    /**
     * @notice Reverts when the packet version is not the supported version.
     * @param have The observed packet version.
     */
    error WrongPacketVersion(
        uint8 have
    );

    /**
     * @notice Reverts when a source chain has no configuration.
     * @param srcEid The source endpoint id.
     */
    error SourceNotConfigured(
        uint32 srcEid
    );

    /**
     * @notice Reverts when adding a config for an already-configured source.
     * @param srcEid The source endpoint id.
     */
    error SourceAlreadyConfigured(
        uint32 srcEid
    );

    /**
     * @notice Reverts when the packet destination EID is not this chain's EID.
     * @param have The observed destination EID.
     */
    error WrongPacketDestinationEid(
        uint32 have
    );

    /**
     * @notice Reverts when a required address argument is the zero address.
     */
    error ZeroAddress();

    /**
     * @notice Reverts when the encoded packet is shorter than the minimum length.
     * @param have The observed packet length.
     */
    error PacketTooShort(
        uint256 have
    );

    /**
     * @notice Reverts when a source config's required confirmations is zero.
     */
    error InvalidConfirmations();

    /**
     * @notice Reverts when an endpoint id argument is zero.
     */
    error InvalidEid();

    /**
     * @notice Reverts when a source config's FDC source id is zero.
     */
    error InvalidSourceConfig();

    /**
     * @notice Reverts when the caller is not an allowed message library.
     */
    error OnlyMessageLib();

    /**
     * @notice Reverts when adding a message library that is already allowed.
     * @param lib The message library address.
     */
    error MessageLibAlreadyAdded(
        address lib
    );

    /**
     * @notice Reverts when removing a message library that is not allowed.
     * @param lib The message library address.
     */
    error NotMessageLib(
        address lib
    );

    /**
     * @notice Reverts when `msg.value` does not cover the Relay verification fee.
     * @param required The Relay fee in wei.
     * @param provided The value supplied by the caller.
     */
    error InsufficientRelayFee(
        uint256 required,
        uint256 provided
    );

    /**
     * @notice Reverts on any `renounceOwnership` call; ownership is permanent.
     */
    error RenounceDisabled();

    /**
     * @notice Reverts when `assignJob` receives non-zero `msg.value`; the DVN
     *         is paid via `getFee` and has no native-recovery path.
     */
    error NonZeroValue();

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
     * @notice Verifies an FDC `EVMTransaction` proof of a source `PacketSent`
     *         log and forwards the packet to `ReceiveUln302`.
     * @param _proof FDC proof containing the attested transaction response.
     * @dev Payable: `msg.value` must cover the Relay verification fee
     *      (`protocolFeeInWei`) and is forwarded to the Relay.
     * @dev The proof must request at least the source config's minimum
     *      confirmations; the proven value is forwarded to `ReceiveUln302`.
     *      A submission that would not create or strengthen this DVN's active
     *      ULN vote reverts (`AlreadyVerified`), refunding the Relay fee.
     *      Re-verification stays possible whenever it is needed: EndpointV2
     *      recovery flows (`nilify`) require a fresh vote only after
     *      `commitVerification` consumed the old one. Callers should gate
     *      submissions on `needsVerification` (live ULN state), not the
     *      permanent `hasEverVerified` flag.
     */
    function verifyPacket(
        IEVMTransaction.Proof calldata _proof
    )
        external payable;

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

    /**
     * @notice Returns whether the FDC root for a voting round is finalized.
     * @param _votingRound The FDC voting round id.
     * @return True if the root is finalized on the Relay.
     */
    function rootAvailable(
        uint64 _votingRound
    )
        external view
        returns (bool);

    /**
     * @notice Returns whether a packet key has ever been verified.
     * @param _packetKey Packet key, `keccak256(headerHash, payloadHash)`.
     * @dev Permanent historical record, never cleared. NOT a valid active-vote
     *      signal: a committed or nilified packet still reads `true` here while
     *      its ULN vote has been consumed. Use `needsVerification` to decide
     *      whether a (re-)submission is required.
     */
    function hasEverVerified(
        bytes32 _packetKey
    )
        external view
        returns (bool);

    /**
     * @notice Returns whether this DVN must (re-)submit a verification for a
     *         packet: it has no active vote in `ReceiveUln302`, or the active
     *         vote is weaker than `_minConfirmations`.
     * @param _headerHash keccak256 of the packet header.
     * @param _payloadHash The packet payload hash.
     * @param _minConfirmations The confirmations the intended consumer needs
     *        (typically the serviced OApp's receive-ULN `confirmations`).
     * @dev Reflects only the live `ReceiveUln302` vote and mirrors
     *      `verifyPacket`'s no-downgrade guard. A `true` result means a proof at
     *      `>= _minConfirmations` would pass that guard; it does not assess proof
     *      validity, pause state, source configuration, or whether Endpoint
     *      lifecycle makes another vote useful. Callers must check those
     *      conditions separately before buying a proof.
     */
    function needsVerification(
        bytes32 _headerHash,
        bytes32 _payloadHash,
        uint64 _minConfirmations
    )
        external view
        returns (bool);

    /**
     * @notice Returns the verification config for a source chain.
     * @param _srcEid LayerZero endpoint id of the source chain.
     */
    function sourceConfigs(
        uint32 _srcEid
    )
        external view
        returns (
            bytes32 fdcSourceId,
            address sourceEndpointV2,
            uint16 requiredConfirmations
        );

    /**
     * @notice Returns whether a message library may assign jobs.
     * @param _lib The message library address.
     */
    function isMessageLib(
        address _lib
    )
        external view
        returns (bool);

    /**
     * @notice Returns all message libraries currently allowed to assign jobs.
     * @dev Order is not stable across removals (swap-and-pop).
     * @return The allowlisted message library addresses.
     */
    function getMessageLibs() external view returns (address[] memory);

    /**
     * @notice The pricing hook jobs are quoted with (zero address when unset).
     */
    function feeLib() external view returns (IFdcDVNFeeLib);

    /**
     * @notice The Relay holding the FDC Merkle root on this chain.
     */
    function relay() external view returns (IRelay);

    /**
     * @notice The LayerZero `ReceiveUln302` this verifier forwards to.
     */
    function receiveUln302() external view returns (address);

    /**
     * @notice This chain's LayerZero endpoint id (expected packet destination).
     */
    function localEid() external view returns (uint32);
}
