// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {ILayerZeroEndpointV2} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";

/**
 * @title ExecutorStub
 * @notice A flat-fee executor for the real `SendUln302`, which pays it before
 *         any DVN. Armed, it acts as the sending OApp's delegate and changes
 *         that OApp's send library while the send is in progress.
 */
contract ExecutorStub {
    uint256 public constant FEE = 1000;

    ILayerZeroEndpointV2 public endpoint;
    address public flipFor;
    uint32 public flipEid;
    address public flipTo;

    function armFlip(
        ILayerZeroEndpointV2 _endpoint,
        address _oapp,
        uint32 _eid,
        address _to
    )
        external
    {
        endpoint = _endpoint;
        flipFor = _oapp;
        flipEid = _eid;
        flipTo = _to;
    }

    function assignJob(
        uint32,
        address,
        uint256,
        bytes calldata
    )
        external
        returns (uint256)
    {
        if (flipFor != address(0)) {
            endpoint.setSendLibrary(flipFor, flipEid, flipTo);
        }
        return FEE;
    }

    function getFee(
        uint32,
        address,
        uint256,
        bytes calldata
    )
        external pure
        returns (uint256)
    {
        return FEE;
    }
}
