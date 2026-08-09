// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Test, console2} from "forge-std/Test.sol";

import {FdcVerifierDVN} from "../contracts/dvn/implementation/FdcVerifierDVN.sol";
import {FdcVerifierDVNProxy} from "../contracts/dvn/implementation/FdcVerifierDVNProxy.sol";
import {IFdcVerifierDVN} from "../contracts/userInterfaces/IFdcVerifierDVN.sol";
import {IEVMTransaction} from "flare-periphery/src/flare/IEVMTransaction.sol";
import {EndpointV2} from "@layerzerolabs/lz-evm-protocol-v2/contracts/EndpointV2.sol";
import {Origin} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {Errors} from "@layerzerolabs/lz-evm-protocol-v2/contracts/libs/Errors.sol";
import {ReceiveUln302} from "@layerzerolabs/lz-evm-messagelib-v2/contracts/uln/uln302/ReceiveUln302.sol";
import {ReceiveUlnBase} from "@layerzerolabs/lz-evm-messagelib-v2/contracts/uln/ReceiveUlnBase.sol";
import {UlnConfig, SetDefaultUlnConfigParam} from "@layerzerolabs/lz-evm-messagelib-v2/contracts/uln/UlnBase.sol";
import {Hashes} from "@openzeppelin/contracts/utils/cryptography/Hashes.sol";
import {MockRelay} from "./utils/MockRelay.sol";
import {MockOApp} from "./utils/MockOApp.sol";
import {MockFeeLib} from "./utils/MockFeeLib.sol";
import {FaithfulRelay} from "./utils/FaithfulRelay.sol";

/**
 * @title FdcVerifierDVNUlnIntegrationTest
 * @notice Lifecycle tests against the REAL pinned `EndpointV2` and
 *         `ReceiveUln302`, not mocks: vote storage and deletion, commit,
 *         execution, nilify recovery, confirmation upgrades, the
 *         vote-survives-removal property the incident runbook documents, and
 *         the verify-leg gas budget.
 */
