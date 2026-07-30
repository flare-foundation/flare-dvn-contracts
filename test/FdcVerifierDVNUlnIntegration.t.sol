// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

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
import {MockRelay} from "./utils/MockRelay.sol";
import {MockOApp} from "./utils/MockOApp.sol";
import {MockFeeLib} from "./utils/MockFeeLib.sol";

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
        dvn.addSourceConfig(
            SRC_EID,
            IFdcVerifierDVN.SourceConfig({
                fdcSourceId: SOURCE_ID,
                sourceEndpointV2: SOURCE_ENDPOINT,
                requiredConfirmations: REQ_CONFS
            })
        );

        // Wire the real LayerZero stack: register the receive library, make it
        // the default for the source EID, and set a default ULN config that
        // requires exactly this DVN.
        endpoint.registerLibrary(address(uln));
        _setDefaultUlnConfirmations(REQ_CONFS);
        endpoint.setDefaultReceiveLibrary(SRC_EID, address(uln), 0);
    }

    // ── Gas budget ────────────────────────────────────────────────────────────

    // What the tracked configs set for verifyGasUnits: the value we bill the
    // destination transaction at, which our own cost must fit.
    uint256 private constant VERIFY_GAS_BUDGET = 450_000;

    // Regression ceiling on the measurement itself, a few percent above what it
    // reports today. VERIFY_GAS_BUDGET alone leaves so much slack that our
    // execution could double and still pass.
    uint256 private constant VERIFY_GAS_CEILING = 215_000;

    function testVerifyPacketGasFitsTheConfiguredBudget() public {
        uint256 before = gasleft();
        dvn.verifyPacket(_validProof());
        uint256 used = before - gasleft();

        // Read the logged number with the mock in mind: MockRelay.verify writes
        // six cold slots the production Relay does not, ~118k of this figure, so
        // it OVERSTATES the real cost. Genuine execution is ~87k, or ~108k with
        // the 21k intrinsic verifyGasUnits also covers.
        // solhint-disable-next-line no-console
        console2.log("verifyPacket gas (mock Relay, real ReceiveUln302):", used);
        assertLt(used, VERIFY_GAS_CEILING, "verifyPacket execution grew");
        assertLt(used, VERIFY_GAS_BUDGET, "verifyPacket no longer fits verifyGasUnits");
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
        dvn.removeSourceConfig(SRC_EID);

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
