// SPDX-License-Identifier: MIT
pragma solidity >=0.8.4 <0.9;

/**
 * @title IFdcDVNFeeLib
 * @notice Pricing hook for the Flare FDC DVN. The DVN delegates `getFee` and
 *         `assignJob` quotes to an owner-set implementation of this interface,
 *         so the pricing model can evolve without redeploying the DVN.
 *
 * The reference implementation (`FdcDVNFeeLib`) quotes
 * `max(gasUnits * dstGasPrice * dstUsd / srcUsd * multiplier, floorUsd / srcUsd)`
 * per destination. Native USD prices come either live from FTSO (when a feed
 * id is configured; Flare chains) or from updater-pushed values (chains
 * without FTSO). Destination gas prices are always updater-pushed. Quotes
 * revert on stale inputs or unconfigured destinations, so a dead updater
 * fails safe instead of quoting mispriced fees.
 */
interface IFdcDVNFeeLib {

    /**
     * @notice Pricing parameters for one destination chain.
     * @param floorUsd Minimum fee in USD, 1e18-scaled (dust protection and
     *        fixed-cost coverage; converted to source native at quote time).
     * @param gasUnits Destination gas of one verification
     *        (`verifyPacket` + `commitVerification`).
     * @param multiplierBps Margin multiplier in basis points (15000 = 1.5x);
     *        must be >= 10000 (1x), i.e. a margin, never a discount.
     * @param maxPriceAge Maximum age of price inputs in seconds; older
     *        prices make quotes revert.
     * @param dstNativeDecimals Decimal places of the destination native token
     *        (e.g. 18); used to scale the gas cost to source-native units, so
     *        source and destination need not share the same decimals. Must be
     *        1..36.
     * @param dstNativeFeedId FTSO feed id of the destination native token;
     *        zero means the price is updater-pushed instead.
     */
    struct DstConfig {
        uint128 floorUsd;
        uint64 gasUnits;
        uint16 multiplierBps;
        uint32 maxPriceAge;
        uint8 dstNativeDecimals;
        bytes21 dstNativeFeedId;
    }

    /**
     * @notice Optional sanity bounds on an updater-pushed value. A pushed
     *         value must satisfy `min <= value` and, when `max != 0`,
     *         `value <= max`; a zero `max` disables the upper bound and a zero
     *         `min` the lower, so an unset (0, 0) band imposes no constraint.
     * @param min Lower bound, inclusive (zero disables).
     * @param max Upper bound, inclusive (zero disables).
     */
    struct Bounds {
        uint128 min;
        uint128 max;
    }

    /**
     * @notice Emitted when a destination's pricing config is set or updated.
     * @param dstEid LayerZero endpoint id of the destination chain.
     * @param config The new configuration.
     */
    event DstConfigSet(
        uint32 indexed dstEid,
        DstConfig config
    );

    /**
     * @notice Emitted when a destination's pricing config is removed; quotes
     *         for it revert afterwards.
     * @param dstEid LayerZero endpoint id of the destination chain.
     */
    event DstConfigRemoved(
        uint32 indexed dstEid
    );

    /**
     * @notice Emitted when an updater is allowed to push prices.
     * @param updater The updater address.
     */
    event UpdaterAdded(
        address indexed updater
    );

    /**
     * @notice Emitted when an updater is disallowed from pushing prices.
     * @param updater The updater address.
     */
    event UpdaterRemoved(
        address indexed updater
    );

    /**
     * @notice Emitted when the source native FTSO feed id is set or cleared.
     * @param feedId The feed id; zero switches to updater-pushed pricing.
     */
    event SrcNativeFeedIdSet(
        bytes21 feedId
    );

    /**
     * @notice Emitted when a destination gas price is pushed.
     * @param dstEid LayerZero endpoint id of the destination chain.
     * @param gasPriceWei Gas price in destination-chain wei.
     * @param observedAt When the updater observed the value (unix seconds).
     */
    event GasPriceSet(
        uint32 indexed dstEid,
        uint128 gasPriceWei,
        uint64 observedAt
    );

