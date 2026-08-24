// SPDX-License-Identifier: MIT
pragma solidity >=0.8.4 <0.9;

/**
 * @title IFdcDVNFeeLib
 * @notice Quotes one FDC DVN job in source-native wei as
 * `max(verifyFee + rootRelayFee, minFeeWei)
 *  + ceil(fixedUsd * 10^srcNativeDecimals * ratioDenominator
 *         / (1e18 * srcNativeUsd))`.
 * The floor guards the summed gas terms, before the USD term is added; the
 * USD division rounds up (full-precision `Math.mulDiv`, `Rounding.Ceil`).
 * Both gas terms are LayerZero PriceFeed estimates already converted to
 * source native: one for the destination `verifyPacket`, one for relaying an
 * FDC Merkle root to the destination.
 * Every live price input comes from LayerZero's PriceFeed - the rest
 * (`fixedUsd`, `minFeeWei`, the gas and calldata pairs, `srcNativeDecimals`,
 * `fdcHomeEid`) is this contract's own configuration. On the feed, its owner
 * or an approved updater writes the price snapshots and source-native USD
 * value, while the ratio denominator, per-destination fee model and
 * compression settings are owner-only, and the feed itself is upgradeable.
 * The root-relay term is skipped for the one destination equal to
 * `fdcHomeEid`, whose canonical `Relay` already holds the FDC root, so nothing
 * is relayed to it. Every other destination is assumed to need a relay.
 * `srcNativeUsd` is the PriceFeed's own `nativeTokenPriceUSD`, scaled by its
 * `priceRatioDenominator`.
 * Unconfigured destinations, zero gas quotes, and a zero USD price revert.
 * No PriceFeed input carries a timestamp, so staleness is not detectable
 * on-chain.
 */
interface IFdcDVNFeeLib {

    /**
     * @notice Pricing parameters for one destination chain.
     * @param fixedUsd Fixed fee component in USD, 1e18-scaled; covers the FDC
     *        attestation fee, the per-epoch signing-policy relay, and margin.
     *        Not the destination `Relay`'s protocol fee: this DVN is charged
     *        nothing for verification. Converted to source
     *        native at quote time. Must be nonzero: it is the only margin over
     *        modelled gas cost, and marks the destination as configured.
     * @param minFeeWei Floor on the summed gas legs, in source-native wei;
     *        the converted `fixedUsd` is added on top, so the quote never
     *        falls below `minFeeWei` plus the margin. Guards destinations
     *        whose modelled gas legs can collapse - a dropped or unset
     *        PriceFeed model, a zero L1 data entry - without letting the
     *        margin be absorbed into covering gas. Zero means no floor.
     */
    struct DstConfig {
        uint128 fixedUsd;
        uint128 minFeeWei;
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
        address indexed priceFeed
    );

    /**
     * @notice Emitted when the destination `verifyPacket` gas inputs are set.
     * @param gasUnits Execution gas of one `verifyPacket`.
     * @param callDataSize Worst-case `verifyPacket(proof)` calldata bytes.
     */
    event VerifyGasSet(
        uint64 gasUnits,
        uint32 callDataSize
    );

    /**
     * @notice Emitted when the Merkle-root relaying gas inputs are set.
     * @param gasUnits Execution gas of one root relay.
     * @param callDataSize Root-relay calldata bytes.
     */
    event RootRelayGasSet(
        uint64 gasUnits,
        uint32 callDataSize
    );

    /**
     * @notice Reverts when quoting a destination with no pricing config.
     * @param dstEid The unconfigured destination endpoint id.
     */
    error UnknownDst(
        uint32 dstEid
    );

    /**
     * @notice Reverts when a destination config has a zero eid or a zero
     *         `fixedUsd`, or when a gas config has zero gas units or calldata
     *         size.
     */
    error InvalidConfig();

