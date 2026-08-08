// SPDX-License-Identifier: MIT
pragma solidity ^0.8.35;

import {IEVMTransaction} from "flare-periphery/src/flare/IEVMTransaction.sol";
import {IRelay} from "flare-periphery/src/flare/IRelay.sol";
import {IReceiveUlnE2} from "@layerzerolabs/lz-evm-messagelib-v2/contracts/uln/interfaces/IReceiveUlnE2.sol";
import {IReceiveUlnLookup} from "../../userInterfaces/IReceiveUlnLookup.sol";
import {ISendLib} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ISendLib.sol";
import {PacketV1Codec} from "@layerzerolabs/lz-evm-protocol-v2/contracts/messagelib/libs/PacketV1Codec.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import {EnumerableSet} from "@openzeppelin/contracts/utils/structs/EnumerableSet.sol";
import {PausableWithRoles} from "../../utils/implementation/PausableWithRoles.sol";
import {IFdcVerifierDVN} from "../../userInterfaces/IFdcVerifierDVN.sol";
import {IIFdcVerifierDVN} from "../interface/IIFdcVerifierDVN.sol";
import {IRelayFeeExemption} from "../interface/IRelayFeeExemption.sol";
import {IFdcDVNFeeLib} from "../../userInterfaces/IFdcDVNFeeLib.sol";

/**
 * @title FdcVerifierDVN
 * @notice FDC-backed LayerZero V2 DVN, deployed once per chain and serving
 *         both roles: it proves source `PacketSent` logs against the local
 *         Relay, submits votes to `ReceiveUln302`, and implements send-side
 *         job quoting and assignment.
 * @dev UUPS proxy. Source config changes and upgrades use the owner-timelock
 *      path; source removal and the role-gated pause are immediate. Removal
 *      does not clear stored ULN votes, so incident response must also
 *      rotate affected OApps' receive config (AGENTS.md).
 */
