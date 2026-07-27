// SPDX-License-Identifier: MIT
pragma solidity >=0.8.4 <0.9;

/**
 * @title IFdcDVNFeeLib
 * @notice Quotes one FDC DVN job in source-native wei as
 * `(verifyFee + commitFee) * gasPremiumBps / 10000
 *  + fixedUsd * 10^srcNativeDecimals / srcUsd`.
 * Gas fees are LayerZero PriceFeed estimates already converted to source
 * native. `srcUsd` comes from the registry FtsoV2 or an owner-configured
 * compatible source (`setFtsoV2Source`, e.g. the `FtsoV2PriceStore` on
 * chains without FTSO) and is read only when `fixedUsd` is nonzero.
 * Unconfigured destinations, unset/zero gas inputs, and zero, stale, or
 * future-dated USD prices revert; a stale-but-nonzero PriceFeed entry is
 * not detectable on-chain.
 */
interface IFdcDVNFeeLib {

    /**
     * @notice Pricing parameters for one destination chain.
     * @param fixedUsd Fixed fee component in USD, 1e18-scaled; covers the
     *        destination Relay protocol fee, operational overhead, and base
     *        margin. Converted to source native at quote time. Zero allowed.
     * @param gasUnits Destination execution gas of one `verifyPacket`
     *        transaction, including the 21,000 transaction overhead and
     *        excluding calldata gas (the PriceFeed prices calldata separately
     *        from `callDataSize`). The paired `commitVerification` is priced
     *        from the constants `COMMIT_GAS_UNITS`/`COMMIT_CALL_DATA_SIZE`
     *        (see their docs for the supported ULN DVN bound).
     * @param callDataSize Worst-case ABI-encoded `verifyPacket(proof)`
     *        calldata size in bytes (the worker's proof-size ceiling).
     * @param gasPremiumBps Proportional premium on the gas term in basis
     *        points; must be >= 10000 (1x), i.e. a margin, never a discount.
     */
    struct DstConfig {
        uint128 fixedUsd;
        uint64 gasUnits;
        uint32 callDataSize;
        uint16 gasPremiumBps;
    }

    /**
     * @notice Emitted when a destination's pricing config is set or updated.
     * @param dstEid LayerZero endpoint id of the destination chain.
     * @param config The configuration.
     */
    event DstConfigSet(
        uint32 indexed dstEid,
        DstConfig config
    );

    /**
     * @notice Emitted when a destination's pricing config is removed.
     * @param dstEid LayerZero endpoint id of the destination chain.
     */
    event DstConfigRemoved(
        uint32 indexed dstEid
    );

    /**
     * @notice Emitted when the LayerZero PriceFeed address is set or cleared.
     * @param priceFeed The PriceFeed address; zero disables quoting.
     */
    event PriceFeedSet(
        address priceFeed
    );

    /**
     * @notice Emitted when the FTSO source override is set or cleared.
     * @param source The FtsoV2-compatible source; zero switches back to the
     *        Flare ContractRegistry resolution.
     */
    event FtsoV2SourceSet(
        address source
    );

    /**
     * @notice Emitted when the source native FTSO feed id is set.
     * @param feedId The feed id (e.g. FLR/USD).
     */
    event SrcNativeFeedIdSet(
        bytes21 feedId
    );

    /**
     * @notice Emitted when the source USD price staleness tolerance is set.
     * @param maxAge Maximum accepted age of the source USD price in seconds.
     */
    event MaxSrcUsdAgeSecondsSet(
        uint64 maxAge
    );

    /**
     * @notice Reverts when quoting a destination with no pricing config.
     * @param dstEid The unconfigured destination endpoint id.
     */
    error UnknownDestination(
        uint32 dstEid
    );

    /**
     * @notice Reverts when a destination config has a zero eid, gas units,
     *         or calldata size, or a premium below 10000.
     */
    error InvalidConfig();

    /**
     * @notice Reverts when the source native decimals are outside the
     *         supported range (1..36) at initialization.
     */
    error InvalidDecimals();

    /**
     * @notice Reverts when quoting while no LayerZero PriceFeed is configured.
     */
    error PriceFeedNotSet();

    /**
     * @notice Reverts when the LayerZero PriceFeed returns a zero fee, price
     *         ratio, or ratio denominator — an unconfigured or broken
     *         destination entry that must not be quoted as free.
     * @param dstEid The destination endpoint id.
     */
    error InvalidGasQuote(
        uint32 dstEid
    );

    /**
     * @notice Reverts when the source USD price is zero, future-dated, or
     *         older than `maxSrcUsdAgeSeconds`.
     */
    error StaleSrcUsdPrice();

    /**
     * @notice Reverts when setting a zero source USD staleness tolerance.
     */
    error InvalidAge();

    /**
     * @notice Reverts when setting a zero source native feed id.
     */
    error InvalidFeedId();

    /**
     * @notice Reverts when DVN options are attached; no option type is
     *         supported, matching LayerZero's reference DVN fee lib.
     */
    error UnsupportedOptions();

    /**
     * @notice Quotes the DVN fee for verifying a packet.
     * @param _dstEid LayerZero endpoint id of the destination chain.
     * @param _confirmations Source-chain confirmations requested for the job
     *        (unused by the current pricing model).
     * @param _sender The source OApp requesting the job (unused).
     * @param _options DVN options; must be empty. LayerZero routes these per
     *        DVN index, so a non-empty value means the caller addressed an
     *        option to this DVN — rejected rather than silently discarded.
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
            uint128 fixedUsd,
            uint64 gasUnits,
            uint32 callDataSize,
            uint16 gasPremiumBps
        );

    /**
     * @notice The LayerZero PriceFeed the gas term is quoted from (zero
     *         address when unset; quotes revert while unset).
     */
    function priceFeed() external view returns (address);

    /**
     * @notice The FtsoV2-compatible source the USD price is read from, or the
     *         zero address when the Flare ContractRegistry resolution is used.
     */
    function ftsoV2Source() external view returns (address);

    /**
     * @notice FTSO feed id of the source native token (e.g. FLR/USD).
     */
    function srcNativeFeedId() external view returns (bytes21);

    /**
     * @notice Maximum accepted age of the source USD price in seconds; older
     *         prices make quotes revert.
     */
    function maxSrcUsdAgeSeconds() external view returns (uint64);

    /**
     * @notice Decimals of the source chain's native token, fixed at
     *         initialization; used to convert `fixedUsd` to source native wei.
     */
    function srcNativeDecimals() external view returns (uint8);
}
