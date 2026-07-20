// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {IEVMTransaction} from "flare-periphery/src/flare/IEVMTransaction.sol";
import {IRelay} from "flare-periphery/src/flare/IRelay.sol";
import {ILayerZeroDVN} from "@layerzerolabs/lz-evm-messagelib-v2/contracts/uln/interfaces/ILayerZeroDVN.sol";
import {IReceiveUlnE2} from "@layerzerolabs/lz-evm-messagelib-v2/contracts/uln/interfaces/IReceiveUlnE2.sol";
import {IReceiveUlnLookup} from "../userInterfaces/IReceiveUlnLookup.sol";
import {ISendLib} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ISendLib.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import {EnumerableSet} from "@openzeppelin/contracts/utils/structs/EnumerableSet.sol";
import {PausableWithRoles} from "../utils/implementation/PausableWithRoles.sol";
import {IFdcVerifierDVN} from "../userInterfaces/IFdcVerifierDVN.sol";
import {IIFdcVerifierDVN} from "../interface/IIFdcVerifierDVN.sol";
import {IFdcDVNFeeLib} from "../userInterfaces/IFdcDVNFeeLib.sol";

/**
 * @title FdcVerifierDVN
 * @notice A LayerZero V2 DVN verifier backed by Flare FDC `EVMTransaction`
 *         attestations, deployed once per destination chain. The off-chain
 *         worker proves the source `PacketSent` log with FDC, then calls
 *         `verifyPacket` here. The contract checks that proof against the FDC
 *         Merkle root held by the `Relay` on this chain (Flare's own Relay, or
 *         a relayed mirror on a non-Flare chain), confirms the packet came
 *         from a configured source chain and its Endpoint, and hands it to
 *         LayerZero's `ReceiveUln302` so the message can be delivered.
 *         Verification trust reduces to the Flare validator set plus
 *         governance's timelocked power to upgrade this verifier: it is a
 *         UUPS implementation behind a proxy, so the owner (governance) can
 *         replace the verification logic, but only through the same
 *         `onlyOwnerWithTimelock` path as config changes — with a non-zero
 *         timelock duration set, only after a public delay. The owner also manages
 *         the per-source configs and the send-side wiring (fee lib,
 *         message-library allowlist, fee withdrawal, timelock). Adding a source
 *         is timelocked (it can weaken verification); removing one is immediate,
 *         as it blocks new votes for that pathway. A pauser can additionally
 *         halt `verifyPacket` at once via the pause switch (the fast,
 *         chain-wide circuit breaker). Removal is not a complete
 *         kill switch: a vote already stored in `ReceiveUln302` survives and
 *         can still be committed, so incident response must also rotate the
 *         affected OApps' receive-ULN config (see AGENTS.md).
 */
