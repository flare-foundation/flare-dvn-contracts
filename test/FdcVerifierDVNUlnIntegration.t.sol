// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Test, console2} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";

import {FdcVerifierDVN} from "../contracts/dvn/implementation/FdcVerifierDVN.sol";
import {FdcVerifierDVNProxy} from "../contracts/dvn/implementation/FdcVerifierDVNProxy.sol";
import {IFdcVerifierDVN} from "../contracts/userInterfaces/IFdcVerifierDVN.sol";
import {IEVMTransaction} from "flare-periphery/src/flare/IEVMTransaction.sol";
import {EndpointV2} from "@layerzerolabs/lz-evm-protocol-v2/contracts/EndpointV2.sol";
import {
    MessagingParams,
    Origin
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {GUID as LzGuid} from "@layerzerolabs/lz-evm-protocol-v2/contracts/libs/GUID.sol";
import {Errors} from "@layerzerolabs/lz-evm-protocol-v2/contracts/libs/Errors.sol";
import {ReceiveUln302} from "@layerzerolabs/lz-evm-messagelib-v2/contracts/uln/uln302/ReceiveUln302.sol";
import {ReceiveUlnBase} from "@layerzerolabs/lz-evm-messagelib-v2/contracts/uln/ReceiveUlnBase.sol";
import {ILayerZeroDVN} from "@layerzerolabs/lz-evm-messagelib-v2/contracts/uln/interfaces/ILayerZeroDVN.sol";
import {UlnConfig, SetDefaultUlnConfigParam} from "@layerzerolabs/lz-evm-messagelib-v2/contracts/uln/UlnBase.sol";
import {Hashes} from "@openzeppelin/contracts/utils/cryptography/Hashes.sol";
import {MockRelay} from "./utils/MockRelay.sol";
import {MockOApp} from "./utils/MockOApp.sol";
import {MockFeeLib} from "./utils/MockFeeLib.sol";
import {FaithfulRelay} from "./utils/FaithfulRelay.sol";
import {AssigningSendLib} from "./utils/AssigningSendLib.sol";
import {RefundForger} from "./utils/RefundForger.sol";

/**
 * @title FdcVerifierDVNUlnIntegrationTest
 * @notice Lifecycle tests against the REAL pinned `EndpointV2` and
 *         `ReceiveUln302`, not mocks: vote storage and deletion, commit,
 *         execution, nilify recovery, confirmation upgrades, the
 *         vote-survives-removal property the incident runbook documents, the
 *         verify-leg gas budget, and real sends through `EndpointV2` whose
 *         logged jobs are proven through to execution, or refused.
 */
contract FdcVerifierDVNUlnIntegrationTest is Test {
    // Deployment parameters.
    uint32 private constant LOCAL_EID = 202;

    // Configured source chain.
    address private constant SRC_DVN = address(0xE7D0);
    bytes32 private constant FDC_SOURCE_ID = bytes32("testSRC");
    uint32 private constant SRC_EID = 101;
    uint16 private constant REQ_CONFS = 2;

    // Independent copies of production constants (fixtures must not read
    // them from the contract under test).
    bytes32 private constant JOB_ASSIGNED_SIG_T = keccak256("JobAssigned(bytes,bytes32,uint64)");
    bytes32 private constant EVM_TX_TYPE_T = bytes32("EVMTransaction");

    // Packet field fixtures. Nonce 1: the real Endpoint's execution path
    // (_clearPayload) requires every nonce up to the executed one to be
    // verified, so the tested packet is the first on its path.
    uint64 private constant NONCE = 1;
    bytes32 private constant SENDER = keccak256("sender");
    bytes32 private constant GUID = keccak256("guid");
    uint32 private constant LOG_INDEX = 5;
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
                    address(new FdcVerifierDVN(address(endpoint))),
                    address(relay),
                    address(uln),
                    LOCAL_EID,
                    address(this),
                    address(new MockFeeLib()),
                    new address[](0)
                )
            )
        );
        dvn.setSrcConfigs(
            _eids(SRC_EID),
            _srcConfigs(
                IFdcVerifierDVN.SrcConfig({
                    fdcSourceId: FDC_SOURCE_ID,
                    srcDvn: SRC_DVN,
                    requiredConfirmations: REQ_CONFS
                })
            )
        );

        // Wire the real LayerZero stack: register the receive library, make it
        // the default for the source EID, and set a default ULN config that
        // requires exactly this DVN.
        endpoint.registerLibrary(address(uln));
        _setDefaultUlnConfig(SRC_EID, REQ_CONFS);
        endpoint.setDefaultReceiveLibrary(SRC_EID, address(uln), 0);
    }

    // ── Gas and calldata budgets ──────────────────────────────────────────────

    // What the tracked configs set for verifyGasUnits and verifyCallDataSize:
    // the two figures we bill the destination transaction at. Lowering either
    // config without lowering these would bill below a cost this suite still
    // called covered. verifyGasUnits includes the 21,000 overhead and excludes
    // calldata, which the PriceFeed prices from verifyCallDataSize instead -
    // so the two are measured apart.
    uint256 private constant VERIFY_GAS_BUDGET = 350_000;
    uint256 private constant VERIFY_CALL_DATA_BUDGET = 8_000;

    // Regression ceiling on the stable fixture, a few percent above the 101,654
    // it reports today. The budget alone leaves enough slack that execution
    // could triple and still pass.
    uint256 private constant STABLE_GAS_CEILING = 108_000;

    // The worst case the configured budgets must cover: a proof deep enough
    // for 65,536 attestations in one round - FDC rounds hold orders of
    // magnitude fewer. The proven log carries neither the message nor the
    // options, so nothing else varies. Encodes to 1,956 bytes today.
    uint256 private constant MAX_PROOF_DEPTH = 16;

    // The worst case must both fit the configured budget and leave half of it
    // again as headroom, so a regression surfaces before it bills below cost.
    uint256 private constant GAS_HEADROOM_NUMERATOR = 3;
    uint256 private constant GAS_HEADROOM_DENOMINATOR = 2;

    // Independent copy of the production protocol id.
    uint256 private constant FDC_PROTOCOL_ID_T = 200;

    function testStableFixtureVerifyGasAgainstAFaithfulRelay() public {
        IEVMTransaction.Proof memory proof = _validProof();
        FdcVerifierDVN measured = _faithfulStack(proof);

        measured.verifyPacket(proof);
        uint256 used = _lastCallGas();

        // solhint-disable-next-line no-console
        console2.log("verifyPacket gas, stable fixture (faithful Relay):", used);
        assertLt(used, STABLE_GAS_CEILING, "verifyPacket execution grew");
        uint256 billed = used - _calldataGas(abi.encodeCall(FdcVerifierDVN.verifyPacket, (proof)));
        assertLt(billed, VERIFY_GAS_BUDGET, "stable fixture no longer fits verifyGasUnits");
    }

    function testWorstCaseProofFitsTheCallDataBudget() public view {
        uint256 encoded = abi.encodeCall(
            FdcVerifierDVN.verifyPacket,
            (_sizedProof(MAX_PROOF_DEPTH))
        ).length;

        // solhint-disable-next-line no-console
        console2.log("verifyPacket calldata bytes at the deepest proof:", encoded);
        assertLe(encoded, VERIFY_CALL_DATA_BUDGET, "worst case no longer fits verifyCallDataSize");
    }

    function testWorstCaseVerifyGasFitsTheConfiguredBudget() public {
        IEVMTransaction.Proof memory proof = _sizedProof(MAX_PROOF_DEPTH);
        FdcVerifierDVN measured = _faithfulStack(proof);

        measured.verifyPacket(proof);
        uint256 billed = _lastCallGas() - _calldataGas(abi.encodeCall(FdcVerifierDVN.verifyPacket, (proof)));

        // solhint-disable-next-line no-console
        console2.log("verifyPacket gas at the deepest proof (faithful Relay):", billed);
        assertLe(billed, VERIFY_GAS_BUDGET, "worst case no longer fits verifyGasUnits");
        assertLe(
            billed * GAS_HEADROOM_NUMERATOR,
            VERIFY_GAS_BUDGET * GAS_HEADROOM_DENOMINATOR,
            "worst case leaves less than half the budget again as headroom"
        );
    }

    /// @dev The preceding call's own gas, as the EVM accounted for it. Under
    ///      isolation, pinned in foundry.toml, that call is its own
    ///      transaction, so this includes the 21,000 overhead, which
    ///      verifyGasUnits budgets for, and its calldata gas, which it does
    ///      not. A `gasleft()` delta measures the test frame instead.
    function _lastCallGas() private returns (uint256) {
        return uint256(vm.lastCallGas().gasTotalUsed);
    }

    // EIP-2028 calldata pricing; the cancun target has no EIP-7623 floor.
    function _calldataGas(
        bytes memory _data
    )
        private pure
        returns (uint256 gas)
    {
        for (uint256 i = 0; i < _data.length; i++) {
            gas += _data[i] == 0 ? 4 : 16;
        }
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
        faithful.setMerkleRoot(
            FDC_PROTOCOL_ID_T,
            _proof.data.votingRound,
            _rootFor(keccak256(abi.encode(_proof.data)), _proof.merkleProof)
        );

        measured = FdcVerifierDVN(
            address(
                new FdcVerifierDVNProxy(
                    address(new FdcVerifierDVN(address(endpoint))),
                    address(faithful),
                    address(uln),
                    LOCAL_EID,
                    address(this),
                    address(new MockFeeLib()),
                    new address[](0)
                )
            )
        );
        measured.setSrcConfigs(
            _eids(SRC_EID),
            _srcConfigs(
                IFdcVerifierDVN.SrcConfig({
                    fdcSourceId: FDC_SOURCE_ID,
                    srcDvn: SRC_DVN,
                    requiredConfirmations: REQ_CONFS
                })
            )
        );
        // ReceiveUln302.verify has no caller gate and keys votes by msg.sender, so
        // this DVN needs no ULN config of its own to record one.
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

    // ── End to end: a real send's job delivers ───────────────────────────────

    function testRealSendLogsAJobThatDelivers() public {
        (FdcVerifierDVN source, AssigningSendLib sendLib) = _loopbackStack();

        vm.recordLogs();
        // EndpointV2.send, not address.send.
        // solhint-disable-next-line check-send-result
        endpoint.send(MessagingParams(LOCAL_EID, receiverB32, _message(), "", false), address(this));
        Vm.Log memory job = _onlyJob(vm.getRecordedLogs(), address(source));
        assertEq(job.data.length, 224, "job log is not fixed-size");
        // solhint-disable-next-line no-console
        console2.log("assignJob gas inside a real send:", sendLib.lastAssignJobGas());

        // The destination proves the log exactly as it was logged.
        IEVMTransaction.Proof memory proof = _validProof();
        proof.data.responseBody.events[0].emitterAddress = job.emitter;
        proof.data.responseBody.events[0].topics = job.topics;
        proof.data.responseBody.events[0].data = job.data;
        dvn.verifyPacket(proof);

        (bytes memory header, bytes32 payloadHash, uint64 confirmations) =
            abi.decode(job.data, (bytes, bytes32, uint64));
        assertEq(confirmations, REQ_CONFS, "the log does not carry the assigned confirmations");
        uln.commitVerification(header, payloadHash);
        endpoint.lzReceive(Origin(LOCAL_EID, _selfB32(), 1), address(oapp), _loopbackGuid(1), _message(), "");
        assertEq(oapp.lastMessage(), _message(), "the logged job did not deliver");
    }

    function testRefundCannotBorrowTheSendToForgeAJob() public {
        // The Endpoint refunds an overpayment while its send context is still
        // set. A wrongly allowlisted library receiving it must not be able to
        // log a job for the OApp that is sending.
        (FdcVerifierDVN source, ) = _loopbackStack();
        RefundForger forger = new RefundForger(address(source));
        source.addMessageLibs(_addresses(address(forger)));
        forger.arm(
            ILayerZeroDVN.AssignJobParam(
                LOCAL_EID, _loopbackHeader(1), keccak256("forged"), REQ_CONFS, address(this)
            )
        );

        vm.recordLogs();
        // EndpointV2.send, not address.send.
        // solhint-disable-next-line check-send-result
        endpoint.send{value: 1}(MessagingParams(LOCAL_EID, receiverB32, _message(), "", false), address(forger));
        // Only the genuine job; _onlyJob fails on a second.
        _onlyJob(vm.getRecordedLogs(), address(source));

        assertTrue(forger.attempted(), "the refund never reached the forger");
        assertEq(
            forger.revertData(),
            abi.encodeWithSelector(IFdcVerifierDVN.JobMismatchesSend.selector),
            "the forged job was not refused for its caller"
        );
    }

    function testAssignJobOutsideARealSendReverts() public {
        (FdcVerifierDVN source, AssigningSendLib sendLib) = _loopbackStack();

        vm.prank(address(sendLib));
        vm.expectRevert(IFdcVerifierDVN.NotInSend.selector);
        source.assignJob(
            ILayerZeroDVN.AssignJobParam(LOCAL_EID, _loopbackHeader(1), _payloadHash(), REQ_CONFS, address(this)),
            ""
        );
    }

    /// @dev This endpoint sending to itself: a source instance that
    ///      AssigningSendLib assigns, and `dvn` taking this chain as a source.
    function _loopbackStack() private returns (FdcVerifierDVN source, AssigningSendLib sendLib) {
        source = FdcVerifierDVN(
            address(
                new FdcVerifierDVNProxy(
                    address(new FdcVerifierDVN(address(endpoint))),
                    address(relay),
                    address(uln),
                    LOCAL_EID,
                    address(this),
                    address(new MockFeeLib()),
                    new address[](0)
                )
            )
        );
        sendLib = new AssigningSendLib(address(endpoint), address(source), REQ_CONFS);
        source.addMessageLibs(_addresses(address(sendLib)));
        endpoint.registerLibrary(address(sendLib));
        endpoint.setDefaultSendLibrary(LOCAL_EID, address(sendLib));

        dvn.setSrcConfigs(
            _eids(LOCAL_EID),
            _srcConfigs(
                IFdcVerifierDVN.SrcConfig({
                    fdcSourceId: FDC_SOURCE_ID,
                    srcDvn: address(source),
                    requiredConfirmations: REQ_CONFS
                })
            )
        );
        _setDefaultUlnConfig(LOCAL_EID, REQ_CONFS);
        endpoint.setDefaultReceiveLibrary(LOCAL_EID, address(uln), 0);
    }

    function _onlyJob(
        Vm.Log[] memory _logs,
        address _emitter
    )
        private pure
        returns (Vm.Log memory job)
    {
        uint256 found;
        for (uint256 i = 0; i < _logs.length; i++) {
            if (_logs[i].emitter == _emitter && _logs[i].topics[0] == JOB_ASSIGNED_SIG_T) {
                job = _logs[i];
                found++;
            }
        }
        assertEq(found, 1, "not exactly one job logged");
    }

    function _loopbackHeader(
        uint64 _nonce
    )
        private view
        returns (bytes memory)
    {
        return abi.encodePacked(uint8(1), _nonce, LOCAL_EID, _selfB32(), LOCAL_EID, receiverB32);
    }

    function _loopbackGuid(
        uint64 _nonce
    )
        private view
        returns (bytes32)
    {
        return LzGuid.generate(_nonce, LOCAL_EID, address(this), LOCAL_EID, receiverB32);
    }

    function _selfB32() private view returns (bytes32) {
        return bytes32(uint256(uint160(address(this))));
    }

    function _addresses(
        address _account
    )
        private pure
        returns (address[] memory accounts)
    {
        accounts = new address[](1);
        accounts[0] = _account;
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
        _setDefaultUlnConfig(SRC_EID, REQ_CONFS + 3);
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
        dvn.removeSrcConfigs(_eids(SRC_EID));

        uln.commitVerification(_defaultHeader(), _payloadHash());
        assertEq(
            endpoint.inboundPayloadHash(address(oapp), SRC_EID, SENDER, NONCE),
            _payloadHash(),
            "stored vote did not survive removal"
        );

        // New proofs for the removed source are blocked as intended.
        IEVMTransaction.Proof memory proof = _proofForNonce(NONCE + 1, REQ_CONFS);
        vm.expectRevert(
            abi.encodeWithSelector(IFdcVerifierDVN.SrcNotConfigured.selector, SRC_EID)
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

    function _setDefaultUlnConfig(
        uint32 _srcEid,
        uint16 _confirmations
    )
        internal
    {
        address[] memory requiredDVNs = new address[](1);
        requiredDVNs[0] = address(dvn);
        SetDefaultUlnConfigParam[] memory params = new SetDefaultUlnConfigParam[](1);
        params[0] = SetDefaultUlnConfigParam({
            eid: _srcEid,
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

    function _srcConfigs(
        IFdcVerifierDVN.SrcConfig memory _config
    ) internal pure returns (IFdcVerifierDVN.SrcConfig[] memory configs) {
        configs = new IFdcVerifierDVN.SrcConfig[](1);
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

    /// @dev The stable fixture at a proof depth.
    function _sizedProof(
        uint256 _proofDepth
    )
        internal view
        returns (IEVMTransaction.Proof memory proof)
    {
        proof = _proofForNonce(NONCE, REQ_CONFS);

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
        IEVMTransaction.Event[] memory events = new IEVMTransaction.Event[](1);
        bytes32[] memory topics = new bytes32[](1);
        topics[0] = JOB_ASSIGNED_SIG_T;
        events[0] = IEVMTransaction.Event({
            logIndex: LOG_INDEX,
            emitterAddress: SRC_DVN,
            topics: topics,
            // The log is the send's: a deeper re-proof changes only the request.
            data: abi.encode(_headerForNonce(_nonce), _payloadHash(), uint64(REQ_CONFS)),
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
                sourceId: FDC_SOURCE_ID,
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
                    // FDC's default when provideInput is false.
                    input: hex"00",
                    status: 1,
                    events: events
                })
            })
        });
    }
}
