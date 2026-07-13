// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {ILayerZeroReceiver} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroReceiver.sol";
import {Origin} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";

/**
 * @title MockOApp
 * @notice Minimal `ILayerZeroReceiver` for integration tests against the real
 *         EndpointV2: accepts any path and records delivered messages.
 */
contract MockOApp is ILayerZeroReceiver {
    uint256 public receivedCount;
    bytes public lastMessage;

    function allowInitializePath(
        Origin calldata
    )
        external pure
        returns (bool)
    {
        return true;
    }

    function nextNonce(
        uint32,
        bytes32
    )
        external pure
        returns (uint64)
    {
        return 0;
    }

    function lzReceive(
        Origin calldata,
        bytes32,
        bytes calldata _message,
        address,
        bytes calldata
    )
        external payable
    {
        receivedCount++;
        lastMessage = _message;
    }
}