    /**
     * @notice Emitted when a destination native USD price is pushed.
     * @param dstEid LayerZero endpoint id of the destination chain.
     * @param usd USD price of one destination native token, 1e18-scaled.
     * @param observedAt When the updater observed the value (unix seconds).
     */
    event DstNativeUsdSet(
        uint32 indexed dstEid,
        uint128 usd,
        uint64 observedAt
    );

    /**
     * @notice Emitted when the source native USD price is pushed.
     * @param usd USD price of one source native token, 1e18-scaled.
     * @param observedAt When the updater observed the value (unix seconds).
     */
    event SrcNativeUsdSet(
        uint128 usd,
        uint64 observedAt
    );

    /**
     * @notice Emitted when the sanity bounds on a destination's pushed gas
     *         price are set.
     * @param dstEid LayerZero endpoint id of the destination chain.
     * @param min Lower bound, inclusive (zero disables).
     * @param max Upper bound, inclusive (zero disables).
     */
    event GasPriceBoundsSet(
        uint32 indexed dstEid,
        uint128 min,
        uint128 max
    );

    /**
     * @notice Emitted when the sanity bounds on a destination's pushed native
     *         USD price are set.
     * @param dstEid LayerZero endpoint id of the destination chain.
     * @param min Lower bound, inclusive (zero disables).
     * @param max Upper bound, inclusive (zero disables).
     */
    event DstNativeUsdBoundsSet(
        uint32 indexed dstEid,
        uint128 min,
        uint128 max
    );

    /**
     * @notice Emitted when the sanity bounds on the pushed source native USD
     *         price are set.
     * @param min Lower bound, inclusive (zero disables).
     * @param max Upper bound, inclusive (zero disables).
     */
    event SrcNativeUsdBoundsSet(
        uint128 min,
        uint128 max
    );

    /**
     * @notice Reverts when quoting a destination with no pricing config.
     * @param dstEid The destination endpoint id.
     */
    error UnknownDestination(
        uint32 dstEid
    );

    /**
     * @notice Reverts when the destination gas price is unset or older than
     *         `maxPriceAge`.
     * @param dstEid The destination endpoint id.
     */
    error StaleGasPrice(
        uint32 dstEid
    );

    /**
     * @notice Reverts when the source native USD price is unset or older than
     *         `maxPriceAge`.
     */
    error StaleSrcUsdPrice();

    /**
     * @notice Reverts when the destination native USD price is unset or older
     *         than `maxPriceAge`.
     * @param dstEid The destination endpoint id.
     */
    error StaleDstUsdPrice(
        uint32 dstEid
    );

    /**
     * @notice Reverts when a pushed price is zero.
     */
    error InvalidPrice();

    /**
     * @notice Reverts when a pushed price falls outside its configured sanity
     *         bounds.
     */
    error PriceOutOfBounds();

    /**
     * @notice Reverts when bounds are set with a nonzero `max` below `min`.
     */
    error InvalidBounds();

    /**
     * @notice Reverts when a destination config has a zero eid, gas units, or
     *         max price age, or a multiplier below 10000 (1x).
     */
    error InvalidConfig();

    /**
     * @notice Reverts when a native-decimals value is outside the supported
     *         range (1..36) — for the source native at construction or a
     *         destination native in `setDstConfig`.
     */
    error InvalidDecimals();

    /**
     * @notice Reverts when the caller is not an allowed updater.
     */
    error OnlyUpdater();

    /**
     * @notice Reverts when adding an updater that is already allowed.
     * @param updater The updater address.
     */
    error UpdaterAlreadyAdded(
        address updater
    );

    /**
     * @notice Reverts when removing an updater that is not allowed.
     * @param updater The updater address.
     */
    error NotUpdater(
        address updater
    );

    /**
     * @notice Reverts when a required address argument is the zero address.
     */
    error ZeroAddress();

    /**
     * @notice Reverts on any `renounceOwnership` call; ownership is permanent.
     */
    error RenounceDisabled();

    /**
     * @notice Reverts when a push's `observedAt` lies in the future.
     */
    error FutureObservation();

    /**
     * @notice Reverts when a push's `observedAt` is already older than the
     *         destination's `maxPriceAge` at inclusion time.
     */
    error StaleObservation();

