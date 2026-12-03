// SPDX-License-Identifier: MIT
pragma solidity >=0.8.4 <0.9;

import {IEVMTransaction} from "flare-periphery/src/flare/IEVMTransaction.sol";
import {IRelay} from "flare-periphery/src/flare/IRelay.sol";
import {ILayerZeroDVN} from "@layerzerolabs/lz-evm-messagelib-v2/contracts/uln/interfaces/ILayerZeroDVN.sol";
import {IFdcDVNFeeLib} from "./IFdcDVNFeeLib.sol";

/**
 * @title IFdcVerifierDVN
 * @notice Public interface for the FDC-backed LayerZero V2 DVN.
 * One contract per chain serves both DVN roles. On the send side the send
 * library prices and assigns verification jobs (`getFee`/`assignJob`, from
 * `ILayerZeroDVN`), and each assignment is logged as `JobAssigned`. On the
 * receive side the contract verifies FDC `EVMTransaction` proofs of a source
 * instance's `JobAssigned` log against the local `Relay` Merkle root and
 * forwards the packets to LayerZero's `ReceiveUln302`.
 * Supported source chains are configured per LayerZero endpoint id.
 */
interface IFdcVerifierDVN is ILayerZeroDVN {

    /**
     * @notice Verification parameters for one supported source chain. A source
     *         is accepted while its config is present (`fdcSourceId` non-zero).
     * @param fdcSourceId FDC source id attested for that chain (e.g. `testETH`).
     * @param srcDvn This DVN's proxy on the source chain (the expected
     *        `JobAssigned` emitter).
     * @param requiredConfirmations Minimum source-chain confirmations an FDC
     *        proof must request; stronger proofs are accepted and their proven
     *        value is forwarded to `ReceiveUln302`.
     */
    struct SrcConfig {
        bytes32 fdcSourceId;
        address srcDvn;
        uint16 requiredConfirmations;
    }

    /**
     * @notice Emitted when a packet's FDC proof is verified and forwarded to
     *         `ReceiveUln302`.
     * @param packetKey Packet key, `keccak256(abi.encode(headerHash, payloadHash))`.
     * @param fdcVotingRound FDC voting round that finalized the attestation.
     * @param receiver Destination OApp (packet receiver).
     * @param srcEid LayerZero source endpoint id.
     * @param dstEid LayerZero destination endpoint id.
     * @param sender Source OApp (packet sender).
     * @param nonce Per-pathway packet nonce.
     * @param payloadHash `keccak256(guid + message)` handed to `ReceiveUln302`.
     * @param provenConfirmations The proven confirmation count forwarded to
     *        `ReceiveUln302` — each verification's strength. On its own it
     *        does not say whether the vote was initial or replaced a live
     *        one: that depends on prior ULN state, which a commit may have
     *        cleared in between.
     */
    event Verified(
        bytes32 indexed packetKey,
        uint64 indexed fdcVotingRound,
        bytes32 indexed receiver,
        uint32 srcEid,
        uint32 dstEid,
        bytes32 sender,
        uint64 nonce,
        bytes32 payloadHash,
        uint64 provenConfirmations
    );

    /**
     * @notice Emitted when a message library assigns this DVN a job. This is
     *         the log the destination instance proves, so a proof of it
     *         alone, without the transaction's input, carries neither the
     *         message nor the options.
     * @param packetHeader The packet's 81-byte header.
     * @param payloadHash `keccak256(guid + message)`.
     * @param confirmations The send-side confirmations assigned with the job.
     *        It tells the worker how deep to prove; `verifyPacket` does not
     *        enforce it.
     */
    event JobAssigned(
        bytes packetHeader,
        bytes32 payloadHash,
        uint64 confirmations
    );

    /**
     * @notice Emitted when a source chain's verification config is set or
     *         updated.
     * @param srcEid LayerZero endpoint id of the source chain.
     * @param config The configuration now in force.
     */
    event SrcConfigSet(
        uint32 indexed srcEid,
        SrcConfig config
    );

