// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {IIFtsoV2PriceStore} from "../interface/IIFtsoV2PriceStore.sol";
import {IFtsoV2PriceStore} from "../../userInterfaces/IFtsoV2PriceStore.sol";

/**
 * @title FtsoV2PriceStoreProxy
 * @notice ERC1967 UUPS proxy that initializes `FtsoV2PriceStore`. Its stable
 *         address serves consumers and publishers; upgrades use the store's
 *         owner-timelock path.
 */
contract FtsoV2PriceStoreProxy is ERC1967Proxy {
    /**
     * @notice Deploys the proxy and forwards initialization to the
     *         implementation.
     * @param _implementation The `FtsoV2PriceStore` implementation address.
     * @param _initialOwner The initial owner (deployer during setup, then
     *        governance).
     * @param _config Store parameters (relay, feed id, turnout minimum);
     *        the round schedule is read from the Relay.
     */
    constructor(
        address _implementation,
        address _initialOwner,
        IFtsoV2PriceStore.StoreConfig memory _config
    )
        ERC1967Proxy(
            _implementation,
            abi.encodeCall(
                IIFtsoV2PriceStore.initialize,
                (
                    _initialOwner,
                    _config
                )
            )
        )
    {}
}
