// SPDX-License-Identifier: MIT
pragma solidity >=0.8.4 <0.9;

import {IEVMTransaction} from "flare-periphery/src/coston2/IEVMTransaction.sol";
import {IRelay} from "flare-periphery/src/coston2/IRelay.sol";

/**
 * @title IFdcVerifierDVN
 * @notice Public interface for the Flare FDC-backed LayerZero V2 DVN verifier.
 * The verifier checks a Flare FDC `EVMTransaction` proof of a source
 * `PacketSent` log against the destination `Relay` Merkle root, then forwards
 * the packet to LayerZero's `ReceiveUln302`.
 */
interface IFdcVerifierDVN {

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
     * @notice Reverts when the FDC proof fails Merkle verification on the Relay.
     */
    error InvalidProof();

    /**
     * @notice Reverts when the attestation type is not `EVMTransaction`.
     */
    error InvalidAttestationType();

    /**
     * @notice Reverts when the attestation source id is not the configured one.
     */
    error WrongSourceId();

    /**
     * @notice Reverts when the requested confirmations differ from the
     *         configured immutable.
     */
    error WrongConfirmations();

    /**
     * @notice Reverts when the requested log is missing or its index does not
     *         match the returned event.
     */
    error MissingRequestedLog();

    /**
     * @notice Reverts when the requested or returned log count is not exactly one.
     * @param have The observed count.
     */
    error UnexpectedRequestedLogCount(uint256 have);

    /**
     * @notice Reverts when the attested transaction did not succeed.
     * @param status The observed transaction status.
     */
    error TransactionFailed(uint8 status);

    /**
     * @notice Reverts when no `PacketSent` log is present.
     */
    error PacketSentLogMissing();

    /**
     * @notice Reverts when the attested log was removed by a chain reorg.
     */
    error LogRemoved();

    /**
     * @notice Reverts when the log emitter is not the configured source Endpoint.
     * @param have The observed emitter address.
     */
    error WrongEmitter(address have);

    /**
     * @notice Reverts when the packet version is not the supported version.
     * @param have The observed packet version.
     */
    error WrongPacketVersion(uint8 have);

    /**
     * @notice Reverts when the packet source EID is not the configured one.
     * @param have The observed source EID.
     */
    error WrongPacketSourceEid(uint32 have);

    /**
     * @notice Reverts when the packet destination EID is not the configured one.
     * @param have The observed destination EID.
     */
    error WrongPacketDestinationEid(uint32 have);

    /**
     * @notice Reverts when a required constructor address is the zero address.
     */
    error ZeroAddress();

    /**
     * @notice Reverts when the encoded packet is shorter than the minimum length.
     * @param have The observed packet length.
     */
    error PacketTooShort(uint256 have);

    /**
     * @notice Reverts when the configured required confirmations is zero.
     */
    error InvalidConfirmations();

    /**
     * @notice Reverts when `msg.value` does not cover the Relay verification fee.
     * @param required The Relay fee in wei.
     * @param provided The value supplied by the caller.
     */
    error InsufficientRelayFee(uint256 required, uint256 provided);

    /**
     * @notice Verifies an FDC `EVMTransaction` proof of a source `PacketSent`
     *         log and forwards the packet to `ReceiveUln302`.
     * @param _proof FDC proof containing the attested transaction response.
     * @dev Payable: `msg.value` must cover the Relay verification fee
     *      (`protocolFeeInWei`) and is forwarded to the Relay.
     * @dev Deliberately not guarded against duplicates: `ReceiveUln302.verify`
     *      is idempotent per DVN, and a packet must remain re-verifiable after
     *      EndpointV2 recovery flows (`nilify`). Callers avoid paying for
     *      duplicates by checking `isVerified` first.
     */
    function verifyPacket(
        IEVMTransaction.Proof calldata _proof
    )
        external payable;

    /**
     * @notice Returns whether the FDC root for a voting round is finalized.
     * @param _votingRound The FDC voting round id.
     * @return True if the root is finalized on the Relay.
     */
    function rootAvailable(uint64 _votingRound) external view returns (bool);

    /**
     * @notice Returns whether a packet key has been verified at least once.
     * @param _packetKey Packet key, `keccak256(headerHash, payloadHash)`.
     * @dev A signal, not a lock: used by the off-chain worker as its
     *      idempotency probe; `verifyPacket` does not revert on duplicates.
     */
    function isVerified(bytes32 _packetKey) external view returns (bool);

    /**
     * @notice The Relay holding the FDC Merkle root on this chain.
     */
    function relay() external view returns (IRelay);

    /**
     * @notice The LayerZero `ReceiveUln302` this verifier forwards to.
     */
    function receiveUln302() external view returns (address);

    /**
     * @notice The expected source-chain LayerZero EndpointV2 emitter.
     */
    function sourceEndpointV2() external view returns (address);

    /**
     * @notice The expected FDC source id.
     */
    function expectedSourceId() external view returns (bytes32);

    /**
     * @notice The expected LayerZero source endpoint id.
     */
    function sourceEid() external view returns (uint32);

    /**
     * @notice The expected LayerZero destination endpoint id.
     */
    function destinationEid() external view returns (uint32);

    /**
     * @notice The confirmations required in the FDC request and forwarded to
     *         `ReceiveUln302`.
     */
    function requiredConfirmations() external view returns (uint16);
}
