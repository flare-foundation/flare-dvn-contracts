// SPDX-License-Identifier: MIT
pragma solidity ^0.8.35;

import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {IIFdcVerifierDVN} from "../interface/IIFdcVerifierDVN.sol";

/**
 * @title FdcVerifierDVNProxy
 * @notice ERC1967 (UUPS) proxy that initializes `FdcVerifierDVN` on deployment.
 *         This is the stable address OApps configure; the implementation behind
 *         it is upgradeable through the verifier's owner-timelock `upgradeToAndCall` path.
 * @custom:security-contact security@flare.network
 */
contract FdcVerifierDVNProxy is ERC1967Proxy {
    /**
     * @notice Deploys the proxy and forwards initialization to the implementation.
     * @param _implementation The `FdcVerifierDVN` implementation address.
     * @param _relay The Relay holding the FDC Merkle root on this chain.
     * @param _receiveUln302 The LayerZero `ReceiveUln302` to forward votes to.
     * @param _localEid This chain's LayerZero endpoint id.
     * @param _initialOwner The initial owner (deployer during setup, then governance).
     * @param _feeLib The pricing fee lib; must be nonzero.
     * @param _messageLibs Message libraries allowlisted for `assignJob`; may
     *        be empty.
     */
    constructor(
        address _implementation,
        address _relay,
        address _receiveUln302,
        uint32 _localEid,
        address _initialOwner,
        address _feeLib,
        address[] memory _messageLibs
    )
        ERC1967Proxy(
            _implementation,
            abi.encodeCall(
                IIFdcVerifierDVN.initialize,
                (
                    _relay,
                    _receiveUln302,
                    _localEid,
                    _initialOwner,
                    _feeLib,
                    _messageLibs
                )
            )
        )
    {}
}
