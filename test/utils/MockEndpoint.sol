// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

/**
 * @title MockEndpoint
 * @notice The two EndpointV2 reads `assignJob` makes, settable: the send in
 *         progress and each sender's selected send library.
 */
contract MockEndpoint {
    uint32 private contextDstEid;
    address private contextSender;
    mapping(address sender => mapping(uint32 dstEid => address lib)) private sendLibraries;

    function setSendContext(
        uint32 _dstEid,
        address _sender
    )
        external
    {
        contextDstEid = _dstEid;
        contextSender = _sender;
    }

    function setSendLibrary(
        address _sender,
        uint32 _dstEid,
        address _lib
    )
        external
    {
        sendLibraries[_sender][_dstEid] = _lib;
    }

    function getSendContext() external view returns (uint32, address) {
        return (contextDstEid, contextSender);
    }

    function getSendLibrary(
        address _sender,
        uint32 _dstEid
    )
        external view
        returns (address)
    {
        return sendLibraries[_sender][_dstEid];
    }
}
