// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {IEVMTransaction} from "flare-periphery/src/flare/IEVMTransaction.sol";
import {IRelay} from "flare-periphery/src/flare/IRelay.sol";
import {ILayerZeroDVN} from "@layerzerolabs/lz-evm-messagelib-v2/contracts/uln/interfaces/ILayerZeroDVN.sol";
import {IReceiveUlnE2} from "@layerzerolabs/lz-evm-messagelib-v2/contracts/uln/interfaces/IReceiveUlnE2.sol";
import {IReceiveUlnLookup} from "../../userInterfaces/IReceiveUlnLookup.sol";
import {ISendLib} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ISendLib.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import {EnumerableSet} from "@openzeppelin/contracts/utils/structs/EnumerableSet.sol";
import {PausableWithRoles} from "../../utils/implementation/PausableWithRoles.sol";
import {IFdcVerifierDVN} from "../../userInterfaces/IFdcVerifierDVN.sol";
import {IIFdcVerifierDVN} from "../interface/IIFdcVerifierDVN.sol";
import {IFdcDVNFeeLib} from "../../userInterfaces/IFdcDVNFeeLib.sol";

/**
 * @title FdcVerifierDVN
 * @notice FDC-backed LayerZero V2 DVN, deployed once per destination chain.
 *         It proves source `PacketSent` logs against the local Relay,
 *         submits votes to `ReceiveUln302`, and implements send-side job
 *         quoting and assignment.
 * @dev UUPS proxy. Source additions and upgrades use the owner-timelock
 *      path; source removal and the role-gated pause are immediate. Removal
 *      does not clear stored ULN votes, so incident response must also
 *      rotate affected OApps' receive config (AGENTS.md).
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

    // Sequential proxy storage (initialized, not immutable). Append-only:
    // never reorder/remove; add new state only at the end. Ownership,
    // initialization, timelock, and pause use ERC-7201 namespaces; the
    // implementation pointer uses ERC-1967.
    IRelay public relay;
    address public receiveUln302;
    uint32 public localEid;

    mapping(uint32 srcEid => SourceConfig) public sourceConfigs;
    EnumerableSet.AddressSet private messageLibs;
    IFdcDVNFeeLib public feeLib;

    modifier onlyMessageLib() {
        require(messageLibs.contains(msg.sender), OnlyMessageLib());
        _;
    }

    /// @dev Disables initializers so the logic contract cannot be taken over.
    ///      The upgrade validator flags any constructor, hence the waiver;
    ///      `testImplementationCannotBeInitialized` proves the lock holds.
    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @inheritdoc IIFdcVerifierDVN
    function initialize(
        address _relay,
        address _receiveUln302,
        uint32 _localEid,
        address _initialOwner,
        address _feeLib,
        address[] calldata _messageLibs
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
        _setFeeLib(_feeLib);
        _addMessageLibs(_messageLibs);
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

        // The canonical Relay reverts internally on an invalid Merkle proof;
        // InvalidProof() only fires if a Relay returns false without
        // reverting. A bad proof reverts this call either way.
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
        // FDC proves at least the requested confirmation count. Treat the
        // config as a floor and forward the proven value, serving OApps that
        // require more.
        uint16 provenConfirmations = _proof.data.requestBody.requiredConfirmations;
        require(
            provenConfirmations >= config.requiredConfirmations,
            WrongConfirmations(provenConfirmations, config.requiredConfirmations)
        );
        require(packetSent.emitterAddress == config.sourceEndpointV2, WrongEmitter(packetSent.emitterAddress));

        // ReceiveUln302.verify overwrites this DVN's live vote; accept only
        // a new or stronger vote. commitVerification clears it, allowing
        // legitimate re-verification (e.g. nilify recovery). Redundant
        // submissions revert atomically, including the Relay fee.
        bytes32 headerHash = keccak256(packetHeader);
        (bool submitted, uint64 storedConfirmations) = IReceiveUlnLookup(receiveUln302).hashLookup(
            headerHash,
            payloadHash,
            address(this)
        );
        require(!submitted || provenConfirmations > storedConfirmations, AlreadyVerified(storedConfirmations));

        IReceiveUlnE2(receiveUln302).verify(
            packetHeader,
            payloadHash,
            uint64(provenConfirmations)
        );

        emit Verified(
            keccak256(abi.encode(headerHash, payloadHash)),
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
        _addMessageLibs(_libs);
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
        _setFeeLib(_feeLib);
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
        // A requirement above the FDC ceiling can never be met, so answering
        // "true" would loop the worker through unprovable proof purchases.
        require(_minConfirmations <= type(uint16).max, ConfirmationsExceedFdcMax(_minConfirmations));
        // Mirrors verifyPacket's live-vote guard: true when no vote is
        // stored (including after consumption) or the stored vote is below
        // `_minConfirmations`.
        (bool submitted, uint64 confirmations) = IReceiveUlnLookup(receiveUln302).hashLookup(
            _headerHash,
            _payloadHash,
            address(this)
        );
        return !submitted || confirmations < _minConfirmations;
    }

    /**
     * @notice Upgrades the UUPS implementation through the owner-timelock
     *         path: with a nonzero duration the exact call is queued for
     *         permissionless execution after its ETA; with zero it executes
     *         immediately.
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

    /// @dev Empty: authorization is `onlyOwnerWithTimelock` on the
    ///      `upgradeToAndCall` wrapper above.
    function _authorizeUpgrade(
        address _newImplementation
    )
        internal
        override
    {}

    function _setFeeLib(
        address _feeLib
    )
        internal
    {
        feeLib = IFdcDVNFeeLib(_feeLib);
        emit FeeLibSet(_feeLib);
    }

    function _addMessageLibs(
        address[] calldata _libs
    )
        internal
    {
        for (uint256 i = 0; i < _libs.length; i++) {
            require(_libs[i] != address(0), ZeroAddress());
            require(messageLibs.add(_libs[i]), MessageLibAlreadyAdded(_libs[i]));
            emit MessageLibAdded(_libs[i]);
        }
    }

    // Pricing is delegated so the model can evolve without redeploying the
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
        // FDC confirmations are uint16, so reject a higher send-side demand.
        // This covers the sender's config only: the receiver's requirement
        // lives in its own receive-ULN config on the destination chain, which
        // needsVerification bounds instead.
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
        // Unreachable defence in depth: the only caller passes the buffer
        // `_splitPacket` allocates, which is always exactly
        // PACKET_HEADER_LENGTH. Kept so the offset reads below cannot become
        // unchecked if a future caller appears.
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
            // PacketSent has no indexed parameters, so a genuine emission
            // carries exactly its signature.
            _events[0].topics.length == 1 &&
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
        // Cancun MCOPY copies the exact 81-byte header without over-copy.
        // solhint-disable-next-line no-inline-assembly
        assembly ("memory-safe") {
            mcopy(add(_header, 0x20), add(_encodedPayload, 0x20), PACKET_HEADER_LENGTH)
        }

        // Hash the tail in place to avoid a size-dependent allocation and
        // copy; the PACKET_MIN_LENGTH check makes the subtraction safe.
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
