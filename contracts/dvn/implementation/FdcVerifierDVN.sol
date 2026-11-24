// SPDX-License-Identifier: MIT
pragma solidity ^0.8.35;

import {IEVMTransaction} from "flare-periphery/src/flare/IEVMTransaction.sol";
import {IRelay} from "flare-periphery/src/flare/IRelay.sol";
import {IReceiveUlnE2} from "@layerzerolabs/lz-evm-messagelib-v2/contracts/uln/interfaces/IReceiveUlnE2.sol";
import {IReceiveUlnLookup} from "../../userInterfaces/IReceiveUlnLookup.sol";
import {ILayerZeroEndpointV2} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {ISendLib} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ISendLib.sol";
import {PacketV1Codec} from "@layerzerolabs/lz-evm-protocol-v2/contracts/messagelib/libs/PacketV1Codec.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import {EnumerableSet} from "@openzeppelin/contracts/utils/structs/EnumerableSet.sol";
import {PausableWithRoles} from "../../utils/implementation/PausableWithRoles.sol";
import {IFdcVerifierDVN} from "../../userInterfaces/IFdcVerifierDVN.sol";
import {IIFdcVerifierDVN} from "../interface/IIFdcVerifierDVN.sol";
import {IFdcDVNFeeLib} from "../../userInterfaces/IFdcDVNFeeLib.sol";

/**
 * @title FdcVerifierDVN
 * @notice FDC-backed LayerZero V2 DVN, deployed once per chain and serving
 *         both roles: it quotes and assigns send-side jobs, logging each as
 *         `JobAssigned`, and it proves a source instance's `JobAssigned` log
 *         against the local Relay and submits the vote to `ReceiveUln302`.
 * @dev UUPS implementation behind an ERC-1967 proxy, which is the address
 *      OApps configure. Source config changes and upgrades use the
 *      owner-timelock path; source removal and the role-gated pause are
 *      immediate. Removal
 *      does not clear stored ULN votes, so incident response must also
 *      rotate affected OApps' receive config (docs/operations.md).
 * @custom:security-contact security@flare.network
 */
