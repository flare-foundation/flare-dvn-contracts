// SPDX-License-Identifier: MIT
pragma solidity ^0.8.35;

import {ILayerZeroPriceFeed} from
    "@layerzerolabs/lz-evm-messagelib-v2/contracts/interfaces/ILayerZeroPriceFeed.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import {EnumerableSet} from "@openzeppelin/contracts/utils/structs/EnumerableSet.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {OwnableWithTimelock} from "../../utils/implementation/OwnableWithTimelock.sol";
import {IFdcDVNFeeLib} from "../../userInterfaces/IFdcDVNFeeLib.sol";
import {IIFdcDVNFeeLib} from "../interface/IIFdcDVNFeeLib.sol";

/**
 * @title FdcDVNFeeLib
 * @notice Prices FDC DVN jobs from LayerZero PriceFeed gas estimates - the
 *         destination `verifyPacket` and FDC root relaying - plus a fixed USD
 *         term converted at the PriceFeed's own source-native USD price.
 *         Detectably missing or invalid inputs revert; `IFdcDVNFeeLib`
 *         documents the formula and failures.
 * @dev UUPS implementation behind an ERC-1967 proxy, whose address is the
 *      stable one; upgrades use its owner-timelock path (immediate while the
 *      duration is zero).
 * @custom:security-contact security@flare.network
 */
