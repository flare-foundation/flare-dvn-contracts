// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {ILayerZeroReceiver} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroReceiver.sol";
import {
    ILayerZeroEndpointV2,
    MessagingParams,
    Origin
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";

/**
 * @title ReplyingOApp
 * @notice Sends a reply from inside `lzReceive`, i.e. from within the
 *         Endpoint's receive callback.
 */
contract ReplyingOApp is ILayerZeroReceiver {
    uint256 public constant REPLY_VALUE = 20_000;

    ILayerZeroEndpointV2 public immutable endpoint;
    uint32 public immutable eid;
    bytes32 public immutable replyTo;
    bytes public options;

    constructor(
        ILayerZeroEndpointV2 _endpoint,
        uint32 _eid,
        bytes32 _replyTo,
        bytes memory _options
    ) {
        endpoint = _endpoint;
        eid = _eid;
        replyTo = _replyTo;
        options = _options;
    }

    receive() external payable {}

    function lzReceive(
        Origin calldata,
        bytes32,
        bytes calldata,
        address,
        bytes calldata
    )
        external payable
    {
        // EndpointV2.send, not address.send.
        // solhint-disable-next-line check-send-result
        endpoint.send{value: REPLY_VALUE}(
            MessagingParams(eid, replyTo, bytes("reply"), options, false), address(this)
        );
    }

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
}
