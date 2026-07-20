// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {ContractRegistry} from "flare-periphery/src/flare/ContractRegistry.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {EnumerableSet} from "@openzeppelin/contracts/utils/structs/EnumerableSet.sol";
import {IFdcDVNFeeLib} from "../userInterfaces/IFdcDVNFeeLib.sol";
import {IIFdcDVNFeeLib} from "../interface/IIFdcDVNFeeLib.sol";
import {IFtsoV2} from "../userInterfaces/IFtsoV2.sol";

/**
 * @title FdcDVNFeeLib
 * @notice Prices verification jobs for the Flare FDC DVN, following the
 *         push-oracle design: an off-chain updater pushes destination gas
 *         prices (and, on chains without FTSO, native USD prices) on-chain,
 *         and `getFee` computes
 *         `max((gasUnits * dstGasPrice + relayFeeWei) * dstUsd / srcUsd * multiplier,
 *         floorUsd / srcUsd)` in source-chain native wei. Where an FTSO feed
 *         id is configured (Flare chains), the native USD price is read live
 *         from FTSO via the ContractRegistry instead of being pushed. Quotes
 *         revert on stale inputs or unconfigured destinations, so a dead
 *         updater fails safe instead of quoting mispriced fees.
 * @dev Native decimals are explicit, so source and destination need not use
 *      the same accounting: the source native's decimals are fixed at
 *      construction (`srcNativeDecimals`) and each destination's are set in
 *      its `DstConfig` (`dstNativeDecimals`). The conversion scales the gas
 *      cost by `10^srcDecimals / 10^dstDecimals` and the USD floor by
 *      `10^srcDecimals` (both 1..36). When both natives are 18-decimal — every
 *      chain supported today (Flare, Ethereum/Sepolia, Base) — the factor is 1
 *      and the math reduces to the plain USD-ratio conversion.
 * @dev Ratio-coherence invariant: the quote uses `dstUsd / srcUsd`, which is
 *      only coherent when both USD legs describe close to the same market
 *      moment. Two FTSO **core (block-latency) feeds** are: FTSOv2 maintains
 *      them on one low-latency cadence — a ~90s anchor voting round with
 *      per-block FastUpdater deltas on top — so reading both in a single quote
 *      yields values at most block-latency (seconds) apart, bounding the ratio
 *      skew. So a production destination should price BOTH the source and
 *      destination native USD from core feeds. When either leg is
 *      updater-pushed, the two legs can briefly reflect different moments (one
 *      updated, the other not yet), skewing the ratio within a market move
 *      until both catch up. Each push carries an observation timestamp and is
 *      individually fresh/monotonic, but cross-leg coherence is not enforced
 *      on-chain; a pushed-USD destination accepts this bounded skew and should
 *      keep a tight push cadence and narrow bounds.
 */
