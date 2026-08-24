// SPDX-License-Identifier: MIT
pragma solidity ^0.8.35;

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {IIFdcDVNFeeLib} from "../interface/IIFdcDVNFeeLib.sol";

/**
 * @title FdcDVNFeeLibProxy
 * @notice ERC1967 UUPS proxy that initializes `FdcDVNFeeLib` and provides
 *         the stable address configured on the DVN; upgrades use the fee
 *         lib's owner-timelock path.
 * @custom:security-contact security@flare.network
 */
contract FdcDVNFeeLibProxy is ERC1967Proxy {
    /**
     * @notice Deploys the proxy and forwards initialization to the
     *         implementation.
     * @param _implementation The `FdcDVNFeeLib` implementation address.
     * @param _initialOwner The initial owner (deployer during setup, then
     *        governance).
     * @param _config The initial pricing configuration (see
     *        `IIFdcDVNFeeLib.FeeLibConfig`).
     */
    constructor(
        address _implementation,
        address _initialOwner,
        IIFdcDVNFeeLib.FeeLibConfig memory _config
    )
        ERC1967Proxy(
            _implementation,
            abi.encodeCall(
                IIFdcDVNFeeLib.initialize,
                (
                    _initialOwner,
                    _config
                )
            )
        )
    {}
}