contract FdcVerifierDVN is IIFdcVerifierDVN, PausableWithRoles, UUPSUpgradeable {
    using EnumerableSet for EnumerableSet.AddressSet;

    // Decoded LayerZero packet header; memory-only, so field order follows the
    // wire layout rather than storage packing.
    // solhint-disable-next-line gas-struct-packing
    struct PacketHeader {
        uint8 version;
        uint64 nonce;
        uint32 srcEid;
        bytes32 sender;
        uint32 dstEid;
        bytes32 receiver;
    }

    uint256 public constant FDC_PROTOCOL_ID = 200;
    bytes32 public constant EVM_TRANSACTION_ATTESTATION_TYPE = bytes32("EVMTransaction");
    bytes32 public constant PACKET_SENT_SIG = keccak256("PacketSent(bytes,bytes,address)");
    uint256 public constant PACKET_HEADER_LENGTH = 81;
    uint256 public constant PACKET_MIN_LENGTH = 113;
    uint8 public constant PACKET_VERSION = 1;
    uint8 public constant TX_STATUS_SUCCESS = 1;

    // Sequential storage, set in `initialize` (not immutables). Append-only
    // across upgrades: never reorder or remove these; add new state only at the
    // end. The bases keep their state outside this layout — ownership,
    // initialization, timelock, and pause in ERC-7201 namespaces; the proxy's
    // implementation pointer in an ERC-1967 slot — so they never collide with it.
    IRelay public relay;
    address public receiveUln302;
    uint32 public localEid;

    mapping(uint32 srcEid => SourceConfig) public sourceConfigs;
    mapping(bytes32 packetKey => bool everVerified) public hasEverVerified;
    EnumerableSet.AddressSet private messageLibs;
    IFdcDVNFeeLib public feeLib;

    modifier onlyMessageLib() {
        require(messageLibs.contains(msg.sender), OnlyMessageLib());
        _;
    }

    /// @dev The implementation is never initialized directly; the constructor only
    ///      disables initializers so the logic contract cannot be taken over. The
    ///      upgrade-safety validator flags any constructor, so the intent is waived
    ///      here (`testImplementationCannotBeInitialized` proves the disable holds).
    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @inheritdoc IIFdcVerifierDVN
    function initialize(
        address _relay,
        address _receiveUln302,
        uint32 _localEid,
        address _initialOwner
    )
        external
        initializer
    {
        require(_relay != address(0) && _receiveUln302 != address(0), ZeroAddress());
        require(_localEid != 0, InvalidEid());
        __Ownable_init(_initialOwner);
        relay = IRelay(_relay);
        receiveUln302 = _receiveUln302;
        localEid = _localEid;
    }

    /// @inheritdoc IFdcVerifierDVN
    function verifyPacket(
        IEVMTransaction.Proof calldata _proof
    )
        external payable
        whenNotPaused
    {
        uint256 relayFee = relay.protocolFeeInWei(FDC_PROTOCOL_ID);
        require(msg.value >= relayFee, InsufficientRelayFee(relayFee, msg.value));

        bytes32 leaf = keccak256(abi.encode(_proof.data));
        require(
            relay.verify{value: msg.value}(
                FDC_PROTOCOL_ID,
                _proof.data.votingRound,
                leaf,
                _proof.merkleProof
            ),
            InvalidProof()
        );

        _validateResponseShape(_proof.data);

        IEVMTransaction.Event calldata packetSent = _findPacketSent(_proof.data.responseBody.events);

        (bytes memory encodedPayload, , ) = abi.decode(packetSent.data, (bytes, bytes, address));
        (bytes memory packetHeader, bytes32 payloadHash) = _splitPacket(encodedPayload);
        PacketHeader memory decodedHeader = _decodePacketHeader(packetHeader);

        SourceConfig memory config = sourceConfigs[decodedHeader.srcEid];
        require(config.fdcSourceId != bytes32(0), SourceNotConfigured(decodedHeader.srcEid));
        require(_proof.data.sourceId == config.fdcSourceId, WrongSourceId());
        // The config value is a floor: the FDC attestation proves the source
        // transaction had at least the requested confirmations, so a stronger
        // proof is strictly better evidence and must not be rejected. The
        // proven value is forwarded below, so an OApp whose receive-ULN
        // requires more than the floor can still be served.
        uint16 provenConfirmations = _proof.data.requestBody.requiredConfirmations;
        require(
            provenConfirmations >= config.requiredConfirmations,
            WrongConfirmations(provenConfirmations, config.requiredConfirmations)
        );
        require(packetSent.emitterAddress == config.sourceEndpointV2, WrongEmitter(packetSent.emitterAddress));

        // No-downgrade guard on the LIVE ULN vote: ReceiveUln302.verify
        // overwrites our slot, so a repeat submission may only create or
        // strengthen the vote, never weaken it. Because commitVerification
        // deletes the vote, `submitted` is false whenever re-verification is
        // genuinely needed (e.g. the nilify recovery flow), and a redundant
        // submission reverts as a whole — refunding the Relay fee — instead
        // of paying for a no-op.
        bytes32 headerHash = keccak256(packetHeader);
        (bool submitted, uint64 storedConfirmations) = IReceiveUlnLookup(receiveUln302).hashLookup(
            headerHash,
            payloadHash,
            address(this)
        );
        require(!submitted || provenConfirmations > storedConfirmations, AlreadyVerified(storedConfirmations));

        // Permanent historical record, never cleared; NOT an active-vote
        // signal — the worker gates submissions on `needsVerification`.
        bytes32 key = keccak256(abi.encode(headerHash, payloadHash));
        hasEverVerified[key] = true;

        IReceiveUlnE2(receiveUln302).verify(
            packetHeader,
            payloadHash,
            uint64(provenConfirmations)
        );

        emit Verified(
            key,
            _proof.data.votingRound,
            decodedHeader.receiver,
            decodedHeader.srcEid,
            decodedHeader.dstEid,
            decodedHeader.sender,
            decodedHeader.nonce,
            payloadHash
        );
    }

    /// @inheritdoc ILayerZeroDVN
    function assignJob(
        AssignJobParam calldata _param,
        bytes calldata _options
    )
        external payable
        onlyMessageLib
        returns (uint256 _fee)
    {
        // Payable only to satisfy ILayerZeroDVN; the DVN charges via getFee and
        // has no native-recovery path, so reject any value to avoid trapping it.
        require(msg.value == 0, NonZeroValue());
        return _quote(_param.dstEid, _param.confirmations, _param.sender, _options);
    }

    /// @inheritdoc IIFdcVerifierDVN
    function addSourceConfig(
        uint32 _srcEid,
        SourceConfig calldata _config
    )
        external
        onlyOwnerWithTimelock
    {
        require(_srcEid != 0, InvalidEid());
        require(_config.fdcSourceId != bytes32(0), InvalidSourceConfig());
        require(_config.sourceEndpointV2 != address(0), ZeroAddress());
        require(_config.requiredConfirmations > 0, InvalidConfirmations());
        require(sourceConfigs[_srcEid].fdcSourceId == bytes32(0), SourceAlreadyConfigured(_srcEid));
        sourceConfigs[_srcEid] = _config;
        emit SourceConfigAdded(_srcEid, _config);
    }

    /// @inheritdoc IIFdcVerifierDVN
    function removeSourceConfig(
        uint32 _srcEid
    )
        external
        onlyOwner
    {
        require(sourceConfigs[_srcEid].fdcSourceId != bytes32(0), SourceNotConfigured(_srcEid));
        delete sourceConfigs[_srcEid];
        emit SourceConfigRemoved(_srcEid);
    }

    /// @inheritdoc IIFdcVerifierDVN
    function addMessageLibs(
        address[] calldata _libs
    )
        external
        onlyOwner
    {
        for (uint256 i = 0; i < _libs.length; i++) {
            require(_libs[i] != address(0), ZeroAddress());
            require(messageLibs.add(_libs[i]), MessageLibAlreadyAdded(_libs[i]));
            emit MessageLibAdded(_libs[i]);
        }
    }

    /// @inheritdoc IIFdcVerifierDVN
    function removeMessageLibs(
        address[] calldata _libs
    )
        external
        onlyOwner
    {
        for (uint256 i = 0; i < _libs.length; i++) {
            require(messageLibs.remove(_libs[i]), NotMessageLib(_libs[i]));
            emit MessageLibRemoved(_libs[i]);
        }
    }

    /// @inheritdoc IIFdcVerifierDVN
    function setFeeLib(
        address _feeLib
    )
        external
        onlyOwner
    {
        feeLib = IFdcDVNFeeLib(_feeLib);
        emit FeeLibSet(_feeLib);
    }

    /// @inheritdoc IIFdcVerifierDVN
    function withdrawFee(
        address _lib,
        address _to,
        uint256 _amount
    )
        external
        onlyOwner
    {
        require(messageLibs.contains(_lib), OnlyMessageLib());
        require(_to != address(0), ZeroAddress());
        ISendLib(_lib).withdrawFee(_to, _amount);
        emit FeeWithdrawn(_lib, _to, _amount);
    }

    /// @inheritdoc IFdcVerifierDVN
    function isMessageLib(
        address _lib
    )
        external view
        returns (bool)
    {
        return messageLibs.contains(_lib);
    }

    /// @inheritdoc IFdcVerifierDVN
    function getMessageLibs()
        external view
        returns (address[] memory)
    {
        return messageLibs.values();
    }

    /// @inheritdoc IFdcVerifierDVN
    function rootAvailable(
        uint64 _votingRound
    )
        external view
        returns (bool)
    {
        return relay.isFinalized(FDC_PROTOCOL_ID, _votingRound);
    }

    /// @inheritdoc ILayerZeroDVN
    function getFee(
        uint32 _dstEid,
        uint64 _confirmations,
        address _sender,
        bytes calldata _options
    )
        external view
        returns (uint256 _fee)
    {
        return _quote(_dstEid, _confirmations, _sender, _options);
    }

    /// @inheritdoc IFdcVerifierDVN
    function needsVerification(
        bytes32 _headerHash,
        bytes32 _payloadHash,
        uint64 _minConfirmations
    )
        external view
        returns (bool)
    {
        // Live ULN state: `submitted` is cleared when commitVerification
        // consumes the vote, so a re-verification (e.g. after nilify) reports
        // as needed again. Contrast `hasEverVerified`, which never clears.
        // Mirrors the no-downgrade guard in `verifyPacket`: a vote weaker than
        // `_minConfirmations` counts as needing a (stronger) submission.
        (bool submitted, uint64 confirmations) = IReceiveUlnLookup(receiveUln302).hashLookup(
            _headerHash,
            _payloadHash,
            address(this)
        );
        return !submitted || confirmations < _minConfirmations;
    }

    /**
     * @notice Upgrades the UUPS implementation through the owner-timelock path.
     * @dev With a non-zero timelock duration, the exact call is queued for
     *      permissionless execution after its ETA. With duration zero, the
     *      owner's call executes immediately.
     * @param _newImplementation The new implementation address.
     * @param _data Optional post-upgrade initialization calldata.
     */
    function upgradeToAndCall(
        address _newImplementation,
        bytes memory _data
    )
        public payable
        override
        onlyOwnerWithTimelock
    {
        super.upgradeToAndCall(_newImplementation, _data);
    }

    /**
     * @notice Disabled: ownership can never be renounced.
     * @dev Governance is a permanent multisig, so an orphaned owner would
     *      brick source-config administration and the send-side fee lib wiring.
     *      Ownership can still be transferred (two-step) to rotate the multisig.
     */
    function renounceOwnership()
        public
        pure
        override
    {
        revert RenounceDisabled();
    }

    // UUPS authorization is enforced by `onlyOwnerWithTimelock` on
    // `upgradeToAndCall` above; this hook is intentionally empty.
    function _authorizeUpgrade(
        address _newImplementation
    )
        internal
        override
    {}

    // Pricing is delegated to the owner-set fee lib so the model can evolve
    // (flat fee, pushed gas oracle, FTSO conversion) without redeploying the
    // DVN. While no fee lib is configured, jobs are accepted and quoted at
    // zero.
    function _quote(
        uint32 _dstEid,
        uint64 _confirmations,
        address _sender,
        bytes calldata _options
    )
        internal view
        returns (uint256 _fee)
    {
        // FDC's requested-confirmations field is uint16, so this DVN can never
        // prove more than that. Reject an OApp whose receive-ULN asks for more
        // at quote/assign time — otherwise the worker buys a proof that can
        // never satisfy the commit.
        require(_confirmations <= type(uint16).max, ConfirmationsExceedFdcMax(_confirmations));

        IFdcDVNFeeLib lib = feeLib;
        if (address(lib) == address(0)) {
            return 0;
        }
        return lib.getFee(_dstEid, _confirmations, _sender, _options);
    }

    function _decodePacketHeader(
        bytes memory _packetHeader
    )
        internal view
        returns (PacketHeader memory _decoded)
    {
        require(_packetHeader.length == PACKET_HEADER_LENGTH, PacketTooShort(_packetHeader.length));
        _decoded.version = uint8(_packetHeader[0]);
        _decoded.nonce = _readUint64(_packetHeader, 1);
        _decoded.srcEid = _readUint32(_packetHeader, 9);
        _decoded.sender = _readBytes32(_packetHeader, 13);
        _decoded.dstEid = _readUint32(_packetHeader, 45);
        _decoded.receiver = _readBytes32(_packetHeader, 49);

        require(_decoded.version == PACKET_VERSION, WrongPacketVersion(_decoded.version));
        require(_decoded.dstEid == localEid, WrongPacketDestinationEid(_decoded.dstEid));
    }

    function _validateResponseShape(
        IEVMTransaction.Response calldata _response
    )
        internal pure
    {
        require(_response.attestationType == EVM_TRANSACTION_ATTESTATION_TYPE, InvalidAttestationType());
        require(_response.requestBody.listEvents, MissingRequestedLog());
        require(
            _response.requestBody.logIndices.length == 1,
            UnexpectedRequestedLogCount(_response.requestBody.logIndices.length)
        );
        require(_response.responseBody.status == TX_STATUS_SUCCESS, TransactionFailed(_response.responseBody.status));
        require(
            _response.responseBody.events.length == 1,
            UnexpectedRequestedLogCount(_response.responseBody.events.length)
        );
        require(
            _response.responseBody.events[0].logIndex == _response.requestBody.logIndices[0],
            MissingRequestedLog()
        );
        require(!_response.responseBody.events[0].removed, LogRemoved());
    }

    function _findPacketSent(
        IEVMTransaction.Event[] calldata _events
    )
        internal pure
        returns (IEVMTransaction.Event calldata)
    {
        require(_events.length == 1, UnexpectedRequestedLogCount(_events.length));
        require(
            _events[0].topics.length > 0 &&
            _events[0].topics[0] == PACKET_SENT_SIG,
            PacketSentLogMissing()
        );
        return _events[0];
    }

    function _splitPacket(
        bytes memory _encodedPayload
    )
        internal pure
        returns (bytes memory _header, bytes32 _payloadHash)
    {
        require(_encodedPayload.length >= PACKET_MIN_LENGTH, PacketTooShort(_encodedPayload.length));
        _header = new bytes(PACKET_HEADER_LENGTH);
        // Copy the header in one MCOPY (Cancun) rather than byte-by-byte. Both
        // data regions start 0x20 past their length word, and the length is
        // exact (PACKET_HEADER_LENGTH), so there is no over-copy.
        // solhint-disable-next-line no-inline-assembly
        assembly ("memory-safe") {
            mcopy(add(_header, 0x20), add(_encodedPayload, 0x20), PACKET_HEADER_LENGTH)
        }

        // Hash the payload tail directly in memory instead of first copying it
        // into a new bytes array. keccak256 takes a (pointer, length), so it can
        // hash the tail where it already sits — avoiding an allocation and copy
        // whose cost would grow with the payload size. The tail starts
        // PACKET_HEADER_LENGTH bytes past the length word; the PACKET_MIN_LENGTH
        // check above guarantees a non-negative length.
        // solhint-disable-next-line no-inline-assembly
        assembly ("memory-safe") {
            let payloadLength := mload(_encodedPayload)
            _payloadHash := keccak256(
                add(_encodedPayload, add(0x20, PACKET_HEADER_LENGTH)),
                sub(payloadLength, PACKET_HEADER_LENGTH)
            )
        }
    }

    /// @dev Caller guarantees `_offset + 32 <= _data.length`; unchecked, loads a full word.
    function _readUint64(
        bytes memory _data,
        uint256 _offset
    )
        private pure
        returns (uint64 _value)
    {
        // solhint-disable-next-line no-inline-assembly
        assembly ("memory-safe") {
            _value := shr(192, mload(add(add(_data, 0x20), _offset)))
        }
    }

    /// @dev Caller guarantees `_offset + 32 <= _data.length`; unchecked, loads a full word.
    function _readUint32(
        bytes memory _data,
        uint256 _offset
    )
        private pure
        returns (uint32 _value)
    {
        // solhint-disable-next-line no-inline-assembly
        assembly ("memory-safe") {
            _value := shr(224, mload(add(add(_data, 0x20), _offset)))
        }
    }

    /// @dev Caller guarantees `_offset + 32 <= _data.length`; unchecked, loads a full word.
    function _readBytes32(
        bytes memory _data,
        uint256 _offset
    )
        private pure
        returns (bytes32 _value)
    {
        // solhint-disable-next-line no-inline-assembly
        assembly ("memory-safe") {
            _value := mload(add(add(_data, 0x20), _offset))
        }
    }

}
