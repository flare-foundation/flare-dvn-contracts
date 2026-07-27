// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {ContractRegistry} from "flare-periphery/src/flare/ContractRegistry.sol";
import {ILayerZeroPriceFeed} from
    "@layerzerolabs/lz-evm-messagelib-v2/contracts/interfaces/ILayerZeroPriceFeed.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {OwnableWithTimelock} from "../../utils/implementation/OwnableWithTimelock.sol";
import {IFdcDVNFeeLib} from "../../userInterfaces/IFdcDVNFeeLib.sol";
import {IIFdcDVNFeeLib} from "../interface/IIFdcDVNFeeLib.sol";
import {IFtsoV2PriceStore} from "../../userInterfaces/IFtsoV2PriceStore.sol";

/**
 * @title FdcDVNFeeLib
 * @notice Prices FDC DVN jobs from LayerZero PriceFeed gas estimates plus an
 *         optional fixed USD term converted at the FTSO source-native price.
 *         Detectably missing or invalid inputs revert; `IFdcDVNFeeLib`
 *         documents the formula and failures.
 * @dev UUPS proxy with a stable address; upgrades use its owner-timelock
 *      path (immediate while the duration is zero).
 */
contract FdcDVNFeeLib is IIFdcDVNFeeLib, OwnableWithTimelock, UUPSUpgradeable {
    uint256 public constant BPS_DENOMINATOR = 10000;

    // Caps `10 ** decimals` and rejects mistyped values; covers realistic
    // native tokens.
    uint8 public constant MAX_NATIVE_DECIMALS = 36;

    // `commitVerification(bytes,bytes32)` calldata is 196 bytes (selector +
    // offset + length + 81-byte header padded to 3 words + payload hash);
    // rounded to 200. Destination-independent.
    uint256 public constant COMMIT_CALL_DATA_SIZE = 200;

    // `commitVerification` gas, including the 21k tx overhead and excluding
    // calldata. Measured against the pinned contracts: ~84k at 1 ULN DVN,
    // ~117k at 5, +~8.3k each (test/CommitVerificationGas.t.sol); 150k covers
    // ~8. The fee interface cannot see an OApp's receive-ULN config, so the
    // worker must refuse larger routes (AGENTS.md) — or this constant be
    // re-measured and raised first. Route `gasUnits` absorbs any same-chain
    // metering anomaly.
    uint256 public constant COMMIT_GAS_UNITS = 150_000;

    // Sequential proxy storage (initialized, not immutable). Append-only:
    // never reorder/remove; add new state only at the end. Ownership,
    // initialization, and timelock use ERC-7201 namespaces; the
    // implementation pointer uses ERC-1967.

    // Decimals of this (source) chain's native token.
    uint8 public srcNativeDecimals;

    mapping(uint32 dstEid => DstConfig) public dstConfigs;

    // LayerZero PriceFeed on this chain; zero disables quoting (fail closed).
    address public priceFeed;

    // FtsoV2-compatible USD source; zero means ContractRegistry resolution.
    address public ftsoV2Source;

    bytes21 public srcNativeFeedId;
    uint64 public maxSrcUsdAgeSeconds;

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
        _setPriceFeed(_config.priceFeed);
        _setFtsoV2Source(_config.ftsoV2Source);
        _setSrcNativeFeedId(_config.srcNativeFeedId);
        _setMaxSrcUsdAgeSeconds(_config.maxSrcUsdAgeSeconds);
    }

    /// @inheritdoc IIFdcDVNFeeLib
    function setDstConfig(
        uint32 _dstEid,
        DstConfig calldata _config
    )
        external
        onlyOwner
    {
        require(
            _dstEid != 0 &&
            _config.gasUnits != 0 &&
            _config.callDataSize != 0 &&
            _config.gasPremiumBps >= BPS_DENOMINATOR,
            InvalidConfig()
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
        emit DstConfigRemoved(_dstEid);
    }

    /// @inheritdoc IIFdcDVNFeeLib
    function setPriceFeed(
        address _priceFeed
    )
        external
        onlyOwner
    {
        _setPriceFeed(_priceFeed);
    }

    /// @inheritdoc IIFdcDVNFeeLib
    function setFtsoV2Source(
        address _source
    )
        external
        onlyOwner
    {
        _setFtsoV2Source(_source);
    }

    /// @inheritdoc IIFdcDVNFeeLib
    function setSrcNativeFeedId(
        bytes21 _feedId
    )
        external
        onlyOwner
    {
        _setSrcNativeFeedId(_feedId);
    }

    /// @inheritdoc IIFdcDVNFeeLib
    function setMaxSrcUsdAgeSeconds(
        uint64 _maxAgeSeconds
    )
        external
        onlyOwner
    {
        _setMaxSrcUsdAgeSeconds(_maxAgeSeconds);
    }

    /// @inheritdoc IFdcDVNFeeLib
    function getFee(
        uint32 _dstEid,
        uint64 /* _confirmations */,
        address /* _sender */,
        bytes calldata _options
    )
        external view
        returns (uint256 _fee)
    {
        // Options are routed per DVN index, so a non-empty value was addressed
        // to this DVN. Reject it as LayerZero's reference fee lib does (it
        // supports no option type either) rather than charge for an
        // instruction that would be discarded.
        require(_options.length == 0, UnsupportedOptions());

        DstConfig memory config = dstConfigs[_dstEid];
        require(config.gasUnits != 0, UnknownDestination(_dstEid));
        address feed = priceFeed;
        require(feed != address(0), PriceFeedNotSet());

        // Price each transaction separately because L2 fee models charge
        // per-transaction overhead.
        (uint256 verifyFee, uint128 priceRatio, uint128 ratioDenominator, ) =
            ILayerZeroPriceFeed(feed).estimateFeeByEid(_dstEid, config.callDataSize, config.gasUnits);
        (uint256 commitFee, , , ) =
            ILayerZeroPriceFeed(feed).estimateFeeByEid(_dstEid, COMMIT_CALL_DATA_SIZE, COMMIT_GAS_UNITS);
        // An unconfigured PriceFeed entry returns zero instead of reverting;
        // a nonzero fixed term must not mask that, so fail closed here.
        require(
            verifyFee != 0 && commitFee != 0 && priceRatio != 0 && ratioDenominator != 0,
            InvalidGasQuote(_dstEid)
        );

        // Round both divisions up to avoid quoting below modelled cost.
        _fee = Math.mulDiv(verifyFee + commitFee, config.gasPremiumBps, BPS_DENOMINATOR, Math.Rounding.Ceil);
        if (config.fixedUsd != 0) {
            uint256 srcUsd = _srcUsdPrice();
            _fee += Math.mulDiv(config.fixedUsd, 10 ** srcNativeDecimals, srcUsd, Math.Rounding.Ceil);
        }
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

    function _setFtsoV2Source(
        address _source
    )
        internal
    {
        ftsoV2Source = _source;
        emit FtsoV2SourceSet(_source);
    }

    function _setSrcNativeFeedId(
        bytes21 _feedId
    )
        internal
    {
        require(_feedId != bytes21(0), InvalidFeedId());
        srcNativeFeedId = _feedId;
        emit SrcNativeFeedIdSet(_feedId);
    }

    function _setMaxSrcUsdAgeSeconds(
        uint64 _maxAgeSeconds
    )
        internal
    {
        require(_maxAgeSeconds != 0, InvalidAge());
        maxSrcUsdAgeSeconds = _maxAgeSeconds;
        emit MaxSrcUsdAgeSecondsSet(_maxAgeSeconds);
    }

    function _srcUsdPrice()
        internal view
        returns (uint256 _usd)
    {
        address source = ftsoV2Source;
        IFtsoV2PriceStore ftsoV2 = source != address(0)
            ? IFtsoV2PriceStore(source)
            // Registry-resolved FtsoV2, read via the view declaration in
            // IFtsoV2PriceStore (see there for the STATICCALL soundness of
            // the payable production signature).
            : IFtsoV2PriceStore(ContractRegistry.getContractAddressByHash(keccak256(abi.encode("FtsoV2"))));
        (uint256 value, uint64 timestamp) = ftsoV2.getFeedByIdInWei(srcNativeFeedId);
        require(
            value != 0 &&
            timestamp <= block.timestamp &&
            block.timestamp - timestamp <= maxSrcUsdAgeSeconds,
            StaleSrcUsdPrice()
        );
        return value;
    }
}
