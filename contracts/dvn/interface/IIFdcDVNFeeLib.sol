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
     * @param ftsoV2Source The FtsoV2-compatible USD source; zero means Flare
     *        ContractRegistry resolution. Settable later (`setFtsoV2Source`).
     * @param srcNativeFeedId FTSO feed id of the source native token (e.g.
     *        FLR/USD); must be nonzero. Settable later (`setSrcNativeFeedId`).
     * @param maxSrcUsdAgeSeconds Maximum accepted age of the source USD price in
     *        seconds; must be nonzero. Settable later (`setMaxSrcUsdAgeSeconds`).
     */
    // Initialization calldata only, never stored; field order follows the
    // storage variables it initializes rather than struct packing.
    // solhint-disable-next-line gas-struct-packing
    struct FeeLibConfig {
        uint8 srcNativeDecimals;
        address priceFeed;
        address ftsoV2Source;
        bytes21 srcNativeFeedId;
        uint64 maxSrcUsdAgeSeconds;
    }

    /**
     * @notice Initializes the proxy's owner and the pricing configuration.
     *         Callable once (UUPS). Every field except `srcNativeDecimals`
     *         keeps its setter for later tuning; initialization and the
     *         setters share the same validation.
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
     * @notice Sets (or updates) the pricing config for a destination chain.
     * @param _dstEid LayerZero endpoint id of the destination chain.
     * @param _config The configuration. `gasUnits` and `callDataSize` must
     *        be nonzero; `gasPremiumBps` must be >= 10000 (1x).
     */
    function setDstConfig(
        uint32 _dstEid,
        DstConfig calldata _config
    )
        external;

    /**
     * @notice Removes a destination's pricing config; quotes for it revert
     *         afterwards.
     * @param _dstEid LayerZero endpoint id of the destination chain.
     */
    function removeDstConfig(
        uint32 _dstEid
    )
        external;

    /**
     * @notice Sets the LayerZero PriceFeed the gas term is quoted from; zero
     *         clears it and disables quoting (fail closed).
     * @param _priceFeed The PriceFeed address on this chain.
     */
    function setPriceFeed(
        address _priceFeed
    )
        external;

    /**
     * @notice Sets the FtsoV2-compatible source the USD price is read from;
     *         zero clears it and switches back to the Flare ContractRegistry
     *         resolution (Flare chains).
     * @param _source The source address (e.g. the `FtsoV2PriceStore` on a
     *        chain without FTSO).
     */
    function setFtsoV2Source(
        address _source
    )
        external;

    /**
     * @notice Sets the FTSO feed id for the source native token.
     * @param _feedId The feed id (e.g. FLR/USD); must be nonzero.
     */
    function setSrcNativeFeedId(
        bytes21 _feedId
    )
        external;

    /**
     * @notice Sets the maximum accepted age of the source USD price.
     * @param _maxAgeSeconds The tolerance in seconds; must be nonzero. Size it to
     *        the USD source's cadence: block latency for live FtsoV2, the
     *        publish cadence (round + finalization + mirroring + publication
     *        latency) for a proof store.
     */
    function setMaxSrcUsdAgeSeconds(
        uint64 _maxAgeSeconds
    )
        external;
}
