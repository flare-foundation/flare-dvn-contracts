// SPDX-License-Identifier: MIT
pragma solidity >=0.8.4 <0.9;

import {IFtsoV2PriceStore} from "../../userInterfaces/IFtsoV2PriceStore.sol";

/**
 * @title IIFtsoV2PriceStore
 * @notice Internal interface for `FtsoV2PriceStore`: initialization, the
 *         turnout threshold, and feed renames, on top of the user-facing
 *         `IFtsoV2PriceStore`. Publishing is permissionless and reading is
 *         open; besides `setMinTurnoutBIPS` and `setFeedId`, the store-
 *         specific owner surface is upgrades only.
 */
interface IIFtsoV2PriceStore is IFtsoV2PriceStore {

    /**
     * @notice Initializes the proxy's deployment parameters and owner.
     *         Callable once (UUPS). The round schedule is read from the
     *         configured `Relay`'s `stateData()`, not from the config.
     * @param _initialOwner The initial owner (governance; deployer during
     *        setup).
     * @param _config Store parameters; fixed for the lifetime of the
     *        deployment except `minTurnoutBIPS` and `feedId` (rename only);
     *        a relay change is handled through an upgrade.
     */
    function initialize(
        address _initialOwner,
        StoreConfig calldata _config
    )
        external;

    /**
     * @notice Sets the minimum accepted feed turnout.
     * @param _minTurnoutBIPS The minimum in basis points; nonzero, at most
     *        10000.
     */
    function setMinTurnoutBIPS(
        uint16 _minTurnoutBIPS
    )
        external;

    /**
     * @notice Renames the accepted feed id; the new id must represent the
     *         same native/USD feed, never another asset.
     * @param _feedId The renamed feed id.
     * @dev Retains the price and round watermark: staleness still applies,
     *      and older rounds cannot replay.
     */
    function setFeedId(
        bytes21 _feedId
    )
        external;
}