    /**
     * @notice Emitted when a source config is removed; subsequent
     *         verification submissions are blocked.
     * @param srcEid LayerZero endpoint id of the source chain.
     */
    event SrcConfigRemoved(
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
     * @notice Emitted when the pricing hook is set or replaced.
     * @param feeLib The new fee lib; never zero.
     */
    event FeeLibSet(
        address indexed feeLib
    );

    /**
     * @notice Emitted when the `ReceiveUln302` this DVN votes through is set
     *         or replaced.
     * @param receiveUln302 The new receive library; never zero.
     */
    event ReceiveUln302Set(
        address indexed receiveUln302
    );

    /**
     * @notice Reverts when the Relay returns false for the FDC proof. The
     *         canonical Relay instead reverts internally on an invalid Merkle
     *         proof, so that revert bubbles rather than surfacing as this error.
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
     * @notice Reverts atomically when the active
     *         vote is at least as strong as the submitted proof.
     * @param storedConfirmations The active vote's confirmations.
     */
    error AlreadyVerified(
        uint64 storedConfirmations
    );

    /**
     * @notice Reverts when requested confirmations exceed FDC's `uint16`
     *         ceiling: the send-side demand on `getFee`/`assignJob`, and
     *         `_minConfirmations` on `needsVerification`.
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
     * @notice Reverts when no `JobAssigned` log is present.
     */
    error JobAssignedLogMissing();

    /**
     * @notice Reverts when the attested log was removed by a chain reorganization.
     */
    error LogRemoved();

    /**
     * @notice Reverts when the log emitter is not the packet source chain's
     *         configured `srcDvn`.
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
    error SrcNotConfigured(
        uint32 srcEid
    );

    /**
     * @notice Reverts when the packet destination EID is not this chain's EID.
     * @param have The observed destination EID.
     */
    error WrongPacketDstEid(
        uint32 have
    );

    /**
     * @notice Reverts when a required address argument is the zero address.
     */
    error ZeroAddress();

    /**
     * @notice Reverts when a packet header, proven or assigned with a job, is
     *         not 81 bytes.
     * @param have The observed header length.
     */
    error WrongPacketHeaderLength(
        uint256 have
    );

    /**
     * @notice Reverts when `assignJob` is called while the Endpoint is not
     *         sending.
     */
    error NotInSend();

    /**
     * @notice Reverts when a job does not match the Endpoint's send in
     *         progress: the caller is not the sender's selected send library,
     *         or the job's sender, destination, header version or source
     *         differ from it.
     */
    error JobMismatchesSend();

    /**
     * @notice Reverts when the proven `JobAssigned` data does not begin at the
     *         offset Solidity's encoder emits, i.e. the envelope was crafted
     *         rather than encoded.
     * @param offset The observed offset of the first tuple member.
     */
    error MalformedJobAssignedData(
        uint256 offset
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
    error InvalidSrcConfig();

    /**
     * @notice Reverts when a batch setter's parallel arrays differ in length.
     */
    error LengthMismatch();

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
     * @notice Reverts when `assignJob` receives non-zero `msg.value`. The job
     *         fee is the value `assignJob` returns, which the send library
     *         accrues; nothing should be sent with the call, and the DVN has
     *         no native-recovery path. `getFee` is a view and pays nothing.
     */
    error NonZeroValue();

    /**
     * @notice Reverts when the fee lib quotes zero. A configured lib returning
     *         zero would sell verification for free, so it fails closed rather
     *         than being forwarded. Under the current `FdcDVNFeeLib` a valid
     *         quote always carries a nonzero `fixedUsd` term; the pricing hook
     *         is replaceable, so that is a property of today's lib.
     * @param dstEid The destination endpoint id quoted.
     */
    error ZeroFeeQuoted(
        uint32 dstEid
    );

    /**
     * @notice Reverts when DVN options are attached to a quote or a job. No
     *         option type is supported, so accepting one would take payment for
     *         an instruction that is never honoured. Enforced here rather than
     *         only in the fee lib, which is replaceable.
     */
    error UnsupportedOptions();

    /**
     * @notice Verifies an FDC proof of a source instance's `JobAssigned` log
     *         and forwards its vote to `ReceiveUln302`.
     * @param _proof The attested transaction and its Merkle proof.
     * @dev Non-payable: the Relay is called with no value. Every supported
     *      deployment charges this DVN nothing for `FDC_PROTOCOL_ID`, so
     *      verification is free by design and the caller pays only gas.
     *      The proof must meet the source confirmation floor; the proven
     *      count is forwarded. A submission that does not strengthen the
     *      active vote reverts atomically (`AlreadyVerified`). Probe
     *      `needsVerification` and separately check source config and
     *      Endpoint lifecycle before buying a proof.
     */
    function verifyPacket(
        IEVMTransaction.Proof calldata _proof
    )
        external;

    /**
     * @notice Buys a verification job for one outbound packet. Callable only
     *         by an allowlisted message library, which is what makes the quote
     *         binding rather than advisory. Refused while paused: the pause is
     *         a mesh-wide kill switch, so a paused instance stops taking on
     *         obligations as well as stopping verification. Logs the job as
     *         `JobAssigned`, which the destination instance proves, and only
     *         during the Endpoint's send it describes: the caller must be the
     *         sending OApp's selected library, and the job must name that
     *         OApp, its destination and this chain.
     * @param _param The job, whose `dstEid` selects the destination priced.
     * @param _options Must be empty; no option type is supported.
     * @return Fee in source-chain native wei, from the fee lib.
     * @dev Payable only to satisfy `ILayerZeroDVN`; any value reverts, since
     *      the fee is what this returns and there is no native-recovery path.
     *      Redeclared for the reason given on `getFee`.
     */
    function assignJob(
        AssignJobParam calldata _param,
        bytes calldata _options
    )
        external payable
        override
        returns (uint256);

    /**
     * @notice Quotes a verification job without buying it. Permissionless, so
     *         it is also how an OApp discovers whether a route is served: an
     *         unpriced destination reverts rather than quoting zero, and a
     *         paused DVN reverts with `IsPaused` rather than advertising a
     *         route it will not sell. A successful quote is not a promise
     *         that `assignJob` will succeed: it checks neither the caller's
     *         message library nor anything that may change before the send.
     *         Pausing here is a state check, not caller authorization; for a
     *         price while paused, read the fee lib directly.
     * @param _dstEid LayerZero endpoint id of the destination chain.
     * @param _confirmations Requested source confirmations. Ceiling-checked
     *        here and forwarded; the current fee lib does not vary its price
     *        with them.
     * @param _sender The source OApp, forwarded to the replaceable fee lib.
     * @param _options Must be empty; no option type is supported.
     * @return Fee in source-chain native wei.
     * @dev Redeclared from `ILayerZeroDVN`, which documents its functions with
     *      `//` comments: inheriting those resolves to nothing and would leave
     *      both send-side entry points absent from devdoc and userdoc. The
     *      signature is compiler-checked against the base.
     */
    function getFee(
        uint32 _dstEid,
        uint64 _confirmations,
        address _sender,
        bytes calldata _options
    )
        external view
        override
        returns (uint256);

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
     * @notice Returns true when this DVN has no active `ReceiveUln302` vote
     *         for the packet or its vote is below `_minConfirmations`.
     * @param _headerHash keccak256 of the packet header.
     * @param _payloadHash The packet payload hash.
     * @param _minConfirmations The depth the caller intends to prove; this
     *        function discovers none of the inputs to it. A worker passes the
     *        target it computes (the receive-ULN `confirmations`, this DVN's
     *        source floor, and the confirmations assigned with the job).
     * @dev Reflects only live ULN state; it does not check proof validity,
     *      source config, or Endpoint lifecycle. Reverts while paused, so the
     *      worker probe fails closed instead of green-lighting a proof
     *      purchase `verifyPacket` would reject — though a pause can still
     *      land between a successful probe and the submission. Reverts with
     *      `ConfirmationsExceedFdcMax` above 65,535, which no FDC proof can
     *      satisfy — a silent `true` would loop the worker.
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
    function srcConfigs(
        uint32 _srcEid
    )
        external view
        returns (
            bytes32 fdcSourceId,
            address srcDvn,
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
     * @notice The source endpoint ids currently configured. Sources are the
     *         trust surface, so what this DVN accepts attestations for is an
     *         on-chain fact. Order is not stable across removals
     *         (swap-and-pop).
     * @return _srcEids The endpoint ids with a configured source.
     */
    function getConfiguredSrcEids() external view returns (uint32[] memory _srcEids);

    /**
     * @notice The pricing hook jobs are quoted with. Never zero on an
     *         initialized proxy: initialization requires it and it cannot be
     *         cleared.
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
     * @notice This chain's LayerZero endpoint id: the destination of every
     *         packet it verifies and the source of every job it logs.
     */
    function localEid() external view returns (uint32);

    /**
     * @notice This chain's LayerZero EndpointV2, which `assignJob` asks who
     *         is sending. Fixed in the implementation's code, so it changes
     *         only with an upgrade.
     */
    function endpoint() external view returns (address);
}
