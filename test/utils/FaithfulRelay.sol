// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";

/**
 * @title FaithfulRelay
 * @notice Stand-in for the Flare `Relay` that performs the work the production
 *         contract performs and nothing else: the exemption-aware fee check,
 *         the commutative Merkle walk against a stored root, forwarding the
 *         effective fee, and refunding any excess. Gas measurements use this
 *         rather than `MockRelay`, whose bookkeeping writes cost more than the
 *         whole real call and swamp the number being measured.
 * @dev The fee collector defaults to this contract, so the transfer hits a
 *      warm account where production hits a cold one — the only known gap, worth
 *      about 2,500 gas. Like `MockRelay` it does not inherit `IRelay`; consumers
 *      dispatch by selector.
 */
contract FaithfulRelay {
    using MerkleProof for bytes32[];

    // Public mappings so the generated getters match the production signatures.
    mapping(uint256 protocolId => uint256) public protocolFeeInWei;
    mapping(address account => bool) public feeExemptAddress;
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

    function setFeeExempt(
        address _account,
        bool _exempt
    )
        external
    {
        feeExemptAddress[_account] = _exempt;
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
        uint256 fee = feeExemptAddress[msg.sender] ? 0 : protocolFeeInWei[_protocolId];
        require(msg.value >= fee, "too low fee");
        require(_proof.verifyCalldata(merkleRoots[_protocolId][_votingRound], _leaf), "merkle proof invalid");
        if (fee != 0) {
            // solhint-disable-next-line avoid-low-level-calls
            (bool success, ) = feeCollectionAddress.call{value: fee}("");
            require(success, "Transfer failed");
        }
        uint256 refund = msg.value - fee;
        if (refund != 0) {
            // solhint-disable-next-line avoid-low-level-calls
            (bool success, ) = payable(msg.sender).call{value: refund}("");
            require(success, "Refund failed");
        }
        return true;
    }
}
