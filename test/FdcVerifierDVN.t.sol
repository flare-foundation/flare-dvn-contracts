// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {Test} from "forge-std/Test.sol";

import {FdcVerifierDVN} from "../contracts/FdcVerifierDVN.sol";
import {IFdcVerifierDVN} from "../contracts/userInterfaces/IFdcVerifierDVN.sol";
import {IEVMTransaction} from "flare-periphery/src/coston2/IEVMTransaction.sol";
import {MockRelay} from "./utils/MockRelay.sol";
import {MockReceiveUln302} from "./utils/MockReceiveUln302.sol";

contract FdcVerifierDVNTest is Test {
    // Deployment parameters.
    address private constant SOURCE_ENDPOINT = address(0xE7D0);
    bytes32 private constant EXPECTED_SOURCE_ID = bytes32("testSRC");
    uint32 private constant SRC_EID = 101;
    uint32 private constant DST_EID = 202;
    uint16 private constant REQ_CONFS = 2;

    // Packet field fixtures.
    uint64 private constant NONCE = 7;
    bytes32 private constant SENDER = keccak256("sender");
    bytes32 private constant RECEIVER = keccak256("receiver");
    bytes32 private constant GUID = keccak256("guid");
    uint32 private constant LOG_INDEX = 5;
    address private constant SEND_LIB = address(0x5EDB);
    uint64 private constant VOTING_ROUND = 999;

    FdcVerifierDVN private dvn;
    MockRelay private relay;
    MockReceiveUln302 private uln;

    // Mirror of the contract event so vm.expectEmit can match it.
    event Verified(
        bytes32 indexed packetKey,
        uint64 indexed fdcVotingRound,
        bytes32 indexed receiver,
        uint32 srcEid,
        uint32 dstEid,
        bytes32 sender,
        uint64 nonce,
        bytes32 payloadHash
    );

    function setUp() public {
        relay = new MockRelay();
        uln = new MockReceiveUln302();
        dvn = new FdcVerifierDVN(
            address(relay),
            address(uln),
            SOURCE_ENDPOINT,
            EXPECTED_SOURCE_ID,
            SRC_EID,
            DST_EID,
            REQ_CONFS
        );
    }

    // ── Constructor ─────────────────────────────────────────────────────────

    function testConstructorSetsImmutables() public view {
        assertEq(address(dvn.relay()), address(relay));
        assertEq(dvn.receiveUln302(), address(uln));
        assertEq(dvn.sourceEndpointV2(), SOURCE_ENDPOINT);
        assertEq(dvn.expectedSourceId(), EXPECTED_SOURCE_ID);
        assertEq(dvn.sourceEid(), SRC_EID);
        assertEq(dvn.destinationEid(), DST_EID);
        assertEq(dvn.requiredConfirmations(), REQ_CONFS);
    }

    function testConstructorRevertZeroRelay() public {
        vm.expectRevert(IFdcVerifierDVN.ZeroAddress.selector);
        new FdcVerifierDVN(
            address(0),
            address(uln),
            SOURCE_ENDPOINT,
            EXPECTED_SOURCE_ID,
            SRC_EID,
            DST_EID,
            REQ_CONFS
        );
    }

    function testConstructorRevertZeroReceiveUln() public {
        vm.expectRevert(IFdcVerifierDVN.ZeroAddress.selector);
        new FdcVerifierDVN(
            address(relay),
            address(0),
            SOURCE_ENDPOINT,
            EXPECTED_SOURCE_ID,
            SRC_EID,
            DST_EID,
            REQ_CONFS
        );
    }

    function testConstructorRevertZeroEndpoint() public {
        vm.expectRevert(IFdcVerifierDVN.ZeroAddress.selector);
        new FdcVerifierDVN(
            address(relay),
            address(uln),
            address(0),
            EXPECTED_SOURCE_ID,
            SRC_EID,
            DST_EID,
            REQ_CONFS
        );
    }

    function testConstructorRevertZeroConfirmations() public {
        vm.expectRevert(IFdcVerifierDVN.InvalidConfirmations.selector);
        new FdcVerifierDVN(
            address(relay),
            address(uln),
            SOURCE_ENDPOINT,
            EXPECTED_SOURCE_ID,
            SRC_EID,
            DST_EID,
            0
        );
    }

    // ── Happy path ──────────────────────────────────────────────────────────

    function testVerifyPacketSuccess() public {
        IEVMTransaction.Proof memory proof = _validProof();

        vm.expectEmit(true, true, true, true);
        emit Verified(
            _defaultKey(),
            VOTING_ROUND,
            RECEIVER,
            SRC_EID,
            DST_EID,
            SENDER,
            NONCE,
            _defaultPayloadHash()
        );

        dvn.verifyPacket(proof);

        assertTrue(dvn.isVerified(_defaultKey()), "packet not marked verified");
        assertEq(uln.callCount(), 1, "ReceiveUln302.verify not called once");
        assertEq(uln.lastPayloadHash(), _defaultPayloadHash(), "wrong payloadHash");
        assertEq(uln.lastConfirmations(), uint64(REQ_CONFS), "wrong confirmations");
        assertEq(uln.lastHeader(), _defaultHeader(), "wrong header forwarded");
    }

    function testVerifyPacketForwardsExactRelayFee() public {
        relay.setFee(1 ether);
        vm.deal(address(this), 1 ether);

        dvn.verifyPacket{value: 1 ether}(_validProof());

        assertEq(address(relay).balance, 1 ether, "fee not forwarded");
        assertTrue(dvn.isVerified(_defaultKey()));
    }

    function testVerifyPacketForwardsOverpayment() public {
        relay.setFee(1 ether);
        vm.deal(address(this), 3 ether);

        // msg.value >= fee, and the full value is forwarded to the relay.
        dvn.verifyPacket{value: 3 ether}(_validProof());

        assertEq(address(relay).balance, 3 ether, "overpayment not forwarded");
        assertEq(address(dvn).balance, 0, "value stuck in verifier");
    }

    function testDistinctPacketsBothVerify() public {
        dvn.verifyPacket(_validProof());

        // A second packet differing only by nonce yields a distinct key.
        bytes memory header = _header(1, NONCE + 1, SRC_EID, SENDER, DST_EID, RECEIVER);
        IEVMTransaction.Proof memory proof2 = _proofWithPayload(
            _encodedPayload(header, GUID, _message())
        );
        dvn.verifyPacket(proof2);

        assertEq(uln.callCount(), 2, "second packet not verified");
        assertTrue(dvn.isVerified(_defaultKey()));
        assertTrue(dvn.isVerified(_keyOf(header, _defaultPayloadHash())));
    }

    // ── Fee reverts ─────────────────────────────────────────────────────────

    function testVerifyPacketRevertInsufficientRelayFee() public {
        relay.setFee(1 ether);
        IEVMTransaction.Proof memory proof = _validProof();
        vm.expectRevert(
            abi.encodeWithSelector(
                IFdcVerifierDVN.InsufficientRelayFee.selector,
                1 ether,
                0
            )
        );
        dvn.verifyPacket(proof);
    }

    function testVerifyPacketRevertInvalidProof() public {
        relay.setVerifyReturn(false);
        IEVMTransaction.Proof memory proof = _validProof();
        vm.expectRevert(IFdcVerifierDVN.InvalidProof.selector);
        dvn.verifyPacket(proof);
    }

    // ── Response-envelope reverts ─────────────────────────────────────────────

    function testVerifyPacketRevertWrongAttestationType() public {
        IEVMTransaction.Proof memory proof = _validProof();
        proof.data.attestationType = bytes32("Payment");
        vm.expectRevert(IFdcVerifierDVN.InvalidAttestationType.selector);
        dvn.verifyPacket(proof);
    }

    function testVerifyPacketRevertWrongSourceId() public {
        IEVMTransaction.Proof memory proof = _validProof();
        proof.data.sourceId = bytes32("other");
        vm.expectRevert(IFdcVerifierDVN.WrongSourceId.selector);
        dvn.verifyPacket(proof);
    }

    function testVerifyPacketRevertWrongConfirmations() public {
        IEVMTransaction.Proof memory proof = _validProof();
        proof.data.requestBody.requiredConfirmations = REQ_CONFS + 1;
        vm.expectRevert(IFdcVerifierDVN.WrongConfirmations.selector);
        dvn.verifyPacket(proof);
    }

    function testVerifyPacketRevertListEventsFalse() public {
        IEVMTransaction.Proof memory proof = _validProof();
        proof.data.requestBody.listEvents = false;
        vm.expectRevert(IFdcVerifierDVN.MissingRequestedLog.selector);
        dvn.verifyPacket(proof);
    }

    function testVerifyPacketRevertTooManyRequestedLogs() public {
        IEVMTransaction.Proof memory proof = _validProof();
        uint32[] memory logIndices = new uint32[](2);
        logIndices[0] = LOG_INDEX;
        logIndices[1] = LOG_INDEX + 1;
        proof.data.requestBody.logIndices = logIndices;
        vm.expectRevert(
            abi.encodeWithSelector(
                IFdcVerifierDVN.UnexpectedRequestedLogCount.selector,
                2
            )
        );
        dvn.verifyPacket(proof);
    }

    function testVerifyPacketRevertTransactionFailed() public {
        IEVMTransaction.Proof memory proof = _validProof();
        proof.data.responseBody.status = 0;
        vm.expectRevert(
            abi.encodeWithSelector(IFdcVerifierDVN.TransactionFailed.selector, 0)
        );
        dvn.verifyPacket(proof);
    }

    function testVerifyPacketRevertTooManyReturnedEvents() public {
        IEVMTransaction.Proof memory proof = _validProof();
        IEVMTransaction.Event[] memory events = new IEVMTransaction.Event[](2);
        events[0] = proof.data.responseBody.events[0];
        events[1] = proof.data.responseBody.events[0];
        proof.data.responseBody.events = events;
        vm.expectRevert(
            abi.encodeWithSelector(
                IFdcVerifierDVN.UnexpectedRequestedLogCount.selector,
                2
            )
        );
        dvn.verifyPacket(proof);
    }

    function testVerifyPacketRevertLogIndexMismatch() public {
        IEVMTransaction.Proof memory proof = _validProof();
        proof.data.responseBody.events[0].logIndex = LOG_INDEX + 1;
        vm.expectRevert(IFdcVerifierDVN.MissingRequestedLog.selector);
        dvn.verifyPacket(proof);
    }

    function testVerifyPacketRevertLogRemoved() public {
        IEVMTransaction.Proof memory proof = _validProof();
        proof.data.responseBody.events[0].removed = true;
        vm.expectRevert(IFdcVerifierDVN.LogRemoved.selector);
        dvn.verifyPacket(proof);
    }

    function testVerifyPacketRevertPacketSentLogMissing() public {
        IEVMTransaction.Proof memory proof = _validProof();
        bytes32[] memory topics = new bytes32[](1);
        topics[0] = bytes32("not-packet-sent");
        proof.data.responseBody.events[0].topics = topics;
        vm.expectRevert(IFdcVerifierDVN.PacketSentLogMissing.selector);
        dvn.verifyPacket(proof);
    }

    function testVerifyPacketRevertWrongEmitter() public {
        IEVMTransaction.Proof memory proof = _validProof();
        proof.data.responseBody.events[0].emitterAddress = address(0xBAD);
        vm.expectRevert(
            abi.encodeWithSelector(
                IFdcVerifierDVN.WrongEmitter.selector,
                address(0xBAD)
            )
        );
        dvn.verifyPacket(proof);
    }

    // ── Packet-header reverts ─────────────────────────────────────────────────

    function testVerifyPacketRevertPacketTooShort() public {
        // A 100-byte payload cannot hold header (81) + guid (32).
        IEVMTransaction.Proof memory proof = _proofWithPayload(new bytes(100));
        vm.expectRevert(
            abi.encodeWithSelector(IFdcVerifierDVN.PacketTooShort.selector, 100)
        );
        dvn.verifyPacket(proof);
    }

    function testVerifyPacketRevertWrongPacketVersion() public {
        bytes memory header = _header(2, NONCE, SRC_EID, SENDER, DST_EID, RECEIVER);
        IEVMTransaction.Proof memory proof = _proofWithPayload(
            _encodedPayload(header, GUID, _message())
        );
        vm.expectRevert(
            abi.encodeWithSelector(IFdcVerifierDVN.WrongPacketVersion.selector, 2)
        );
        dvn.verifyPacket(proof);
    }

    function testVerifyPacketRevertWrongPacketSourceEid() public {
        bytes memory header = _header(1, NONCE, SRC_EID + 1, SENDER, DST_EID, RECEIVER);
        IEVMTransaction.Proof memory proof = _proofWithPayload(
            _encodedPayload(header, GUID, _message())
        );
        vm.expectRevert(
            abi.encodeWithSelector(
                IFdcVerifierDVN.WrongPacketSourceEid.selector,
                SRC_EID + 1
            )
        );
        dvn.verifyPacket(proof);
    }

    function testVerifyPacketRevertWrongPacketDestinationEid() public {
        bytes memory header = _header(1, NONCE, SRC_EID, SENDER, DST_EID + 1, RECEIVER);
        IEVMTransaction.Proof memory proof = _proofWithPayload(
            _encodedPayload(header, GUID, _message())
        );
        vm.expectRevert(
            abi.encodeWithSelector(
                IFdcVerifierDVN.WrongPacketDestinationEid.selector,
                DST_EID + 1
            )
        );
        dvn.verifyPacket(proof);
    }

    function testVerifyPacketReverifySucceeds() public {
        // Duplicates must not revert: ULN's verify is idempotent per DVN, and a
        // packet must stay re-verifiable after EndpointV2 recovery (nilify)
        // deletes the DVN votes on commitVerification.
        IEVMTransaction.Proof memory proof = _validProof();
        dvn.verifyPacket(proof);
        dvn.verifyPacket(proof);

        assertEq(uln.callCount(), 2, "re-verify not forwarded to ULN");
        assertEq(uln.lastPayloadHash(), _defaultPayloadHash());
        assertTrue(dvn.isVerified(_defaultKey()));
    }

    // ── Views ─────────────────────────────────────────────────────────────────

    function testRootAvailable() public {
        relay.setFinalized(true);
        assertTrue(dvn.rootAvailable(1));
        relay.setFinalized(false);
        assertFalse(dvn.rootAvailable(1));
    }

    // ── Fuzz ────────────────────────────────────────────────────────────────

    function testFuzzVerifyPacketParsesHeader(
        uint64 _nonce,
        bytes32 _sender,
        bytes32 _receiver
    )
        public
    {
        bytes memory header = _header(1, _nonce, SRC_EID, _sender, DST_EID, _receiver);
        bytes32 payloadHash = _payloadHashOf(GUID, _message());
        bytes32 key = _keyOf(header, payloadHash);

        vm.expectEmit(true, true, true, true);
        emit Verified(
            key,
            VOTING_ROUND,
            _receiver,
            SRC_EID,
            DST_EID,
            _sender,
            _nonce,
            payloadHash
        );

        dvn.verifyPacket(_proofWithPayload(_encodedPayload(header, GUID, _message())));

        assertTrue(dvn.isVerified(key));
        assertEq(uln.lastPayloadHash(), payloadHash);
    }

    function testFuzzVerifyPacketForwardsFee(uint96 _fee, uint96 _extra) public {
        relay.setFee(_fee);
        uint256 value = uint256(_fee) + uint256(_extra);
        vm.deal(address(this), value);

        dvn.verifyPacket{value: value}(_validProof());

        assertEq(address(relay).balance, value);
        assertEq(address(dvn).balance, 0);
    }

    // ── Helpers ───────────────────────────────────────────────────────────────

    /// @dev A fully valid proof for the default packet.
    function _validProof() internal view returns (IEVMTransaction.Proof memory) {
        return _proofWithPayload(_encodedPayload(_defaultHeader(), GUID, _message()));
    }

    /// @dev Wraps an arbitrary encoded payload in an otherwise-valid proof: one
    ///      PacketSent event emitted by the source Endpoint, matching logIndex.
    function _proofWithPayload(
        bytes memory _payload
    )
        internal view
        returns (IEVMTransaction.Proof memory proof)
    {
        IEVMTransaction.Event[] memory events = new IEVMTransaction.Event[](1);
        bytes32[] memory topics = new bytes32[](1);
        topics[0] = dvn.PACKET_SENT_SIG();
        events[0] = IEVMTransaction.Event({
            logIndex: LOG_INDEX,
            emitterAddress: SOURCE_ENDPOINT,
            topics: topics,
            data: abi.encode(_payload, bytes(""), SEND_LIB),
            removed: false
        });

        uint32[] memory logIndices = new uint32[](1);
        logIndices[0] = LOG_INDEX;

        proof = IEVMTransaction.Proof({
            merkleProof: new bytes32[](0),
            data: IEVMTransaction.Response({
                attestationType: dvn.EVM_TRANSACTION_ATTESTATION_TYPE(),
                sourceId: EXPECTED_SOURCE_ID,
                votingRound: VOTING_ROUND,
                lowestUsedTimestamp: 0,
                requestBody: IEVMTransaction.RequestBody({
                    transactionHash: bytes32("tx"),
                    requiredConfirmations: REQ_CONFS,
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

    function _message() internal pure returns (bytes memory) {
        return abi.encode(address(0xB0B), uint256(1e18));
    }

    /// @dev The 81-byte LayerZero packet header per the PacketV1Codec layout.
    function _header(
        uint8 _version,
        uint64 _nonce,
        uint32 _srcEid,
        bytes32 _sender,
        uint32 _dstEid,
        bytes32 _receiver
    )
        internal pure
        returns (bytes memory)
    {
        return
            abi.encodePacked(
                _version,
                _nonce,
                _srcEid,
                _sender,
                _dstEid,
                _receiver
            );
    }

    function _defaultHeader() internal pure returns (bytes memory) {
        return _header(1, NONCE, SRC_EID, SENDER, DST_EID, RECEIVER);
    }

    function _encodedPayload(
        bytes memory _packetHeader,
        bytes32 _guid,
        bytes memory _msg
    )
        internal pure
        returns (bytes memory)
    {
        return abi.encodePacked(_packetHeader, _guid, _msg);
    }

    function _payloadHashOf(
        bytes32 _guid,
        bytes memory _msg
    )
        internal pure
        returns (bytes32)
    {
        return keccak256(abi.encodePacked(_guid, _msg));
    }

    function _defaultPayloadHash() internal pure returns (bytes32) {
        return _payloadHashOf(GUID, _message());
    }

    function _keyOf(
        bytes memory _packetHeader,
        bytes32 _payloadHash
    )
        internal pure
        returns (bytes32)
    {
        return keccak256(abi.encode(keccak256(_packetHeader), _payloadHash));
    }

    function _defaultKey() internal pure returns (bytes32) {
        return _keyOf(_defaultHeader(), _defaultPayloadHash());
    }
}
