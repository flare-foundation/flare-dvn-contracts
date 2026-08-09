// SPDX-License-Identifier: MIT
pragma solidity >=0.8.4 <0.9;

/**
 * @title IReceiveUlnLookup
 * @notice Minimal projection of `ReceiveUlnBase.hashLookup`.
 *         `commitVerification` deletes entries for the DVNs in the
 *         receive-ULN config resolved at that commit; a vote from a DVN not in
 *         that config is left in place by it, so `submitted` can stay true for
 *         a packet already committed and executed. A later *successful* commit
 *         resolving a config that does include the DVN deletes it; a failed one
 *         rolls the deletion back.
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
