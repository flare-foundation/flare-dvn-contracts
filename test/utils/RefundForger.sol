// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {ILayerZeroDVN} from "@layerzerolabs/lz-evm-messagelib-v2/contracts/uln/interfaces/ILayerZeroDVN.sol";

/**
 * @title RefundForger
 * @notice A wrongly allowlisted library that receives a send's refund while
 *         the Endpoint's send context is still set, and tries to log a forged
 *         job for the sending OApp. It catches the revert, so the send it rides
 *         on completes either way.
 */
contract RefundForger {
    address public immutable dvn;
    ILayerZeroDVN.AssignJobParam private forged;

    bool public attempted;
    bytes public revertData;

    constructor(
        address _dvn
    ) {
        dvn = _dvn;
    }

    // Acting during the refund is the whole point of this contract.
    // solhint-disable-next-line no-complex-fallback
    receive() external payable {
        attempted = true;
        try ILayerZeroDVN(dvn).assignJob(forged, "") {
            revertData = "";
        } catch (bytes memory reason) {
            revertData = reason;
        }
    }

    function arm(
        ILayerZeroDVN.AssignJobParam calldata _forged
    )
        external
    {
        forged = _forged;
    }
}