contract FdcDVNFeeLib is IIFdcDVNFeeLib, OwnableWithTimelock, UUPSUpgradeable {
    using EnumerableSet for EnumerableSet.UintSet;

    // Caps `10 ** decimals` and rejects mistyped values; covers realistic
    // native tokens.
    uint8 public constant MAX_NATIVE_DECIMALS = 36;

    // `fixedUsd` is 1e18-scaled USD.
    uint256 public constant USD_SCALE = 1e18;

    // Sequential proxy storage (initialized, not immutable). Append-only once
    // an implementation is live: never reorder/remove; add new state only at
    // the end. Ownership, initialization, and timelock use ERC-7201
    // namespaces; the implementation pointer uses ERC-1967.

    // Decimals of this (source) chain's native token.
    uint8 public srcNativeDecimals;

    // Global, sized for the supported worst case: the work is logically the
    // same wherever the packet lands, though actual gas moves with the Relay
    // and ULN implementations and the chain's own pricing.
    uint64 public verifyGasUnits;
    uint32 public verifyCallDataSize;
    uint64 public rootRelayGasUnits;
    uint32 public rootRelayCallDataSize;

    // The destination whose canonical Relay already holds this deployment's FDC
    // roots, so nothing is relayed to it. Zero exempts no destination.
    uint32 public fdcHomeEid;

    mapping(uint32 dstEid => DstConfig) public dstConfigs;

    // LayerZero PriceFeed on this chain; zero disables quoting (fail closed).
    address public priceFeed;

    // Mirrors the nonzero `dstConfigs` keys.
    EnumerableSet.UintSet private configuredDstEids;

    /// @dev Disables initializers so the logic contract cannot be taken over.
    ///      The upgrade validator flags any constructor, hence the waiver;
    ///      `testImplementationCannotBeInitialized` proves the lock holds.
    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @inheritdoc IIFdcDVNFeeLib
    function initialize(
        address _initialOwner,
        FeeLibConfig calldata _config
    )
        external
        initializer
    {
        require(
            _config.srcNativeDecimals >= 1 && _config.srcNativeDecimals <= MAX_NATIVE_DECIMALS,
            InvalidDecimals()
        );
        __Ownable_init(_initialOwner);
        srcNativeDecimals = _config.srcNativeDecimals;
        fdcHomeEid = _config.fdcHomeEid;
        _setPriceFeed(_config.priceFeed);
        _setVerifyGas(_config.verifyGasUnits, _config.verifyCallDataSize);
        _setRootRelayGas(_config.rootRelayGasUnits, _config.rootRelayCallDataSize);
    }

    /// @inheritdoc IIFdcDVNFeeLib
    function setDstConfigs(
        uint32[] calldata _dstEids,
        DstConfig[] calldata _configs
    )
        external
        onlyOwnerWithTimelock
    {
        require(_dstEids.length == _configs.length, LengthMismatch());

        for (uint256 i = 0; i < _dstEids.length; i++) {
            uint32 dstEid = _dstEids[i];
            DstConfig calldata config = _configs[i];
            // Nonzero fixedUsd marks the destination configured, and is the only
            // margin over modelled cost.
            require(dstEid != 0 && config.fixedUsd != 0, InvalidConfig());
            dstConfigs[dstEid] = config;
            // An upsert: false here just means already tracked.
            configuredDstEids.add(dstEid);
            emit DstConfigSet(dstEid, config);
        }
    }

    /// @inheritdoc IIFdcDVNFeeLib
    function removeDstConfigs(
        uint32[] calldata _dstEids
    )
        external
        onlyOwner
    {
        for (uint256 i = 0; i < _dstEids.length; i++) {
            uint32 dstEid = _dstEids[i];
            // remove() returns false for an eid that was never priced.
            require(configuredDstEids.remove(dstEid), UnknownDst(dstEid));
            delete dstConfigs[dstEid];
            emit DstConfigRemoved(dstEid);
        }
    }

    /// @inheritdoc IIFdcDVNFeeLib
    function setPriceFeed(
        address _priceFeed
    )
        external
        onlyOwnerWithTimelock
    {
        _setPriceFeed(_priceFeed);
    }

    /// @inheritdoc IIFdcDVNFeeLib
    function setVerifyGas(
        uint64 _gasUnits,
        uint32 _callDataSize
    )
        external
        onlyOwnerWithTimelock
    {
        _setVerifyGas(_gasUnits, _callDataSize);
    }

    /// @inheritdoc IIFdcDVNFeeLib
    function setRootRelayGas(
        uint64 _gasUnits,
        uint32 _callDataSize
    )
        external
        onlyOwnerWithTimelock
    {
        _setRootRelayGas(_gasUnits, _callDataSize);
    }

    /// @inheritdoc IFdcDVNFeeLib
    function getConfiguredDstEids()
        external view
        returns (uint32[] memory _dstEids)
    {
        uint256[] memory values = configuredDstEids.values();
        _dstEids = new uint32[](values.length);
        for (uint256 i = 0; i < values.length; i++) {
            // Values only ever enter through setDstConfigs's uint32 parameter.
            _dstEids[i] = uint32(values[i]);
        }
    }

    /// @inheritdoc IFdcDVNFeeLib
    function getFee(
        uint32 _dstEid,
        uint64 _confirmations,
        address /* _sender */,
        bytes calldata _options
    )
        external view
        returns (uint256 _fee)
    {
        // No option type is supported, so reject rather than charge for an
        // instruction that would be discarded, as LayerZero's own fee lib does.
        require(_options.length == 0, UnsupportedOptions());
        // Pricing ignores the count, but this is a public quoting surface: a
        // price for a job FDC can never attest would be a misleading answer.
        require(_confirmations <= type(uint16).max, ConfirmationsExceedFdcMax(_confirmations));

        DstConfig memory config = dstConfigs[_dstEid];
        require(config.fixedUsd != 0, UnknownDst(_dstEid));
        address feed = priceFeed;
        require(feed != address(0), PriceFeedNotSet());

        // Price each transaction separately because L2 fee models charge
        // per-transaction overhead.
        (uint256 verifyFee, uint128 priceRatio, uint128 ratioDenominator, uint128 srcNativeUsd) =
            ILayerZeroPriceFeed(feed).estimateFeeByEid(_dstEid, verifyCallDataSize, verifyGasUnits);
        // An unconfigured entry returns zero rather than reverting, so fail
        // closed. A zero ratio with a nonzero fee is reachable: the OP-stack
        // model prices the L1 leg from Ethereum's entry, not the destination's.
        require(verifyFee != 0 && priceRatio != 0 && ratioDenominator != 0, InvalidGasQuote(_dstEid));
        _fee = verifyFee;

        if (_dstEid != fdcHomeEid) {
            _fee += _rootRelayFee(feed, _dstEid);
        }

        // The floor guards the summed gas legs - the terms a collapsed model
        // can shrink - before the margin is added, so the margin is never
        // absorbed into covering gas.
        _fee = Math.max(_fee, config.minFeeWei);

        require(srcNativeUsd != 0, InvalidSrcUsdPrice());
        // Round up to avoid quoting below the modelled cost.
        _fee += Math.mulDiv(
            config.fixedUsd,
            uint256(ratioDenominator) * (10 ** srcNativeDecimals),
            USD_SCALE * uint256(srcNativeUsd),
            Math.Rounding.Ceil
        );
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
        address
    )
        internal
        override
    {}

    function _setPriceFeed(
        address _priceFeed
    )
        internal
    {
        priceFeed = _priceFeed;
        emit PriceFeedSet(_priceFeed);
    }

    function _setVerifyGas(
        uint64 _gasUnits,
        uint32 _callDataSize
    )
        internal
    {
        require(_gasUnits != 0 && _callDataSize != 0, InvalidConfig());
        verifyGasUnits = _gasUnits;
        verifyCallDataSize = _callDataSize;
        emit VerifyGasSet(_gasUnits, _callDataSize);
    }

    function _setRootRelayGas(
        uint64 _gasUnits,
        uint32 _callDataSize
    )
        internal
    {
        require(_gasUnits != 0 && _callDataSize != 0, InvalidConfig());
        rootRelayGasUnits = _gasUnits;
        rootRelayCallDataSize = _callDataSize;
        emit RootRelayGasSet(_gasUnits, _callDataSize);
    }

    function _rootRelayFee(
        address _feed,
        uint32 _dstEid
    )
        private view
        returns (uint256)
    {
        (uint256 rootRelayFee, uint128 rootRelayRatio, , ) =
            ILayerZeroPriceFeed(_feed).estimateFeeByEid(_dstEid, rootRelayCallDataSize, rootRelayGasUnits);
        require(rootRelayFee != 0 && rootRelayRatio != 0, InvalidGasQuote(_dstEid));
        return rootRelayFee;
    }
}
