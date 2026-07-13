// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

/**
 * @title MockReceiveUln302
 * @notice Records the arguments of the last `verify` call so DVN tests can
 *         assert what was forwarded to LayerZero's `ReceiveUln302`.
 */
contract MockReceiveUln302 {
    struct Verification {
        bool submitted;
        uint64 confirmations;
    }

    bytes public lastHeader;
    bytes32 public lastPayloadHash;
    uint64 public lastConfirmations;
    uint256 public callCount;

    // Mirrors ReceiveUlnBase.hashLookup so needsVerification can be exercised.
    mapping(bytes32 headerHash => mapping(bytes32 payloadHash => mapping(address dvn => Verification)))
        public hashLookup;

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
        hashLookup[keccak256(_header)][_payloadHash][msg.sender] = Verification(true, _confirmations);
    }

    // Simulates commitVerification consuming a stored vote. (nilify does not
    // touch ULN votes; it only rewrites Endpoint payload-hash storage.)
    function consume(
        bytes32 _headerHash,
        bytes32 _payloadHash,
        address _dvn
    )
        external
    {
        delete hashLookup[_headerHash][_payloadHash][_dvn];
    }
}