    /**
     * @notice Reverts when a batch setter's parallel arrays differ in length.
     */
    error LengthMismatch();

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
     * @notice Reverts when a gas leg returns a zero fee or a zero price ratio,
     *         or when the shared ratio denominator is zero — an unconfigured or
     *         broken destination entry that must not be quoted as free.
     * @param dstEid The destination endpoint id.
     */
    error InvalidGasQuote(
        uint32 dstEid
    );

    /**
     * @notice Reverts when the PriceFeed's source-native USD price is zero,
     *         i.e. unset or explicitly zeroed by its owner or an approved
     *         updater. The value carries no timestamp, so a stale nonzero
     *         price is not detectable.
     */
    error InvalidSrcUsdPrice();

    /**
     * @notice Reverts when DVN options are attached; no option type is
     *         supported, matching LayerZero's reference DVN fee lib.
     */
    error UnsupportedOptions();

    /**
     * @notice Reverts when the requested confirmations exceed FDC's `uint16`
     *         ceiling. Pricing does not depend on the count, but quoting a job
     *         no FDC proof could satisfy would be a misleading answer. The DVN
     *         bounds it too, so a quote made through the DVN never reaches this.
     * @param confirmations The requested confirmations.
     */
    error ConfirmationsExceedFdcMax(
        uint64 confirmations
    );

    /**
     * @notice Quotes the DVN fee for verifying a packet.
     * @param _dstEid LayerZero endpoint id of the destination chain.
     * @param _confirmations Source-chain confirmations requested for the job.
     *        Not a pricing input; rejected above FDC's `uint16` ceiling.
     * @param _sender The source OApp requesting the job (unused).
     * @param _options DVN options; must be empty. LayerZero routes these by
     *        the DVN's *index* in the OApp's config, so a non-empty value means
     *        an option reached this position - not that it was addressed to this
     *        DVN by identity. Rejected either way rather than silently
     *        discarded, since no option type is supported.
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
            uint128 minFeeWei
        );

    /**
     * @notice The destination endpoint ids currently priced. Enumerable so
     *         the supported destination set is an on-chain fact. Order is
     *         not stable across removals (swap-and-pop).
     * @return _dstEids The endpoint ids with a nonzero `dstConfigs` entry.
     */
    function getConfiguredDstEids() external view returns (uint32[] memory _dstEids);

    /**
     * @notice The LayerZero PriceFeed the gas term is quoted from (zero
     *         address when unset; quotes revert while unset).
     */
    function priceFeed() external view returns (address);

    /**
     * @notice Execution gas of one destination `verifyPacket`, including the
     *         21,000 transaction overhead and excluding calldata gas (the
     *         PriceFeed prices calldata separately). One global value sized
     *         for the supported worst case: the work is logically the same
     *         wherever the packet lands, though actual gas moves with the
     *         Relay and ULN implementations and the chain's own pricing.
     */
    function verifyGasUnits() external view returns (uint64);

    /**
     * @notice Worst-case ABI-encoded `verifyPacket(proof)` calldata size in
     *         bytes — the worker's proof-size ceiling.
     */
    function verifyCallDataSize() external view returns (uint32);

    /**
     * @notice Execution gas of relaying one FDC Merkle root to a destination
     *         mirror `Relay`, whose cost is dominated by signing-policy
     *         signature verification. Same PriceFeed convention as
     *         `verifyGasUnits`: include the 21,000 transaction overhead,
     *         exclude calldata gas.
     */
    function rootRelayGasUnits() external view returns (uint64);

    /**
     * @notice Calldata size in bytes of one root relay.
     */
    function rootRelayCallDataSize() external view returns (uint32);

    /**
     * @notice Decimals of the source chain's native token, fixed at
     *         initialization; used to convert `fixedUsd` to source native wei.
     */
    function srcNativeDecimals() external view returns (uint8);

    /**
     * @notice LayerZero endpoint id of the chain whose canonical `Relay`
     *         already holds this deployment's FDC roots. Quotes for that
     *         destination carry no root-relay term, since no relay happens.
     *         Fixed at initialization; zero exempts no destination.
     */
    function fdcHomeEid() external view returns (uint32);
}