contract FdcVerifierDVN is IIFdcVerifierDVN, PausableWithRoles, UUPSUpgradeable {
    using EnumerableSet for EnumerableSet.AddressSet;
    using EnumerableSet for EnumerableSet.UintSet;
    using PacketV1Codec for bytes;

    uint256 public constant FDC_PROTOCOL_ID = 200;
    bytes32 public constant EVM_TRANSACTION_ATTESTATION_TYPE = bytes32("EVMTransaction");
    bytes32 public constant PACKET_SENT_SIG = keccak256("PacketSent(bytes,bytes,address)");
    uint256 public constant PACKET_MIN_LENGTH = 113;

    // `PacketSent`'s ABI head is three words, so the first member always
    // starts here. Any other value is a crafted envelope, not an encoding.
    uint256 public constant PACKET_SENT_DATA_OFFSET = 0x60;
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

    // Mirrors the configured `sourceConfigs` keys.
    EnumerableSet.UintSet private configuredSrcEids;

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
        external payable
        whenNotPaused
    {
        uint256 relayFee = effectiveRelayFee();
        require(msg.value >= relayFee, InsufficientRelayFee(relayFee, msg.value));
        uint256 excessFee = msg.value - relayFee;

        // The canonical Relay reverts internally on an invalid Merkle proof;
        // InvalidProof() only fires if a Relay returns false without
        // reverting. A bad proof reverts this call either way.
        bytes32 leaf = keccak256(abi.encode(_proof.data));
        require(
            relay.verify{value: relayFee}(
                FDC_PROTOCOL_ID,
                _proof.data.votingRound,
                leaf,
                _proof.merkleProof
            ),
            InvalidProof()
        );

        IEVMTransaction.Event calldata packetSent = _validatePacketSentLog(_proof.data);

        bytes calldata packet = _packetFromEventData(packetSent.data);
        bytes32 payloadHash = packet.payloadHash();
        _validatePacketHeader(packet);

        // Header fields are re-read at each use rather than hoisted: stack-too-deep.
        SourceConfig memory config = sourceConfigs[packet.srcEid()];
        require(config.fdcSourceId != bytes32(0), SourceNotConfigured(packet.srcEid()));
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
        bytes32 headerHash = keccak256(packet.header());
        (bool submitted, uint64 storedConfirmations) = IReceiveUlnLookup(receiveUln302).hashLookup(
            headerHash,
            payloadHash,
            address(this)
        );
        require(!submitted || provenConfirmations > storedConfirmations, AlreadyVerified(storedConfirmations));

        IReceiveUlnE2(receiveUln302).verify(
            packet.header(),
            payloadHash,
            uint64(provenConfirmations)
        );

        _emitVerified(packet, _proof.data.votingRound, headerHash, payloadHash);

        // Refund only after verification and the ULN vote. A failed refund
        // reverts the entire transaction, including the Relay payment and vote.
        if (excessFee != 0) {
            // solhint-disable-next-line avoid-low-level-calls
            (bool success, ) = payable(msg.sender).call{value: excessFee}("");
            require(success, ExcessFeeRefundFailed(msg.sender, excessFee));
        }
    }

    /**
     * @notice Buys a verification job for one outbound packet. Callable only by
     *         an allowlisted message library, which is what makes the quote
     *         binding rather than advisory.
     * @dev Written out rather than inherited: `ILayerZeroDVN` is a vendored
     *      interface documented with `//` comments, so inheriting its docs
     *      resolves to nothing and leaves this absent from devdoc and userdoc.
     * @param _param The job, whose `dstEid` selects the destination priced.
     * @param _options Must be empty; no option type is supported.
     * @return _fee Fee in source-chain native wei, from the fee lib.
     */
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
    function setSourceConfig(
        uint32[] calldata _srcEids,
        SourceConfig[] calldata _configs
    )
        external
        onlyOwnerWithTimelock
    {
        require(_srcEids.length == _configs.length, LengthMismatch());

        for (uint256 i = 0; i < _srcEids.length; i++) {
            uint32 srcEid = _srcEids[i];
            SourceConfig calldata config = _configs[i];
            require(srcEid != 0, InvalidEid());
            require(config.fdcSourceId != bytes32(0), InvalidSourceConfig());
            require(config.sourceEndpointV2 != address(0), ZeroAddress());
            require(config.requiredConfirmations > 0, InvalidConfirmations());
            sourceConfigs[srcEid] = config;
            // An upsert: false here just means already tracked.
            configuredSrcEids.add(srcEid);
            emit SourceConfigSet(srcEid, config);
        }
    }

    /// @inheritdoc IIFdcVerifierDVN
    function removeSourceConfig(
        uint32[] calldata _srcEids
    )
        external
        onlyOwner
    {
        for (uint256 i = 0; i < _srcEids.length; i++) {
            uint32 srcEid = _srcEids[i];
            // remove() returns false for an eid that was never configured.
            require(configuredSrcEids.remove(srcEid), SourceNotConfigured(srcEid));
            delete sourceConfigs[srcEid];
            emit SourceConfigRemoved(srcEid);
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
            // Values only ever enter through setSourceConfig's uint32 parameter.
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

    /**
     * @notice Quotes a verification job without buying it. Permissionless, so
     *         it is also how an OApp discovers whether a route is served: an
     *         unpriced destination reverts rather than quoting zero.
     * @dev NatSpec is written out rather than inherited, for the reason given
     *      on `assignJob`.
     * @param _dstEid LayerZero endpoint id of the destination chain.
     * @param _confirmations Requested source confirmations (unused; the fee
     *        does not vary with them).
     * @param _sender The source OApp (unused).
     * @param _options Must be empty; no option type is supported.
     * @return _fee Fee in source-chain native wei.
     */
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

    /// @inheritdoc IFdcVerifierDVN
    function effectiveRelayFee()
        public view
        returns (uint256)
    {
        if (IRelayFeeExemption(address(relay)).feeExemptAddress(address(this))) {
            return 0;
        }
        return relay.protocolFeeInWei(FDC_PROTOCOL_ID);
    }

    /// @dev Empty: authorization is `onlyOwnerWithTimelock` on the
    ///      `upgradeToAndCall` wrapper above.
    function _authorizeUpgrade(
        address _newImplementation
    )
        internal
        override
    {}

    // An unset fee lib would quote every job at zero.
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
        bytes calldata _packet,
        uint64 _votingRound,
        bytes32 _headerHash,
        bytes32 _payloadHash
    )
        internal
    {
        emit Verified(
            keccak256(abi.encode(_headerHash, _payloadHash)),
            _votingRound,
            _packet.receiver(),
            _packet.srcEid(),
            _packet.dstEid(),
            _packet.sender(),
            _packet.nonce(),
            _payloadHash
        );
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
        // Both guards are the DVN's own: what it can deliver, checked before a
        // replaceable fee lib is asked what it costs.
        require(_options.length == 0, UnsupportedOptions());
        // FDC confirmations are uint16, so reject a higher send-side demand.
        // This covers the sender's config only: the receiver's requirement
        // lives in its own receive-ULN config on the destination chain, which
        // needsVerification bounds instead.
        require(_confirmations <= type(uint16).max, ConfirmationsExceedFdcMax(_confirmations));

        // A real quote is never zero: fixedUsd is mandatory and the gas legs are guarded.
        _fee = feeLib.getFee(_dstEid, _confirmations, _sender, _options);
        require(_fee != 0, ZeroFeeQuoted(_dstEid));
    }

    function _validatePacketHeader(
        bytes calldata _packet
    )
        internal view
    {
        require(_packet.version() == PACKET_VERSION, WrongPacketVersion(_packet.version()));
        require(_packet.dstEid() == localEid, WrongPacketDestinationEid(_packet.dstEid()));
    }

    // Slices the packet out of the log's ABI tuple, keeping it in calldata for
    // PacketV1Codec and verify(); abi.decode would copy to memory. The offset
    // is pinned because an in-bounds crafted one would select other bytes
    // rather than revert.
    function _packetFromEventData(
        bytes calldata _data
    )
        internal pure
        returns (bytes calldata)
    {
        uint256 offset = uint256(bytes32(_data[0:32]));
        require(offset == PACKET_SENT_DATA_OFFSET, MalformedPacketSentData(offset));
        uint256 length = uint256(bytes32(_data[offset:offset + 32]));
        require(length >= PACKET_MIN_LENGTH, PacketTooShort(length));
        return _data[offset + 32:offset + 32 + length];
    }

    // Also returns the log, so the single-event bound is not asserted twice.
    function _validatePacketSentLog(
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
        IEVMTransaction.Event calldata packetSent = _response.responseBody.events[0];
        require(packetSent.logIndex == _response.requestBody.logIndices[0], MissingRequestedLog());
        require(!packetSent.removed, LogRemoved());
        require(
            // PacketSent has no indexed parameters, so a genuine emission
            // carries exactly its signature.
            packetSent.topics.length == 1 &&
            packetSent.topics[0] == PACKET_SENT_SIG,
            PacketSentLogMissing()
        );
        return packetSent;
    }

}
