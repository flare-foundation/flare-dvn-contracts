// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

/**
 * @title MockReceiveUln302
 * @notice Records the arguments of the last `verify` call so DVN tests can
 *         assert what was forwarded to LayerZero's `ReceiveUln302`.
 */
contract MockReceiveUln302 {
    bytes public lastHeader;
    bytes32 public lastPayloadHash;
    uint64 public lastConfirmations;
    uint256 public callCount;

    function verify(
        bytes calldata _header,
        bytes32 _payloadHash,
        uint64 _confirmations
    )
        external
    {
        lastHeader = _header;
        lastPayloadHash = _payloadHash;
        lastConfirmations = _confirmations;
        callCount++;
    }
}