    /**
     * @notice Reverts when a push's `observedAt` is not strictly newer than
     *         the stored observation, so a delayed or reordered older
     *         observation can never overwrite a newer one.
     */
    error NonMonotonicObservation();

    /**
     * @notice Sets (or updates) the pricing config for a destination chain.
     *         `dstNativeDecimals` must be 1..36.
     * @param _dstEid LayerZero endpoint id of the destination chain.
     * @param _config The configuration. `multiplierBps` must be >= 10000 (1x).
     */
    function setDstConfig(
        uint32 _dstEid,
        DstConfig calldata _config
    )
        external;

    /**
     * @notice Removes a destination's pricing config and clears its pushed
     *         price values; quotes for it revert afterwards.
     * @param _dstEid LayerZero endpoint id of the destination chain.
     * @dev Deliberately retains, across removal, both the destination's sanity
     *      bounds (`gasPriceBounds`/`dstNativeUsdBounds`) and its price
     *      observation high-water marks. Bounds retention means a re-added EID
     *      is constrained by the old bands until reset. Watermark retention
     *      means a delayed older observation in flight during the removal is
     *      still rejected as non-monotonic after re-add, preserving the
     *      "an older observation can never overwrite a newer one" guarantee.
     *      Reset the bounds explicitly if new bands are wanted.
     */
    function removeDstConfig(
        uint32 _dstEid
    )
        external;

    /**
     * @notice Allows one or more updaters to push prices.
     * @param _updaters The updater addresses (the off-chain price bots).
     */
    function addUpdaters(
        address[] calldata _updaters
    )
        external;

    /**
     * @notice Disallows one or more updaters from pushing prices.
     * @param _updaters The updater addresses.
     */
    function removeUpdaters(
        address[] calldata _updaters
    )
        external;

    /**
     * @notice Sets the FTSO feed id for the source native token; zero clears
     *         it and switches to updater-pushed pricing.
     * @param _feedId The FTSO feed id (e.g. FLR/USD).
     */
    function setSrcNativeFeedId(
        bytes21 _feedId
    )
        external;

    /**
     * @notice Pushes a destination gas price.
     * @param _dstEid LayerZero endpoint id of the destination chain.
     * @param _gasPriceWei Gas price in destination-chain wei.
     * @param _observedAt When the updater observed the value (unix seconds).
     *        Must not be in the future, not already older than the
     *        destination's `maxPriceAge`, and strictly newer than the stored
     *        observation. Quote freshness is measured from this timestamp,
     *        not from transaction inclusion.
     */
    function setGasPrice(
        uint32 _dstEid,
        uint128 _gasPriceWei,
        uint64 _observedAt
    )
        external;

    /**
     * @notice Pushes a destination native USD price (used when the
     *         destination has no FTSO feed id configured).
     * @param _dstEid LayerZero endpoint id of the destination chain.
     * @param _usd USD price of one destination native token, 1e18-scaled.
     * @param _observedAt When the updater observed the value (unix seconds);
     *        same rules as `setGasPrice`.
     */
    function setDstNativeUsd(
        uint32 _dstEid,
        uint128 _usd,
        uint64 _observedAt
    )
        external;

    /**
     * @notice Pushes the source native USD price (used when no source FTSO
     *         feed id is configured).
     * @param _usd USD price of one source native token, 1e18-scaled.
     * @param _observedAt When the updater observed the value (unix seconds).
     *        Must not be in the future and must be strictly newer than the
     *        stored observation. No staleness check at push time — the source
     *        price is global while `maxPriceAge` is per destination, so
     *        staleness binds at quote time against the quoted destination's
     *        `maxPriceAge`.
     */
    function setSrcNativeUsd(
        uint128 _usd,
        uint64 _observedAt
    )
        external;

    /**
     * @notice Sets the sanity bounds on a destination's pushed gas price.
     * @param _dstEid LayerZero endpoint id of the destination chain.
     * @param _min Lower bound, inclusive (zero disables).
     * @param _max Upper bound, inclusive (zero disables).
     */
    function setGasPriceBounds(
        uint32 _dstEid,
        uint128 _min,
        uint128 _max
    )
        external;