contract FdcVerifierDVN is IIFdcVerifierDVN, PausableWithRoles, UUPSUpgradeable {
    using EnumerableSet for EnumerableSet.AddressSet;
    using EnumerableSet for EnumerableSet.UintSet;
    using PacketV1Codec for bytes;

    uint256 public constant FDC_PROTOCOL_ID = 200;
    bytes32 public constant EVM_TRANSACTION_ATTESTATION_TYPE = bytes32("EVMTransaction");
    bytes32 public constant JOB_ASSIGNED_SIG = keccak256("JobAssigned(bytes,bytes32,uint64)");
    uint256 public constant PACKET_HEADER_LENGTH = 81;

    // `JobAssigned`'s ABI head is three words, so the header always starts
    // here. Any other value is a crafted envelope, not an encoding.
    uint256 public constant JOB_ASSIGNED_DATA_OFFSET = 0x60;
    uint8 public constant PACKET_VERSION = 1;
    uint8 public constant TX_STATUS_SUCCESS = 1;

    // In the implementation's code, so no proxy storage holds it.
    /// @custom:oz-upgrades-unsafe-allow state-variable-immutable
    address public immutable endpoint;

    // Sequential proxy storage (initialized, not immutable). Append-only:
    // never reorder/remove; add new state only at the end. Ownership,
    // initialization, timelock, and pause use ERC-7201 namespaces; the
    // implementation pointer uses ERC-1967.
    IRelay public relay;
    address public receiveUln302;
    uint32 public localEid;

    mapping(uint32 srcEid => SrcConfig) public srcConfigs;
    EnumerableSet.AddressSet private messageLibs;
    IFdcDVNFeeLib public feeLib;

    // Mirrors the configured `srcConfigs` keys.
    EnumerableSet.UintSet private configuredSrcEids;

    modifier onlyMessageLib() {
        require(messageLibs.contains(msg.sender), OnlyMessageLib());
        _;
    }

    /// @param _endpoint This chain's LayerZero EndpointV2, which `assignJob`
    ///        asks who is sending.
    /// @dev Disables initializers so the logic contract cannot be taken over.
    ///      The upgrade validator flags any constructor, hence the waiver;
    ///      `testImplementationCannotBeInitialized` proves the lock holds.
    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor(
        address _endpoint
    ) {
        require(_endpoint != address(0), ZeroAddress());
        endpoint = _endpoint;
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
        require(_relay != address(0), ZeroAddress());
        require(_localEid != 0, InvalidEid());
        __Ownable_init(_initialOwner);
        relay = IRelay(_relay);
        _setReceiveUln302(_receiveUln302);
        localEid = _localEid;
        _setFeeLib(_feeLib);
        _addMessageLibs(_messageLibs);
    }

    /// @inheritdoc IFdcVerifierDVN
    function verifyPacket(
        IEVMTransaction.Proof calldata _proof
    )
        external
        whenNotPaused
    {
        IEVMTransaction.Event calldata jobAssigned = _validateJobAssignedLog(_proof.data);

        (bytes calldata header, bytes32 payloadHash) = _jobFromEventData(jobAssigned.data);
        _validatePacketHeader(header);

        // Header fields are re-read at each use rather than hoisted: stack-too-deep.
        SrcConfig memory config = srcConfigs[header.srcEid()];
        require(config.fdcSourceId != bytes32(0), SrcNotConfigured(header.srcEid()));
        require(_proof.data.sourceId == config.fdcSourceId, WrongSourceId());
        // FDC proves at least the requested confirmation count. Treat the
        // config as a floor and forward the proven value, serving OApps that
        // require more.
        uint16 provenConfirmations = _proof.data.requestBody.requiredConfirmations;
        require(
            provenConfirmations >= config.requiredConfirmations,
            WrongConfirmations(provenConfirmations, config.requiredConfirmations)
        );
        require(jobAssigned.emitterAddress == config.srcDvn, WrongEmitter(jobAssigned.emitterAddress));

        // Unrelated attestations are rejected before the fee-exempt Relay call.
        // The canonical Relay reverts internally on an invalid Merkle proof;
        // InvalidProof() only fires if a Relay returns false without
        // reverting. A bad proof reverts this call either way.
        require(
            relay.verify(
                FDC_PROTOCOL_ID,
                _proof.data.votingRound,
                keccak256(abi.encode(_proof.data)),
                _proof.merkleProof
            ),
            InvalidProof()
        );

        // ReceiveUln302.verify overwrites this DVN's live vote; accept only
        // a new or stronger vote. A commit clears it when the config it
        // resolved includes this DVN, allowing legitimate re-verification
        // (e.g. nilify recovery). Redundant submissions revert atomically.
        bytes32 headerHash = keccak256(header);
        (bool submitted, uint64 storedConfirmations) = IReceiveUlnLookup(receiveUln302).hashLookup(
            headerHash,
            payloadHash,
            address(this)
        );
        require(!submitted || provenConfirmations > storedConfirmations, AlreadyVerified(storedConfirmations));

        IReceiveUlnE2(receiveUln302).verify(
            header,
            payloadHash,
            uint64(provenConfirmations)
        );

        _emitVerified(header, _proof.data.votingRound, headerHash, payloadHash, provenConfirmations);
    }

    /// @inheritdoc IFdcVerifierDVN
    function assignJob(
        AssignJobParam calldata _param,
        bytes calldata _options
    )
        external payable
        onlyMessageLib
        whenNotPaused
        returns (uint256 _fee)
    {
        // Payable only to satisfy ILayerZeroDVN. The fee is the value this
        // returns, which the send library accrues; nothing is paid here, and
        // there is no native-recovery path, so reject any value.
        require(msg.value == 0, NonZeroValue());
        _validateJob(_param);
        _fee = _quote(_param.dstEid, _param.confirmations, _param.sender, _options);
        // The destination proves this log rather than PacketSent, which also
        // carries the message and the options.
        emit JobAssigned(_param.packetHeader, _param.payloadHash, _param.confirmations);
    }

    /// @inheritdoc IIFdcVerifierDVN
    function setSrcConfigs(
        uint32[] calldata _srcEids,
        SrcConfig[] calldata _configs
    )
        external
        onlyOwnerWithTimelock
    {
        require(_srcEids.length == _configs.length, LengthMismatch());

        for (uint256 i = 0; i < _srcEids.length; i++) {
            uint32 srcEid = _srcEids[i];
            SrcConfig calldata config = _configs[i];
            require(srcEid != 0, InvalidEid());
            require(config.fdcSourceId != bytes32(0), InvalidSrcConfig());
            require(config.srcDvn != address(0), ZeroAddress());
            require(config.requiredConfirmations > 0, InvalidConfirmations());
            srcConfigs[srcEid] = config;
            // An upsert: false here just means already tracked.
            configuredSrcEids.add(srcEid);
            emit SrcConfigSet(srcEid, config);
        }
    }

    /// @inheritdoc IIFdcVerifierDVN
    function removeSrcConfigs(
        uint32[] calldata _srcEids
    )
        external
        onlyOwner
    {
        for (uint256 i = 0; i < _srcEids.length; i++) {
            uint32 srcEid = _srcEids[i];
            // remove() returns false for an eid that was never configured.
            require(configuredSrcEids.remove(srcEid), SrcNotConfigured(srcEid));
            delete srcConfigs[srcEid];
            emit SrcConfigRemoved(srcEid);
        }
    }

    /// @inheritdoc IIFdcVerifierDVN
    function addMessageLibs(
        address[] calldata _libs
    )
        external
        onlyOwnerWithTimelock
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
        onlyOwnerWithTimelock
    {
        _setFeeLib(_feeLib);
    }

    /// @inheritdoc IIFdcVerifierDVN
    function setReceiveUln302(
        address _receiveUln302
    )
        external
        onlyOwnerWithTimelock
    {
        _setReceiveUln302(_receiveUln302);
    }

    /// @inheritdoc IIFdcVerifierDVN
    function withdrawFee(
        address _lib,
        address _to,
        uint256 _amount
    )
        external
        onlyOwnerWithTimelock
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
    function getConfiguredSrcEids()
        external view
        returns (uint32[] memory _srcEids)
    {
        uint256[] memory values = configuredSrcEids.values();
        _srcEids = new uint32[](values.length);
        for (uint256 i = 0; i < values.length; i++) {
            // Values only ever enter through setSrcConfigs's uint32 parameter.
            _srcEids[i] = uint32(values[i]);
        }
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

    /// @inheritdoc IFdcVerifierDVN
    function getFee(
        uint32 _dstEid,
        uint64 _confirmations,
        address _sender,
        bytes calldata _options
    )
        external view
        whenNotPaused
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
        whenNotPaused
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

    // Every proxy is born with a pricing hook configured. Only nonzero is
    // enforced - an address that cannot price still fails at quote time.
    function _setFeeLib(
        address _feeLib
    )
        internal
    {
        require(_feeLib != address(0), ZeroAddress());
        feeLib = IFdcDVNFeeLib(_feeLib);
        emit FeeLibSet(_feeLib);
    }

    function _setReceiveUln302(
        address _receiveUln302
    )
        internal
    {
        require(_receiveUln302 != address(0), ZeroAddress());
        receiveUln302 = _receiveUln302;
        emit ReceiveUln302Set(_receiveUln302);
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

    // separate function to avoid stack-too-deep in coverage
    function _emitVerified(
        bytes calldata _header,
        uint64 _votingRound,
        bytes32 _headerHash,
        bytes32 _payloadHash,
        uint16 _provenConfirmations
    )
        internal
    {
        emit Verified(
            keccak256(abi.encode(_headerHash, _payloadHash)),
            _votingRound,
            _header.receiver(),
            _header.srcEid(),
            _header.dstEid(),
            _header.sender(),
            _header.nonce(),
            _payloadHash,
            uint64(_provenConfirmations)
        );
    }

    // Pricing is delegated so the model can evolve without redeploying the
    // DVN. It can never be cleared, so there is no unpriced state; only
    // nonzero is enforced, and a hook that cannot price fails at quote time.
    function _quote(
        uint32 _dstEid,
        uint64 _confirmations,
        address _sender,
        bytes calldata _options
    )
        internal view
        returns (uint256 _fee)
    {
        // Both guards are the DVN's own: what it can deliver, checked before a
        // replaceable fee lib is asked what it costs.
        require(_options.length == 0, UnsupportedOptions());
        // FDC confirmations are uint16, so reject a higher send-side demand.
        // This covers the sender's config only: the receiver's requirement
        // lives in its own receive-ULN config on the destination chain, which
        // needsVerification bounds instead.
        require(_confirmations <= type(uint16).max, ConfirmationsExceedFdcMax(_confirmations));

        // A zero quote would sell verification for free, so fail closed. Under
        // the current fee lib a real quote is never zero (fixedUsd is mandatory
        // and the gas legs are guarded), but the hook is replaceable.
        _fee = feeLib.getFee(_dstEid, _confirmations, _sender, _options);
        require(_fee != 0, ZeroFeeQuoted(_dstEid));
    }

    // The Endpoint vouches for who is sending, where to, and through which
    // library; that library still vouches for nonce, receiver and payload hash.
    function _validateJob(
        AssignJobParam calldata _param
    )
        internal view
    {
        (uint32 dstEid, address sender) = ILayerZeroEndpointV2(endpoint).getSendContext();
        require(sender != address(0), NotInSend());
        bytes calldata header = _param.packetHeader;
        require(header.length == PACKET_HEADER_LENGTH, WrongPacketHeaderLength(header.length));
        require(
            _param.sender == sender &&
            _param.dstEid == dstEid &&
            header.sender() == bytes32(uint256(uint160(sender))) &&
            header.dstEid() == dstEid &&
            header.version() == PACKET_VERSION &&
            header.srcEid() == localEid &&
            msg.sender == ILayerZeroEndpointV2(endpoint).getSendLibrary(sender, dstEid),
            JobMismatchesSend()
        );
    }

    function _validatePacketHeader(
        bytes calldata _header
    )
        internal view
    {
        require(_header.version() == PACKET_VERSION, WrongPacketVersion(_header.version()));
        require(_header.dstEid() == localEid, WrongPacketDstEid(_header.dstEid()));
    }

    // Slices the header out of the log's ABI tuple, keeping it in calldata for
    // PacketV1Codec and verify(); abi.decode would copy to memory. The offset
    // is pinned because an in-bounds crafted one would select other bytes
    // rather than revert. The third head word, the job's confirmations, is
    // for the worker and not enforced.
    function _jobFromEventData(
        bytes calldata _data
    )
        internal pure
        returns (bytes calldata _header, bytes32 _payloadHash)
    {
        uint256 offset = uint256(bytes32(_data[0:32]));
        require(offset == JOB_ASSIGNED_DATA_OFFSET, MalformedJobAssignedData(offset));
        _payloadHash = bytes32(_data[32:64]);
        uint256 length = uint256(bytes32(_data[offset:offset + 32]));
        require(length == PACKET_HEADER_LENGTH, WrongPacketHeaderLength(length));
        _header = _data[offset + 32:offset + 32 + length];
    }

    // Also returns the log, so the single-event bound is not asserted twice.
    function _validateJobAssignedLog(
        IEVMTransaction.Response calldata _response
    )
        internal pure
        returns (IEVMTransaction.Event calldata)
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
        IEVMTransaction.Event calldata jobAssigned = _response.responseBody.events[0];
        require(jobAssigned.logIndex == _response.requestBody.logIndices[0], MissingRequestedLog());
        require(!jobAssigned.removed, LogRemoved());
        require(
            // JobAssigned has no indexed parameters, so a genuine emission
            // carries exactly its signature.
            jobAssigned.topics.length == 1 &&
            jobAssigned.topics[0] == JOB_ASSIGNED_SIG,
            JobAssignedLogMissing()
        );
        return jobAssigned;
    }

}