contract FdcDVNFeeLib is IIFdcDVNFeeLib, Ownable2Step {
    using EnumerableSet for EnumerableSet.AddressSet;

    // Updater-pushed prices for one destination; USD prices are 1e18-scaled.
    // Timestamps are the updater's OBSERVATION times (validated at push), not
    // transaction inclusion times, so freshness survives mempool delays.
    struct DstPrices {
        uint128 gasPriceWei;
        uint64 gasPriceObservedAt;
        uint128 nativeUsd;
        uint64 nativeUsdObservedAt;
    }

    uint256 public constant BPS_DENOMINATOR = 10000;

    // Upper bound on native-token decimals, so 10**decimals stays bounded and
    // typo'd config values are rejected. Covers every realistic native.
    uint8 public constant MAX_NATIVE_DECIMALS = 36;

    // Decimals of this (source) chain's native token, fixed at construction.
    uint8 public immutable srcNativeDecimals;

    mapping(uint32 dstEid => DstConfig) public dstConfigs;
    mapping(uint32 dstEid => DstPrices) public dstPrices;
    EnumerableSet.AddressSet private updaters;

    bytes21 public srcNativeFeedId;
    uint128 public srcNativeUsd;
    uint64 public srcNativeUsdObservedAt;

    // Optional sanity bounds on updater-pushed values (defence in depth against
    // a compromised or buggy updater key). Enforced at push time and rechecked
    // at quote time; FTSO-read prices are not bounded. See `Bounds` for the
    // zero-disables-a-side semantics.
    mapping(uint32 dstEid => Bounds) public gasPriceBounds;
    mapping(uint32 dstEid => Bounds) public dstNativeUsdBounds;
    Bounds public srcNativeUsdBounds;

    modifier onlyUpdater() {
        require(updaters.contains(msg.sender), OnlyUpdater());
        _;
    }

    constructor(
        address _initialOwner,
        uint8 _srcNativeDecimals
    )
        Ownable(_initialOwner)
    {
        require(_srcNativeDecimals >= 1 && _srcNativeDecimals <= MAX_NATIVE_DECIMALS, InvalidDecimals());
        srcNativeDecimals = _srcNativeDecimals;
    }

    /// @inheritdoc IIFdcDVNFeeLib
    function setDstConfig(
        uint32 _dstEid,
        DstConfig calldata _config
    )
        external
        onlyOwner
    {
        // The multiplier is a margin, so it must be at least 1x (10000 bps);
        // anything below that would quote a job under its modelled cost.
        require(
            _dstEid != 0 &&
            _config.gasUnits != 0 &&
            _config.multiplierBps >= BPS_DENOMINATOR &&
            _config.maxPriceAge != 0,
            InvalidConfig()
        );
        // Nonzero so an unset (zero) field is caught rather than silently
        // meaning "0 decimals".
        require(
            _config.dstNativeDecimals >= 1 && _config.dstNativeDecimals <= MAX_NATIVE_DECIMALS,
            InvalidDecimals()
        );
        dstConfigs[_dstEid] = _config;
        emit DstConfigSet(_dstEid, _config);
    }

    /// @inheritdoc IIFdcDVNFeeLib
    function removeDstConfig(
        uint32 _dstEid
    )
        external
        onlyOwner
    {
        require(dstConfigs[_dstEid].gasUnits != 0, UnknownDestination(_dstEid));
        delete dstConfigs[_dstEid];
        // Clear the price values but keep the observation high-water marks and
        // sanity bounds (see `removeDstConfig` in the interface for why). Zeroed
        // values keep quotes reverting until fresh pushes arrive.
        DstPrices storage prices = dstPrices[_dstEid];
        prices.gasPriceWei = 0;
        prices.nativeUsd = 0;
        emit DstConfigRemoved(_dstEid);
    }

    /// @inheritdoc IIFdcDVNFeeLib
    function addUpdaters(
        address[] calldata _updaters
    )
        external
        onlyOwner
    {
        for (uint256 i = 0; i < _updaters.length; i++) {
            require(_updaters[i] != address(0), ZeroAddress());
            require(updaters.add(_updaters[i]), UpdaterAlreadyAdded(_updaters[i]));
            emit UpdaterAdded(_updaters[i]);
        }
    }

    /// @inheritdoc IIFdcDVNFeeLib
    function removeUpdaters(
        address[] calldata _updaters
    )
        external
        onlyOwner
    {
        for (uint256 i = 0; i < _updaters.length; i++) {
            require(updaters.remove(_updaters[i]), NotUpdater(_updaters[i]));
            emit UpdaterRemoved(_updaters[i]);
        }
    }

    /// @inheritdoc IIFdcDVNFeeLib
    function setSrcNativeFeedId(
        bytes21 _feedId
    )
        external
        onlyOwner
    {
        srcNativeFeedId = _feedId;
        emit SrcNativeFeedIdSet(_feedId);
    }

    /// @inheritdoc IIFdcDVNFeeLib
    function setGasPriceBounds(
        uint32 _dstEid,
        uint128 _min,
        uint128 _max
    )
        external
        onlyOwner
    {
        require(_max == 0 || _min <= _max, InvalidBounds());
        gasPriceBounds[_dstEid] = Bounds(_min, _max);
        emit GasPriceBoundsSet(_dstEid, _min, _max);
    }

    /// @inheritdoc IIFdcDVNFeeLib
    function setDstNativeUsdBounds(
        uint32 _dstEid,
        uint128 _min,
        uint128 _max
    )
        external
        onlyOwner
    {
        require(_max == 0 || _min <= _max, InvalidBounds());
        dstNativeUsdBounds[_dstEid] = Bounds(_min, _max);
        emit DstNativeUsdBoundsSet(_dstEid, _min, _max);
    }

    /// @inheritdoc IIFdcDVNFeeLib
    function setSrcNativeUsdBounds(
        uint128 _min,
        uint128 _max
    )
        external
        onlyOwner
    {
        require(_max == 0 || _min <= _max, InvalidBounds());
        srcNativeUsdBounds = Bounds(_min, _max);
        emit SrcNativeUsdBoundsSet(_min, _max);
    }

    /// @inheritdoc IFdcDVNFeeLib
    function setGasPrice(
        uint32 _dstEid,
        uint128 _gasPriceWei,
        uint64 _observedAt
    )
        external
        onlyUpdater
    {
        DstConfig storage config = dstConfigs[_dstEid];
        require(config.gasUnits != 0, UnknownDestination(_dstEid));
        require(_gasPriceWei != 0, InvalidPrice());
        _checkBounds(_gasPriceWei, gasPriceBounds[_dstEid]);
        DstPrices storage prices = dstPrices[_dstEid];
        _checkObservation(_observedAt, prices.gasPriceObservedAt, config.maxPriceAge);
        prices.gasPriceWei = _gasPriceWei;
        prices.gasPriceObservedAt = _observedAt;
        emit GasPriceSet(_dstEid, _gasPriceWei, _observedAt);
    }

    /// @inheritdoc IFdcDVNFeeLib
    function setDstNativeUsd(
        uint32 _dstEid,
        uint128 _usd,
        uint64 _observedAt
    )
        external
        onlyUpdater
    {
        DstConfig storage config = dstConfigs[_dstEid];
        require(config.gasUnits != 0, UnknownDestination(_dstEid));
        require(_usd != 0, InvalidPrice());
        _checkBounds(_usd, dstNativeUsdBounds[_dstEid]);
        DstPrices storage prices = dstPrices[_dstEid];
        _checkObservation(_observedAt, prices.nativeUsdObservedAt, config.maxPriceAge);
        prices.nativeUsd = _usd;
        prices.nativeUsdObservedAt = _observedAt;
        emit DstNativeUsdSet(_dstEid, _usd, _observedAt);
    }

    /// @inheritdoc IFdcDVNFeeLib
    function setSrcNativeUsd(
        uint128 _usd,
        uint64 _observedAt
    )
        external
        onlyUpdater
    {
        require(_usd != 0, InvalidPrice());
        _checkBounds(_usd, srcNativeUsdBounds);
        // No stale-at-push bound: the source price is global while maxPriceAge
        // is per destination, so staleness binds at quote time instead.
        _checkObservation(_observedAt, srcNativeUsdObservedAt, type(uint32).max);
        srcNativeUsd = _usd;
        srcNativeUsdObservedAt = _observedAt;
        emit SrcNativeUsdSet(_usd, _observedAt);
    }

    /// @inheritdoc IFdcDVNFeeLib
    function getFee(
        uint32 _dstEid,
        uint64 /* _confirmations */,
        address /* _sender */,
        bytes calldata /* _options */
    )
        external view
        returns (uint256 _fee)
    {
        DstConfig memory config = dstConfigs[_dstEid];
        require(config.gasUnits != 0, UnknownDestination(_dstEid));

        DstPrices memory prices = dstPrices[_dstEid];
        require(
            prices.gasPriceWei != 0 && _isFresh(prices.gasPriceObservedAt, config.maxPriceAge),
            StaleGasPrice(_dstEid)
        );

        // Re-check pushed values against the CURRENT bounds, so tightening them
        // (e.g. incident recovery) rejects a stored out-of-range value at once
        // rather than waiting for staleness. FTSO-read prices are never bounded,
        // so the USD rechecks live in their pushed branch.
        _checkBounds(prices.gasPriceWei, gasPriceBounds[_dstEid]);

        uint256 srcUsd = _srcUsdPrice(config.maxPriceAge);
        uint256 dstUsd = _dstUsdPrice(_dstEid, config, prices);

        // Round every division up so the quoted fee never dips below the
        // modelled cost through repeated flooring. Source and destination
        // native tokens may use different decimals, so scale by
        // 10^srcDecimals / 10^dstDecimals; when both are 18 the factor is 1
        // and this reduces to the plain USD-ratio conversion.
        uint256 srcScale = 10 ** srcNativeDecimals;
        uint256 dstScale = 10 ** config.dstNativeDecimals;
        uint256 costDstWei = uint256(config.gasUnits) * prices.gasPriceWei + config.relayFeeWei;
        uint256 costSrcWei = Math.mulDiv(costDstWei, dstUsd, srcUsd, Math.Rounding.Ceil);
        costSrcWei = Math.mulDiv(costSrcWei, srcScale, dstScale, Math.Rounding.Ceil);
        _fee = Math.mulDiv(costSrcWei, config.multiplierBps, BPS_DENOMINATOR, Math.Rounding.Ceil);

        uint256 floorSrcWei = Math.mulDiv(config.floorUsd, srcScale, srcUsd, Math.Rounding.Ceil);
        if (_fee < floorSrcWei) {
            _fee = floorSrcWei;
        }
    }

    /// @inheritdoc IFdcDVNFeeLib
    function isUpdater(
        address _updater
    )
        external view
        returns (bool)
    {
        return updaters.contains(_updater);
    }

    /// @inheritdoc IFdcDVNFeeLib
    function getUpdaters()
        external view
        returns (address[] memory)
    {
        return updaters.values();
    }

    /**
     * @notice Disabled: ownership can never be renounced.
     * @dev Governance is a permanent multisig; an orphaned owner would freeze
     *      destination config, updater management, and sanity bounds forever.
     *      Ownership can still be transferred (two-step) to rotate the multisig.
     */
    function renounceOwnership()
        public
        pure
        override
    {
        revert RenounceDisabled();
    }

    function _srcUsdPrice(
        uint32 _maxPriceAge
    )
        internal view
        returns (uint256 _usd)
    {
        uint256 updatedAt;
        if (srcNativeFeedId != bytes21(0)) {
            (_usd, updatedAt) = _ftsoPrice(srcNativeFeedId);
        } else {
            (_usd, updatedAt) = (srcNativeUsd, srcNativeUsdObservedAt);
            _checkBounds(srcNativeUsd, srcNativeUsdBounds);
        }
        require(_usd != 0 && _isFresh(updatedAt, _maxPriceAge), StaleSrcUsdPrice());
    }

    function _dstUsdPrice(
        uint32 _dstEid,
        DstConfig memory _config,
        DstPrices memory _prices
    )
        internal view
        returns (uint256 _usd)
    {
        uint256 updatedAt;
        if (_config.dstNativeFeedId != bytes21(0)) {
            (_usd, updatedAt) = _ftsoPrice(_config.dstNativeFeedId);
        } else {
            (_usd, updatedAt) = (_prices.nativeUsd, _prices.nativeUsdObservedAt);
            _checkBounds(_prices.nativeUsd, dstNativeUsdBounds[_dstEid]);
        }
        require(_usd != 0 && _isFresh(updatedAt, _config.maxPriceAge), StaleDstUsdPrice(_dstEid));
    }

    function _ftsoPrice(
        bytes21 _feedId
    )
        internal view
        returns (uint256 _value, uint256 _timestamp)
    {
        // Resolved through the ContractRegistry and read through IFtsoV2, a
        // view projection of the production payable interface (see IFtsoV2
        // for why that is sound for zero-fee feeds).
        IFtsoV2 ftsoV2 = IFtsoV2(ContractRegistry.getContractAddressByHash(keccak256(abi.encode("FtsoV2"))));
        (uint256 feedValue, uint64 feedTimestamp) = ftsoV2.getFeedByIdInWei(_feedId);
        return (feedValue, feedTimestamp);
    }

    function _isFresh(
        uint256 _updatedAt,
        uint32 _maxPriceAge
    )
        internal view
        returns (bool)
    {
        return _updatedAt <= block.timestamp && block.timestamp - _updatedAt <= _maxPriceAge;
    }

    // Validates a push's observation timestamp: not in the future, not
    // already older than _maxAge, and strictly newer than the stored
    // observation (a delayed or reordered older observation can never
    // overwrite a newer one).
    function _checkObservation(
        uint64 _observedAt,
        uint64 _storedObservedAt,
        uint32 _maxAge
    )
        internal view
    {
        require(_observedAt <= block.timestamp, FutureObservation());
        require(block.timestamp - _observedAt <= _maxAge, StaleObservation());
        require(_observedAt > _storedObservedAt, NonMonotonicObservation());
    }

    function _checkBounds(
        uint128 _value,
        Bounds memory _bounds
    )
        internal pure
    {
        require(
            (_bounds.max == 0 || _value <= _bounds.max) && _value >= _bounds.min,
            PriceOutOfBounds()
        );
    }
}