    /**
     * @notice Sets the sanity bounds on a destination's pushed native USD
     *         price.
     * @param _dstEid LayerZero endpoint id of the destination chain.
     * @param _min Lower bound, inclusive (zero disables).
     * @param _max Upper bound, inclusive (zero disables).
     */
    function setDstNativeUsdBounds(
        uint32 _dstEid,
        uint128 _min,
        uint128 _max
    )
        external;

    /**
     * @notice Sets the sanity bounds on the pushed source native USD price.
     * @param _min Lower bound, inclusive (zero disables).
     * @param _max Upper bound, inclusive (zero disables).
     */
    function setSrcNativeUsdBounds(
        uint128 _min,
        uint128 _max
    )
        external;

    /**
     * @notice Quotes the DVN fee for verifying a packet.
     * @param _dstEid LayerZero endpoint id of the destination chain.
     * @param _confirmations Source-chain confirmations requested for the job
     *        (unused by the current pricing model).
     * @param _sender The source OApp requesting the job (unused).
     * @param _options DVN options (unused).
     * @return _fee Fee in source-chain native wei.
     */
    function getFee(
        uint32 _dstEid,
        uint64 _confirmations,
        address _sender,
        bytes calldata _options
    )
        external view
        returns (uint256 _fee);

    /**
     * @notice Returns the pricing config for a destination chain.
     * @param _dstEid LayerZero endpoint id of the destination chain.
     */
    function dstConfigs(
        uint32 _dstEid
    )
        external view
        returns (
            uint128 floorUsd,
            uint64 gasUnits,
            uint16 multiplierBps,
            uint32 maxPriceAge,
            uint8 dstNativeDecimals,
            bytes21 dstNativeFeedId
        );

    /**
     * @notice Returns the pushed prices for a destination chain; the
     *         timestamps are the updater's observation times, which quote
     *         freshness is measured from.
     * @param _dstEid LayerZero endpoint id of the destination chain.
     */
    function dstPrices(
        uint32 _dstEid
    )
        external view
        returns (
            uint128 gasPriceWei,
            uint64 gasPriceObservedAt,
            uint128 nativeUsd,
            uint64 nativeUsdObservedAt
        );

    /**
     * @notice Returns whether an address may push prices.
     * @param _updater The updater address.
     */
    function isUpdater(
        address _updater
    )
        external view
        returns (bool);

    /**
     * @notice Returns all updaters currently allowed to push prices.
     * @dev Order is not stable across removals (swap-and-pop).
     * @return The allowlisted updater addresses.
     */
    function getUpdaters() external view returns (address[] memory);

    /**
     * @notice Returns the sanity bounds on a destination's pushed gas price.
     * @param _dstEid LayerZero endpoint id of the destination chain.
     */
    function gasPriceBounds(
        uint32 _dstEid
    )
        external view
        returns (
            uint128 min,
            uint128 max
        );

    /**
     * @notice Returns the sanity bounds on a destination's pushed native USD
     *         price.
     * @param _dstEid LayerZero endpoint id of the destination chain.
     */
    function dstNativeUsdBounds(
        uint32 _dstEid
    )
        external view
        returns (
            uint128 min,
            uint128 max
        );

    /**
     * @notice Returns the sanity bounds on the pushed source native USD price.
     */
    function srcNativeUsdBounds()
        external view
        returns (
            uint128 min,
            uint128 max
        );

    /**
     * @notice Decimal places of the source (this chain's) native token, fixed
     *         at construction and used to scale quotes into source-native
     *         units.
     */
    function srcNativeDecimals() external view returns (uint8);

    /**
     * @notice The FTSO feed id of the source native token (zero when pushed).
     */
    function srcNativeFeedId() external view returns (bytes21);

    /**
     * @notice The pushed USD price of the source native token, 1e18-scaled.
     */
    function srcNativeUsd() external view returns (uint128);

    /**
     * @notice When the stored source native USD price was observed by the
     *         updater (quote freshness is measured from this timestamp).
     */
    function srcNativeUsdObservedAt() external view returns (uint64);
}
