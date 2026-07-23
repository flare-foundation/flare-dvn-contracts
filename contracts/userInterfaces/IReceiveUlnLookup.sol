// SPDX-License-Identifier: MIT
pragma solidity >=0.8.4 <0.9;

/**
 * @title IReceiveUlnLookup
 * @notice Minimal projection of `ReceiveUlnBase.hashLookup`.
 *         `commitVerification` deletes consumed entries, so `submitted`
 *         reflects live vote state.
 * @dev LayerZero ships no `hashLookup` interface; its `IReceiveUlnView`
 *      exposes `verifiable` instead.
 */
interface IReceiveUlnLookup {

    /**
     * @notice Returns a DVN's stored verification for a packet.
     * @param _headerHash keccak256 of the packet header.
     * @param _payloadHash The packet payload hash.
     * @param _dvn The DVN address whose vote is queried.
     * @return submitted Whether a vote is currently stored for the DVN.
     * @return confirmations The confirmations recorded with that vote.
     */
    function hashLookup(
        bytes32 _headerHash,
        bytes32 _payloadHash,
        address _dvn
    )
        external view
        returns (
            bool submitted,
            uint64 confirmations
        );
}