contract FdcVerifierDVNUlnIntegrationTest is Test {
    // Deployment parameters.
    uint32 private constant LOCAL_EID = 202;

    // Configured source chain.
    address private constant SOURCE_ENDPOINT = address(0xE7D0);
    bytes32 private constant SOURCE_ID = bytes32("testSRC");
    uint32 private constant SRC_EID = 101;
    uint16 private constant REQ_CONFS = 2;

    // Independent copies of production constants (fixtures must not read
    // them from the contract under test).
    bytes32 private constant PACKET_SENT_SIG_T = keccak256("PacketSent(bytes,bytes,address)");
    bytes32 private constant EVM_TX_TYPE_T = bytes32("EVMTransaction");

    // Packet field fixtures. Nonce 1: the real Endpoint's execution path
    // (_clearPayload) requires every nonce up to the executed one to be
    // verified, so the tested packet is the first on its path.
    uint64 private constant NONCE = 1;
    bytes32 private constant SENDER = keccak256("sender");
    bytes32 private constant GUID = keccak256("guid");
    uint32 private constant LOG_INDEX = 5;
    address private constant SEND_LIB = address(0x5EDB);
    uint64 private constant VOTING_ROUND = 999;

    EndpointV2 private endpoint;
    ReceiveUln302 private uln;
    MockOApp private oapp;
    MockRelay private relay;
    FdcVerifierDVN private dvn;

    bytes32 private receiverB32;

    function setUp() public {
        endpoint = new EndpointV2(LOCAL_EID, address(this));
        uln = new ReceiveUln302(address(endpoint));
        oapp = new MockOApp();
        receiverB32 = bytes32(uint256(uint160(address(oapp))));

        relay = new MockRelay();
        dvn = FdcVerifierDVN(
            address(
                new FdcVerifierDVNProxy(
                    address(new FdcVerifierDVN()),
                    address(relay),
                    address(uln),
                    LOCAL_EID,
                    address(this),
                    address(new MockFeeLib()),
                    new address[](0)
                )
            )
        );
        dvn.setSourceConfigs(
            _eids(SRC_EID),
            _sourceConfigs(
                IFdcVerifierDVN.SourceConfig({
                    fdcSourceId: SOURCE_ID,
                    sourceEndpointV2: SOURCE_ENDPOINT,
                    requiredConfirmations: REQ_CONFS
                })
            )
        );

        // Wire the real LayerZero stack: register the receive library, make it
        // the default for the source EID, and set a default ULN config that
        // requires exactly this DVN.
        endpoint.registerLibrary(address(uln));
        _setDefaultUlnConfirmations(REQ_CONFS);
        endpoint.setDefaultReceiveLibrary(SRC_EID, address(uln), 0);
    }

    // ── Gas and calldata budgets ──────────────────────────────────────────────

    // What the tracked configs set for verifyGasUnits and verifyCallDataSize:
    // the two figures we bill the destination transaction at. verifyGasUnits
    // includes the 21,000 overhead and excludes calldata, which the PriceFeed
    // prices from verifyCallDataSize instead - so the two are measured apart.
    uint256 private constant VERIFY_GAS_BUDGET = 450_000;
    uint256 private constant VERIFY_CALL_DATA_BUDGET = 8_000;

    // Part of what verifyGasUnits budgets for, and absent from a measurement
    // taken inside a call.
    uint256 private constant INTRINSIC_GAS = 21_000;

    // Regression ceiling on the stable fixture, a few percent above the 116,240
    // it reports today. The budget alone leaves enough slack that execution
    // could triple and still pass.
    uint256 private constant STABLE_GAS_CEILING = 125_000;

    // The capacity the configured budgets imply, which the worker must not
    // exceed: a proof deep enough for 65,536 attestations in one round - FDC
    // rounds hold orders of magnitude fewer - beside the largest message that
    // still fits verifyCallDataSize with it. Encodes to 7,588 bytes today.
    uint256 private constant MAX_PROOF_DEPTH = 16;
    uint256 private constant MAX_MESSAGE_BYTES = 5_600;

    // The worst case must both fit the configured budget and leave half of it
    // again as headroom, so a regression surfaces before it bills below cost.
    uint256 private constant GAS_HEADROOM_NUMERATOR = 3;
    uint256 private constant GAS_HEADROOM_DENOMINATOR = 2;

    // Independent copy of the production protocol id.
    uint256 private constant FDC_PROTOCOL_ID_T = 200;

    // A relay fee, so the fee-forwarding branch is measured rather than skipped.
    uint256 private constant RELAY_FEE = 1 gwei;

    function testStableFixtureVerifyGasAgainstAFaithfulRelay() public {
        IEVMTransaction.Proof memory proof = _validProof();
        FdcVerifierDVN measured = _faithfulStack(proof);

        measured.verifyPacket{value: RELAY_FEE}(proof);
        uint256 used = _lastCallGas();

        // solhint-disable-next-line no-console
        console2.log("verifyPacket gas, stable fixture (faithful Relay):", used);
        assertLt(used, STABLE_GAS_CEILING, "verifyPacket execution grew");
        assertLt(used + INTRINSIC_GAS, VERIFY_GAS_BUDGET, "stable fixture no longer fits verifyGasUnits");
    }

    function testWorstCaseProofFitsTheCallDataBudget() public view {
        uint256 encoded = abi.encodeCall(
            FdcVerifierDVN.verifyPacket,
            (_sizedProof(MAX_MESSAGE_BYTES, MAX_PROOF_DEPTH))
        ).length;

        // solhint-disable-next-line no-console
        console2.log("verifyPacket calldata bytes at the declared ceiling:", encoded);
        assertLe(encoded, VERIFY_CALL_DATA_BUDGET, "worst case no longer fits verifyCallDataSize");
    }

    function testWorstCaseVerifyGasFitsTheConfiguredBudget() public {
        IEVMTransaction.Proof memory proof = _sizedProof(MAX_MESSAGE_BYTES, MAX_PROOF_DEPTH);
        FdcVerifierDVN measured = _faithfulStack(proof);

        measured.verifyPacket{value: RELAY_FEE}(proof);
        uint256 billed = _lastCallGas() + INTRINSIC_GAS;

        // solhint-disable-next-line no-console
        console2.log("verifyPacket gas at the declared ceiling (faithful Relay):", billed);
        assertLe(billed, VERIFY_GAS_BUDGET, "worst case no longer fits verifyGasUnits");
        assertLe(
            billed * GAS_HEADROOM_NUMERATOR,
            VERIFY_GAS_BUDGET * GAS_HEADROOM_DENOMINATOR,
            "worst case leaves less than half the budget again as headroom"
        );
    }

    /// @dev The preceding call's own gas, as the EVM accounted for it. A
    ///      `gasleft()` delta measures the test frame instead, and how forge
    ///      meters that frame changed between 1.6 and 1.7 - inflating every
    ///      execution measurement about 1.7x while leaving real cost untouched.
    function _lastCallGas() private returns (uint256) {
        return uint256(vm.lastCallGas().gasTotalUsed);
    }

    /// @dev A second DVN on the same ULN, behind a Relay that does production
    ///      work, with the root this proof needs already stored.
    function _faithfulStack(
        IEVMTransaction.Proof memory _proof
    )
        private
        returns (FdcVerifierDVN measured)
    {
        FaithfulRelay faithful = new FaithfulRelay();
        faithful.setFee(FDC_PROTOCOL_ID_T, RELAY_FEE);
        faithful.setMerkleRoot(
            FDC_PROTOCOL_ID_T,
            _proof.data.votingRound,
            _rootFor(keccak256(abi.encode(_proof.data)), _proof.merkleProof)
        );

        measured = FdcVerifierDVN(
            address(
                new FdcVerifierDVNProxy(
                    address(new FdcVerifierDVN()),
                    address(faithful),
                    address(uln),
                    LOCAL_EID,
                    address(this),
                    address(new MockFeeLib()),
                    new address[](0)
                )
            )
        );
        measured.setSourceConfigs(
            _eids(SRC_EID),
            _sourceConfigs(
                IFdcVerifierDVN.SourceConfig({
                    fdcSourceId: SOURCE_ID,
                    sourceEndpointV2: SOURCE_ENDPOINT,
                    requiredConfirmations: REQ_CONFS
                })
            )
        );
        // ReceiveUln302.verify has no caller gate and keys votes by msg.sender, so
        // this DVN needs no ULN config of its own to record one.
        vm.deal(address(this), RELAY_FEE);
    }

    /// @dev Folds a leaf with its siblings the way the Relay's Merkle check does.
    function _rootFor(
        bytes32 _leaf,
        bytes32[] memory _proof
    )
        private pure
        returns (bytes32 root)
    {
        root = _leaf;
        for (uint256 i = 0; i < _proof.length; i++) {
            root = Hashes.commutativeKeccak256(root, _proof[i]);
        }
    }

    // ── Lifecycle: verify -> commit -> execute ────────────────────────────────

    function testLifecycleCommitAndExecute() public {
        bytes32 headerHash = keccak256(_defaultHeader());
        bytes32 payloadHash = _payloadHash();

        assertTrue(dvn.needsVerification(headerHash, payloadHash, REQ_CONFS), "fresh packet not needed");

        // Verify: the REAL ReceiveUln302 stores our vote.
        dvn.verifyPacket(_validProof());
        (bool submitted, uint64 confirmations) = uln.hashLookup(headerHash, payloadHash, address(dvn));
        assertTrue(submitted, "vote not stored in real ULN");
        assertEq(confirmations, uint64(REQ_CONFS), "wrong confirmations stored");
        assertFalse(dvn.needsVerification(headerHash, payloadHash, REQ_CONFS), "active vote reported needed");

        // Commit: the ULN consumes (deletes) the vote and hands the packet to
        // the Endpoint.
        uln.commitVerification(_defaultHeader(), payloadHash);
        (submitted, ) = uln.hashLookup(headerHash, payloadHash, address(dvn));
        assertFalse(submitted, "vote not deleted by commit");
        assertEq(
            endpoint.inboundPayloadHash(address(oapp), SRC_EID, SENDER, NONCE),
            payloadHash,
            "packet not committed at endpoint"
        );
        // Documented caveat: the probe reads ULN state only, so a committed,
        // not-nilified packet reads as "needed" — the worker must also check
        // Endpoint lifecycle before re-buying a proof.
        assertTrue(dvn.needsVerification(headerHash, payloadHash, REQ_CONFS), "probe caveat drifted");

        // Execute: delivery clears the endpoint slot and reaches the OApp.
        endpoint.lzReceive(Origin(SRC_EID, SENDER, NONCE), address(oapp), GUID, _message(), "");
        assertEq(oapp.receivedCount(), 1, "message not delivered");
        assertEq(oapp.lastMessage(), _message(), "wrong message delivered");
        assertEq(
            endpoint.inboundPayloadHash(address(oapp), SRC_EID, SENDER, NONCE),
            bytes32(0),
            "payload hash not cleared by execution"
        );

        // An executed nonce cannot be re-committed: a fresh vote is accepted
        // by the ULN, but the Endpoint rejects the path.
        dvn.verifyPacket(_validProof());
        vm.expectRevert(Errors.LZ_PathNotVerifiable.selector);
        uln.commitVerification(_defaultHeader(), payloadHash);

        // The failed commit rolled back atomically, so the freshly stored vote
        // is still present (not half-consumed).
        (submitted, ) = uln.hashLookup(headerHash, payloadHash, address(dvn));
        assertTrue(submitted, "failed commit consumed the fresh vote");
    }

    // ── Lifecycle: confirmation strength against the real ULN ────────────────

    function testCommitBlockedUntilVoteUpgraded() public {
        // Vote recorded at the floor (2 confirmations).
        dvn.verifyPacket(_validProof());

        // The receiving side now demands 5: the stored weak vote no longer
        // commits (this is the liveness failure the floor semantics solve).
        _setDefaultUlnConfirmations(REQ_CONFS + 3);
        vm.expectRevert(ReceiveUlnBase.LZ_ULN_Verifying.selector);
        uln.commitVerification(_defaultHeader(), _payloadHash());

        // Worker re-proves at 5; the DVN accepts the stronger proof, upgrades
        // the live vote, and the commit goes through.
        assertTrue(
            dvn.needsVerification(keccak256(_defaultHeader()), _payloadHash(), uint64(REQ_CONFS) + 3),
            "weak vote reported sufficient for stronger requirement"
        );
        dvn.verifyPacket(_proofFor(REQ_CONFS + 3));
        uln.commitVerification(_defaultHeader(), _payloadHash());
        assertEq(
            endpoint.inboundPayloadHash(address(oapp), SRC_EID, SENDER, NONCE),
            _payloadHash(),
            "upgraded vote did not commit"
        );
    }

    // ── Lifecycle: nilify recovery ────────────────────────────────────────────

    function testNilifyRecovery() public {
        bytes32 payloadHash = _payloadHash();
        dvn.verifyPacket(_validProof());
        uln.commitVerification(_defaultHeader(), payloadHash);

        // The OApp blocks the committed payload before execution.
        vm.prank(address(oapp));
        endpoint.nilify(address(oapp), SRC_EID, SENDER, NONCE, payloadHash);
        assertEq(
            endpoint.inboundPayloadHash(address(oapp), SRC_EID, SENDER, NONCE),
            bytes32(type(uint256).max),
            "payload not nilified"
        );

        // Recovery: the commit consumed the vote, so re-verification passes
        // the no-downgrade guard, and a fresh commit overwrites NIL.
        assertTrue(
            dvn.needsVerification(keccak256(_defaultHeader()), payloadHash, REQ_CONFS),
            "recovery not reported as needed"
        );
        dvn.verifyPacket(_validProof());
        uln.commitVerification(_defaultHeader(), payloadHash);
        assertEq(
            endpoint.inboundPayloadHash(address(oapp), SRC_EID, SENDER, NONCE),
            payloadHash,
            "NIL not overwritten by recovery commit"
        );

        endpoint.lzReceive(Origin(SRC_EID, SENDER, NONCE), address(oapp), GUID, _message(), "");
        assertEq(oapp.receivedCount(), 1, "recovered message not delivered");
    }

    // ── Lifecycle: removal does not revoke a stored vote ──────────────────────

    function testVoteSurvivesSourceRemoval() public {
        // Executable documentation of the incident-runbook property: removal
        // blocks NEW votes only. A vote already stored in the real ULN still
        // commits afterwards — response must also rotate the OApps'
        // receive-ULN config.
        dvn.verifyPacket(_validProof());
        dvn.removeSourceConfigs(_eids(SRC_EID));

        uln.commitVerification(_defaultHeader(), _payloadHash());
        assertEq(
            endpoint.inboundPayloadHash(address(oapp), SRC_EID, SENDER, NONCE),
            _payloadHash(),
            "stored vote did not survive removal"
        );

        // New proofs for the removed source are blocked as intended.
        IEVMTransaction.Proof memory proof = _proofForNonce(NONCE + 1, REQ_CONFS);
        vm.expectRevert(
            abi.encodeWithSelector(IFdcVerifierDVN.SourceNotConfigured.selector, SRC_EID)
        );
        dvn.verifyPacket(proof);
    }

    // ── Lifecycle: commit without this DVN; nilify before commit ─────────────

    function testVoteSurvivesCommitWithoutThisDvn() public {
        // LayerZero deletes votes only for DVNs in the effective receive-ULN
        // config used by that commit. If the OApp reconfigures to exclude
        // this DVN and commits with a replacement, the old FDC vote survives
        // and an equal-strength resubmission stays blocked.
        dvn.verifyPacket(_validProof());

        address replacement = address(0xD2);
        address[] memory requiredDVNs = new address[](1);
        requiredDVNs[0] = replacement;
        SetDefaultUlnConfigParam[] memory params = new SetDefaultUlnConfigParam[](1);
        params[0] = SetDefaultUlnConfigParam({
            eid: SRC_EID,
            config: UlnConfig({
                confirmations: REQ_CONFS,
                requiredDVNCount: 1,
                optionalDVNCount: 0,
                optionalDVNThreshold: 0,
                requiredDVNs: requiredDVNs,
                optionalDVNs: new address[](0)
            })
        });
        uln.setDefaultUlnConfigs(params);
        vm.prank(replacement);
        uln.verify(_defaultHeader(), _payloadHash(), uint64(REQ_CONFS));
        uln.commitVerification(_defaultHeader(), _payloadHash());

        (bool submitted, ) =
            uln.hashLookup(keccak256(_defaultHeader()), _payloadHash(), address(dvn));
        assertTrue(submitted, "excluded DVN's vote was consumed");
        vm.expectRevert(
            abi.encodeWithSelector(IFdcVerifierDVN.AlreadyVerified.selector, uint64(REQ_CONFS))
        );
        dvn.verifyPacket(_validProof());
    }

    function testNilifyBeforeCommitDoesNotNeutralizeVote() public {
        // Incident runbook: nilifying an UNCOMMITTED nonce does not
        // neutralize an unconsumed ULN vote — a later commit overwrites NIL,
        // so nilification must be paired with receive-config rotation.
        dvn.verifyPacket(_validProof());

        vm.prank(address(oapp));
        endpoint.nilify(address(oapp), SRC_EID, SENDER, NONCE, bytes32(0));
        assertEq(
            endpoint.inboundPayloadHash(address(oapp), SRC_EID, SENDER, NONCE),
            bytes32(type(uint256).max),
            "nonce not nilified"
        );

        uln.commitVerification(_defaultHeader(), _payloadHash());
        assertEq(
            endpoint.inboundPayloadHash(address(oapp), SRC_EID, SENDER, NONCE),
            _payloadHash(),
            "unconsumed vote did not overwrite NIL"
        );
    }

    // ── Helpers ───────────────────────────────────────────────────────────────

    function _setDefaultUlnConfirmations(
        uint16 _confirmations
    )
        internal
    {
        address[] memory requiredDVNs = new address[](1);
        requiredDVNs[0] = address(dvn);
        SetDefaultUlnConfigParam[] memory params = new SetDefaultUlnConfigParam[](1);
        params[0] = SetDefaultUlnConfigParam({
            eid: SRC_EID,
            config: UlnConfig({
                confirmations: _confirmations,
                requiredDVNCount: 1,
                optionalDVNCount: 0,
                optionalDVNThreshold: 0,
                requiredDVNs: requiredDVNs,
                optionalDVNs: new address[](0)
            })
        });
        uln.setDefaultUlnConfigs(params);
    }

    function _message() internal pure returns (bytes memory) {
        return bytes("hello over fdc");
    }

    // Single-entry batches; the batch setters take arrays.
    function _eids(uint32 _eid) internal pure returns (uint32[] memory eids) {
        eids = new uint32[](1);
        eids[0] = _eid;
    }

    function _sourceConfigs(
        IFdcVerifierDVN.SourceConfig memory _config
    ) internal pure returns (IFdcVerifierDVN.SourceConfig[] memory configs) {
        configs = new IFdcVerifierDVN.SourceConfig[](1);
        configs[0] = _config;
    }

    function _defaultHeader() internal view returns (bytes memory) {
        return abi.encodePacked(uint8(1), NONCE, SRC_EID, SENDER, LOCAL_EID, receiverB32);
    }

    function _headerForNonce(
        uint64 _nonce
    )
        internal view
        returns (bytes memory)
    {
        return abi.encodePacked(uint8(1), _nonce, SRC_EID, SENDER, LOCAL_EID, receiverB32);
    }

    function _payloadHash() internal pure returns (bytes32) {
        return keccak256(abi.encodePacked(GUID, _message()));
    }

    function _validProof() internal view returns (IEVMTransaction.Proof memory) {
        return _proofFor(REQ_CONFS);
    }

    function _proofFor(
        uint16 _confirmations
    )
        internal view
        returns (IEVMTransaction.Proof memory)
    {
        return _proofForNonce(NONCE, _confirmations);
    }

    /// @dev The stable fixture scaled to a message size and a proof depth.
    function _sizedProof(
        uint256 _messageBytes,
        uint256 _proofDepth
    )
        internal view
        returns (IEVMTransaction.Proof memory proof)
    {
        proof = _proofForNonce(NONCE, REQ_CONFS);

        // Nonzero bytes: calldata gas, which verifyCallDataSize stands in for,
        // costs four times less per zero byte.
        bytes memory message = new bytes(_messageBytes);
        for (uint256 i = 0; i < _messageBytes; i++) {
            message[i] = 0xFF;
        }
        bytes memory payload = abi.encodePacked(_defaultHeader(), GUID, message);
        proof.data.responseBody.events[0].data = abi.encode(payload, bytes(""), SEND_LIB);

        bytes32[] memory merkleProof = new bytes32[](_proofDepth);
        for (uint256 i = 0; i < _proofDepth; i++) {
            merkleProof[i] = keccak256(abi.encode("proof-node", i));
        }
        proof.merkleProof = merkleProof;
    }

    function _proofForNonce(
        uint64 _nonce,
        uint16 _confirmations
    )
        internal view
        returns (IEVMTransaction.Proof memory proof)
    {
        bytes memory payload = abi.encodePacked(_headerForNonce(_nonce), GUID, _message());

        IEVMTransaction.Event[] memory events = new IEVMTransaction.Event[](1);
        bytes32[] memory topics = new bytes32[](1);
        topics[0] = PACKET_SENT_SIG_T;
        events[0] = IEVMTransaction.Event({
            logIndex: LOG_INDEX,
            emitterAddress: SOURCE_ENDPOINT,
            topics: topics,
            data: abi.encode(payload, bytes(""), SEND_LIB),
            removed: false
        });

        uint32[] memory logIndices = new uint32[](1);
        logIndices[0] = LOG_INDEX;

        bytes32[] memory merkleProof = new bytes32[](2);
        merkleProof[0] = keccak256("proof-node-0");
        merkleProof[1] = keccak256("proof-node-1");
        proof = IEVMTransaction.Proof({
            merkleProof: merkleProof,
            data: IEVMTransaction.Response({
                attestationType: EVM_TX_TYPE_T,
                sourceId: SOURCE_ID,
                votingRound: VOTING_ROUND,
                lowestUsedTimestamp: 0,
                requestBody: IEVMTransaction.RequestBody({
                    transactionHash: bytes32("tx"),
                    requiredConfirmations: _confirmations,
                    provideInput: false,
                    listEvents: true,
                    logIndices: logIndices
                }),
                responseBody: IEVMTransaction.ResponseBody({
                    blockNumber: 123,
                    timestamp: 456,
                    sourceAddress: address(0x1),
                    isDeployment: false,
                    receivingAddress: address(0x2),
                    value: 0,
                    input: bytes(""),
                    status: 1,
                    events: events
                })
            })
        });
    }
}
