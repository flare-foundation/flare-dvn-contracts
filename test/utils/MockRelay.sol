// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

/**
 * @title MockRelay
 * @notice Minimal stand-in for the Flare `Relay`. It does not inherit
 *         `IRelay`: the consumers dispatch by selector at runtime, so a
 *         contract exposing the same signatures is a valid target.
 */
contract MockRelay {
    bool public verifyReturn = true;
    // When true, verify() reverts instead of returning — mirrors the canonical
    // Relay, which reverts internally on an invalid Merkle proof rather than
    // returning false.
    bool public verifyShouldRevert;

    // Fee keyed by protocol id, finality by (protocol id, voting round): a
    // query with the wrong arguments reads an unset slot (0 / false), so a
    // test that set only the correct arguments fails loudly on a mismatched
    // protocol id or round instead of silently passing.
    mapping(uint256 protocolId => uint256) public feeByProtocol;
    mapping(address account => bool) public feeExemptAddress;
    mapping(uint256 protocolId => mapping(uint256 votingRound => bool)) public finalizedByProtocolRound;

    // Zero marks a pure mirror, matching the canonical Relay: only the chain
    // whose voter set signs the roots has a signing-policy setter. The deploy
    // script reads this to tell the FDC home chain from a mirror.
    address public signingPolicySetter;

    // Predecessor delegation, mirroring the canonical Relay: rounds below the
    // cutover are served by `oldRelay`, which is paid its own posted fee and
    // grants no exemption on that path.
    MockRelay public oldRelay;
    uint256 public startingVotingRoundIdForInitialRewardEpochId;

    // When set, `verify` reenters `reenterTarget` with `reenterData` once, for
    // the tests that drive the live-vote guard through a reentrant submission.
    address public reenterTarget;
    bytes public reenterData;

    // Everything the last `verify` call received, so tests can assert the
    // exact tuple forwarded to the Relay (protocol id, round, leaf, proof,
    // fee) instead of trusting a mock that ignores its arguments.
    uint256 public lastProtocolId;
    uint256 public lastVotingRound;
    bytes32 public lastLeaf;
    bytes32 public lastProofHash;
    uint256 public lastValue;
    uint256 public verifyCallCount;

    error MockRelayRevert();

    function setVerifyReturn(
        bool _v
    )
        external
    {
        verifyReturn = _v;
    }

    function setSigningPolicySetter(
        address _setter
    )
        external
    {
        signingPolicySetter = _setter;
    }

    function setFee(
        uint256 _protocolId,
        uint256 _fee
    )
        external
    {
        feeByProtocol[_protocolId] = _fee;
    }

    function setFeeExempt(
        address _account,
        bool _exempt
    )
        external
    {
        feeExemptAddress[_account] = _exempt;
    }

    function setPredecessor(
        MockRelay _oldRelay,
        uint256 _startingVotingRound
    )
        external
    {
        oldRelay = _oldRelay;
        startingVotingRoundIdForInitialRewardEpochId = _startingVotingRound;
    }

    function setFinalized(
        uint256 _protocolId,
        uint256 _votingRound,
        bool _f
    )
        external
    {
        finalizedByProtocolRound[_protocolId][_votingRound] = _f;
    }

    function setVerifyRevert(
        bool _r
    )
        external
    {
        verifyShouldRevert = _r;
    }

    function setReenter(
        address _target,
        bytes calldata _data
    )
        external
    {
        reenterTarget = _target;
        reenterData = _data;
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
        if (verifyShouldRevert) {
            revert MockRelayRevert();
        }
        if (address(oldRelay) != address(0) && _votingRound < startingVotingRoundIdForInitialRewardEpochId) {
            // The predecessor's posted fee, with no exemption applied.
            uint256 oldFee = oldRelay.protocolFeeInWei(_protocolId);
            require(msg.value >= oldFee, "too low fee");
            lastValue = msg.value;
            verifyCallCount++;
            return oldRelay.verify{value: oldFee}(_protocolId, _votingRound, _leaf, _proof);
        }
        uint256 fee = feeExemptAddress[msg.sender] ? 0 : feeByProtocol[_protocolId];
        require(msg.value >= fee, "too low fee");
        lastProtocolId = _protocolId;
        lastVotingRound = _votingRound;
        lastLeaf = _leaf;
        lastProofHash = keccak256(abi.encode(_proof));
        lastValue = msg.value;
        verifyCallCount++;
        if (reenterTarget != address(0)) {
            address target = reenterTarget;
            reenterTarget = address(0);
            // solhint-disable-next-line avoid-low-level-calls
            (bool ok, bytes memory result) = target.call(reenterData);
            if (!ok) {
                // Bubble the inner revert so tests can assert it on the outer
                // call.
                // solhint-disable-next-line no-inline-assembly
                assembly ("memory-safe") {
                    revert(add(result, 0x20), mload(result))
                }
            }
        }
        uint256 refund = msg.value - fee;
        if (refund != 0) {
            // solhint-disable-next-line avoid-low-level-calls
            (bool success, ) = payable(msg.sender).call{value: refund}("");
            require(success, "refund failed");
        }
        return verifyReturn;
    }

    function protocolFeeInWei(
        uint256 _protocolId
    )
        external view
        returns (uint256)
    {
        return feeByProtocol[_protocolId];
    }

    function isFinalized(
        uint256 _protocolId,
        uint256 _votingRound
    )
        external view
        returns (bool)
    {
        return finalizedByProtocolRound[_protocolId][_votingRound];
    }

}
