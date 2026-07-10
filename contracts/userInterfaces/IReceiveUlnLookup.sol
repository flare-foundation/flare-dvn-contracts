// SPDX-License-Identifier: MIT
pragma solidity >=0.8.4 <0.9;

/**
 * @title IReceiveUlnLookup
 * @notice Minimal projection of the LayerZero `ReceiveUlnBase.hashLookup`
 *         public-mapping getter, used to read whether this DVN currently holds
 *         an active verification vote for a packet. `commitVerification` deletes
 *         the entry once consumed, so `submitted` reflects live vote state, not
 *         the DVN's permanent `hasEverVerified` flag.
 * @dev Distinct from LayerZero's own `IReceiveUlnView` (in `LzExecutor.sol`),
 *      which projects `verifiable`; no shipped LZ interface exposes
 *      `hashLookup`, which is declared only on the abstract `ReceiveUlnBase`.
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
