// SPDX-License-Identifier: MIT
pragma solidity >=0.8.4 <0.9;

import {IFdcDVNFeeLib} from "../../userInterfaces/IFdcDVNFeeLib.sol";

/**
 * @title IIFdcDVNFeeLib
 * @notice Internal interface for `FdcDVNFeeLib`: initialization and the
 *         owner-gated governance surface (destination configs and
 *         pricing-source wiring), on top of the user-facing `IFdcDVNFeeLib`.
 */
interface IIFdcDVNFeeLib is IFdcDVNFeeLib {

    /**
     * @notice Deployment configuration for `initialize`.
     * @param srcNativeDecimals Decimals of this chain's native token (1..36);
     *        fixed for the lifetime of the deployment (no setter).
     * @param priceFeed The LayerZero PriceFeed on this chain; zero disables
     *        quoting (fail closed). Settable later (`setPriceFeed`).
     * @param verifyGasUnits Execution gas of one destination `verifyPacket`,
     *        including the 21,000 transaction overhead and excluding calldata
     *        gas. Settable later (`setVerifyGas`).
     * @param verifyCallDataSize Worst-case `verifyPacket(proof)` calldata size
     *        in bytes. Settable later (`setVerifyGas`).
     * @param rootRelayGasUnits Execution gas of relaying one FDC Merkle root
     *        to a destination mirror `Relay`, on the same convention as
     *        `verifyGasUnits`: including the 21,000 transaction overhead and
     *        excluding calldata gas. Settable later (`setRootRelayGas`).
     * @param rootRelayCallDataSize Calldata size in bytes of one root relay.
     *        Settable later (`setRootRelayGas`).
     * @param fdcHomeEid LayerZero endpoint id of the chain whose canonical
     *        `Relay` already holds this deployment's FDC roots, exempting it
     *        from the root-relay term. It is the FDC instance's home - the same
     *        value across every fee lib in a mesh - which equals this chain's
     *        own eid on the home deployment and differs from it on a mirror.
     *        Zero exempts no destination. Fixed for the lifetime of the
     *        deployment (no setter).
     */
    // Initialization calldata only, never stored; field order follows the
    // storage variables it initializes rather than struct packing.
    // solhint-disable-next-line gas-struct-packing
    struct FeeLibConfig {
        uint8 srcNativeDecimals;
        address priceFeed;
        uint64 verifyGasUnits;
        uint32 verifyCallDataSize;
        uint64 rootRelayGasUnits;
        uint32 rootRelayCallDataSize;
        uint32 fdcHomeEid;
    }

    /**
     * @notice Initializes the proxy's owner and the pricing configuration.
     *         Callable once. Every field except `srcNativeDecimals` and
     *         `fdcHomeEid` keeps its setter for later tuning; initialization
     *         and the setters share the same validation.
     * @param _initialOwner The initial owner (governance; deployer during
     *        setup).
     * @param _config The pricing configuration.
     */
    function initialize(
        address _initialOwner,
        FeeLibConfig calldata _config
    )
        external;

    /**
     * @notice Sets (or updates) the pricing config for one or more
     *         destination chains. All-or-nothing: one bad entry reverts the
     *         batch, and a repeated eid within one batch leaves the last
     *         entry in force.
     * @param _dstEids LayerZero endpoint ids of the destination chains.
     * @dev Owner-timelocked: a mistyped `fixedUsd` mis-prices the route while
     *      every gate still passes.
     * @param _configs The configurations, positionally matching `_dstEids`.
     *        Each `fixedUsd` must be nonzero: it is the only margin over
     *        modelled gas cost, and its presence is what marks the
     *        destination as configured.
     */
    function setDstConfigs(
        uint32[] calldata _dstEids,
        DstConfig[] calldata _configs
    )
        external;

    /**
     * @notice Removes the pricing config of one or more destinations; quotes
     *         for them revert afterwards. All-or-nothing: an unpriced entry
     *         reverts the batch.
     * @param _dstEids LayerZero endpoint ids of the destination chains.
     */
    function removeDstConfigs(
        uint32[] calldata _dstEids
    )
        external;

    /**
     * @notice Sets the LayerZero PriceFeed the gas term is quoted from; zero
     *         clears it and disables quoting (fail closed).
     * @param _priceFeed The PriceFeed address on this chain.
     * @dev Owner-timelocked in both directions: installing a feed points
     *      pricing at a contract this repo cannot verify, and clearing one is
     *      therefore not an immediate lever either. The immediate send-side
     *      stops are `removeDstConfigs` per route and `removeMessageLibs`
     *      across the chain.
     */
    function setPriceFeed(
        address _priceFeed
    )
        external;

    /**
     * @notice Sets the gas inputs for one destination `verifyPacket`. Global
     *         values sized for the supported worst case rather than a
     *         per-destination measurement; revalidate when a target Relay or
     *         ULN implementation changes.
     * @dev Owner-timelocked; retuning is planned work, never urgent.
     * @param _gasUnits Execution gas; must be nonzero.
     * @param _callDataSize Worst-case calldata size in bytes; must be nonzero.
     */
    function setVerifyGas(
        uint64 _gasUnits,
        uint32 _callDataSize
    )
        external;

    /**
     * @notice Sets the gas inputs for relaying one FDC Merkle root to a
     *         destination mirror `Relay`. One root serves every packet in its
     *         voting round, so charging it per packet over-recovers as volume
     *         grows; lower these to amortize.
     * @dev Owner-timelocked; retuning is planned work, never urgent.
     * @param _gasUnits Execution gas on the PriceFeed's convention -
     *        including the 21,000 transaction overhead, excluding calldata
     *        gas, which it prices from `_callDataSize`. Must be nonzero.
     * @param _callDataSize Calldata size in bytes; must be nonzero.
     */
    function setRootRelayGas(
        uint64 _gasUnits,
        uint32 _callDataSize
    )
        external;
}
