// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";

/**
 * @title FaithfulRelay
 * @notice Stand-in for the Flare `Relay` that performs the work the production
 *         contract performs and nothing else: the fee check, the commutative
 *         Merkle walk against a stored root, and forwarding the fee on. Gas
 *         measurements use this rather than `MockRelay`, whose six bookkeeping
 *         writes cost more than the whole real call and swamp the number being
 *         measured.
 * @dev The fee collector defaults to this contract, so the transfer hits a
 *      warm account where production hits a cold one — the only known gap, worth
 *      about 2,500 gas. Like `MockRelay` it does not inherit `IRelay`; consumers
 *      dispatch by selector.
 */
contract FaithfulRelay {
    using MerkleProof for bytes32[];

    // Public mappings so the generated getters match the production signatures.
    mapping(uint256 protocolId => uint256) public protocolFeeInWei;
    mapping(uint256 protocolId => mapping(uint256 votingRound => bytes32)) public merkleRoots;

    address public feeCollectionAddress = address(this);

    receive() external payable {}

    function setFee(
        uint256 _protocolId,
        uint256 _fee
    )
        external
    {
        protocolFeeInWei[_protocolId] = _fee;
    }

    function setMerkleRoot(
        uint256 _protocolId,
        uint256 _votingRound,
        bytes32 _root
    )
        external
    {
        merkleRoots[_protocolId][_votingRound] = _root;
    }

    function verify(
        uint256 _protocolId,
        uint256 _votingRound,
        bytes32 _leaf,
        bytes32[] calldata _proof
    )
        external payable
        returns (bool)
    {
        require(_protocolId > 1, "invalid protocol id");
        require(msg.value >= protocolFeeInWei[_protocolId], "too low fee");
        require(_proof.verifyCalldata(merkleRoots[_protocolId][_votingRound], _leaf), "merkle proof invalid");
        if (msg.value > 0) {
            // solhint-disable-next-line avoid-low-level-calls
            (bool success, ) = feeCollectionAddress.call{value: msg.value}("");
            require(success, "Transfer failed");
        }
        return true;
    }
}
