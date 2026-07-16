// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {IFdcVerifierDVN} from "./userInterfaces/IFdcVerifierDVN.sol";

/**
 * @title FdcVerifierDVNProxy
 * @notice ERC1967 (UUPS) proxy that initializes `FdcVerifierDVN` on deployment.
 *         This is the stable address OApps configure; the implementation behind
 *         it is upgradeable through the verifier's owner-timelock `upgradeToAndCall` path.
 */
contract FdcVerifierDVNProxy is ERC1967Proxy {
    /**
     * @notice Deploys the proxy and forwards initialization to the implementation.
     * @param _implementation The `FdcVerifierDVN` implementation address.
     * @param _relay The Relay holding the FDC Merkle root on this chain.
     * @param _receiveUln302 The LayerZero `ReceiveUln302` to forward votes to.
     * @param _localEid This chain's LayerZero endpoint id.
     * @param _initialOwner The initial owner (deployer during setup, then governance).
     */
    constructor(
        address _implementation,
        address _relay,
        address _receiveUln302,
        uint32 _localEid,
        address _initialOwner
    )
        ERC1967Proxy(
            _implementation,
            abi.encodeCall(
                IFdcVerifierDVN.initialize,
                (
                    _relay,
                    _receiveUln302,
                    _localEid,
                    _initialOwner
                )
            )
        )
    {}
}
