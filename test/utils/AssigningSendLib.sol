// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import {MessagingFee} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {IMessageLib, MessageLibType} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/IMessageLib.sol";
import {SetConfigParam} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/IMessageLibManager.sol";
import {ISendLib, Packet} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ISendLib.sol";
import {PacketV1Codec} from "@layerzerolabs/lz-evm-protocol-v2/contracts/messagelib/libs/PacketV1Codec.sol";
import {ILayerZeroDVN} from "@layerzerolabs/lz-evm-messagelib-v2/contracts/uln/interfaces/ILayerZeroDVN.sol";

/**
 * @title AssigningSendLib
 * @notice A send library for a real EndpointV2 that charges nothing and
 *         assigns every packet to one DVN, building the job the way
 *         `SendUlnBase._payDVNs` does. `SendUln302` itself needs a dependency
 *         this repo doesn't carry.
 */
contract AssigningSendLib is ISendLib {
    address public immutable endpoint;
    address public immutable dvn;
    uint64 public immutable confirmations;

    // Gas the DVN's assignJob took inside the last send.
    uint256 public lastAssignJobGas;

    error OnlyEndpoint();

    constructor(
        address _endpoint,
        address _dvn,
        uint64 _confirmations
    ) {
        endpoint = _endpoint;
        dvn = _dvn;
        confirmations = _confirmations;
    }

    // Endpoint-only, as SendUln302's is.
    function send(
        Packet calldata _packet,
        bytes calldata,
        bool
    )
        external
        returns (MessagingFee memory, bytes memory)
    {
        require(msg.sender == endpoint, OnlyEndpoint());
        bytes memory header = PacketV1Codec.encodePacketHeader(_packet);
        bytes memory payload = PacketV1Codec.encodePayload(_packet);
        uint256 before = gasleft();
        ILayerZeroDVN(dvn).assignJob(
            ILayerZeroDVN.AssignJobParam(_packet.dstEid, header, keccak256(payload), confirmations, _packet.sender),
            ""
        );
        lastAssignJobGas = before - gasleft();
        return (MessagingFee(0, 0), abi.encodePacked(header, payload));
    }

    function setTreasury(address) external {}

    function withdrawFee(address, uint256) external {}

    function withdrawLzTokenFee(address, address, uint256) external {}

    function setConfig(address, SetConfigParam[] calldata) external {}

    function quote(
        Packet calldata,
        bytes calldata,
        bool
    )
        external pure
        returns (MessagingFee memory)
    {
        return MessagingFee(0, 0);
    }

    function getConfig(uint32, address, uint32) external pure returns (bytes memory) {
        return "";
    }

    function isSupportedEid(uint32) external pure returns (bool) {
        return true;
    }

    function version() external pure returns (uint64, uint8, uint8) {
        return (3, 0, 2);
    }

    function messageLibType() external pure returns (MessageLibType) {
        return MessageLibType.Send;
    }

    function supportsInterface(
        bytes4 _interfaceId
    )
        external pure
        returns (bool)
    {
        return _interfaceId == type(IMessageLib).interfaceId || _interfaceId == type(IERC165).interfaceId;
    }
}
