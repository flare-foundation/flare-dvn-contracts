// SPDX-License-Identifier: MIT
pragma solidity >=0.8.4 <0.9;

import {IFdcDVNFeeLib} from "../userInterfaces/IFdcDVNFeeLib.sol";

/**
 * @title IIFdcDVNFeeLib
 * @notice Internal interface for `FdcDVNFeeLib`: the owner-gated governance
 *         surface (destination configs, source feed id, updater allowlist,
 *         and sanity bounds), on top of the user-facing `IFdcDVNFeeLib`.
 * @dev The updater price pushes (`setGasPrice`/`setDstNativeUsd`/
 *      `setSrcNativeUsd`) are operational (updater-gated, not owner) and stay
 *      in `IFdcDVNFeeLib`.
 */
interface IIFdcDVNFeeLib is IFdcDVNFeeLib {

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
}
