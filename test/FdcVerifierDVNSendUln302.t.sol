// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";

import {FdcVerifierDVN} from "../contracts/dvn/implementation/FdcVerifierDVN.sol";
import {FdcVerifierDVNProxy} from "../contracts/dvn/implementation/FdcVerifierDVNProxy.sol";
import {IFdcVerifierDVN} from "../contracts/userInterfaces/IFdcVerifierDVN.sol";
import {IEVMTransaction} from "flare-periphery/src/flare/IEVMTransaction.sol";
import {EndpointV2} from "@layerzerolabs/lz-evm-protocol-v2/contracts/EndpointV2.sol";
import {EndpointV2Alt} from "@layerzerolabs/lz-evm-protocol-v2/contracts/EndpointV2Alt.sol";
import {
    MessagingParams,
    MessagingFee,
    Origin
} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {ReceiveUln302} from "@layerzerolabs/lz-evm-messagelib-v2/contracts/uln/uln302/ReceiveUln302.sol";
import {
    UlnBase,
    UlnConfig,
    SetDefaultUlnConfigParam
} from "@layerzerolabs/lz-evm-messagelib-v2/contracts/uln/UlnBase.sol";
import {SendLibBaseE2} from "@layerzerolabs/lz-evm-messagelib-v2/contracts/SendLibBaseE2.sol";
import {
    ExecutorConfig,
    SetDefaultExecutorConfigParam
} from "@layerzerolabs/lz-evm-messagelib-v2/contracts/SendLibBase.sol";
import {MockRelay} from "./utils/MockRelay.sol";
import {MockOApp} from "./utils/MockOApp.sol";
import {FlatFeeLib} from "./utils/FlatFeeLib.sol";
import {ExecutorStub} from "./utils/ExecutorStub.sol";
import {TreasuryStub} from "./utils/TreasuryStub.sol";
import {MockToken} from "./utils/MockToken.sol";
import {ReplyingOApp} from "./utils/ReplyingOApp.sol";

/**
 * @title FdcVerifierDVNSendUln302Test
 * @notice Drives LayerZero's own `SendUln302`, deployed from the compiled
 *         artifact its package ships (its source needs `solidity-bytes-utils`,
 *         which this repo does not depend on), through the real `EndpointV2`
 *         and `EndpointV2Alt` into `assignJob`, and proves the logged job
 *         through to delivery.
 */
contract FdcVerifierDVNSendUln302Test is Test {
    struct Stack {
        EndpointV2 endpoint;
        FdcVerifierDVN dvn;
        FlatFeeLib feeLib;
        address sendUln;
        ReceiveUln302 uln;
        ExecutorStub executor;
        MockOApp oapp;
    }

    uint32 private constant EID = 202;
    bytes32 private constant FDC_SOURCE_ID = bytes32("testSRC");
    bytes32 private constant JOB_ASSIGNED_SIG_T = keccak256("JobAssigned(bytes,bytes32,uint64)");
    bytes32 private constant PACKET_SENT_SIG_T = keccak256("PacketSent(bytes,bytes,address)");
    uint64 private constant SEND_CONFS = 15;
    uint32 private constant LOG_INDEX = 5;
    string private constant SEND_ULN_302_ARTIFACT = "dependencies/@layerzerolabs-lz-evm-messagelib-v2-3.0.159/"
        "artifacts/contracts/uln/uln302/SendUln302.sol/SendUln302.json";

    receive() external payable {}

    // Called through `this`, so both sends share one transaction under
    // isolation.
    function sendBoth(
        EndpointV2 _endpoint,
        MessagingParams calldata _first,
        MessagingParams calldata _second
    )
        external
    {
        // solhint-disable-next-line check-send-result
        _endpoint.send{value: 1 ether}(_first, address(this));
        // solhint-disable-next-line check-send-result, multiple-sends
        _endpoint.send{value: 1 ether}(_second, address(this));
    }

    function testASendThroughSendUln302Delivers() public {
        Stack memory s = _stack(new EndpointV2(EID, address(this)));
        MessagingParams memory params = MessagingParams(EID, _b32(address(s.oapp)), _message(), _options(), false);

        MessagingFee memory fee = s.endpoint.quote(params, address(this));
        assertEq(fee.nativeFee, s.executor.FEE() + s.feeLib.FEE(), "quote is not the executor's and the DVN's");

        vm.recordLogs();
        // EndpointV2.send, not address.send.
        // solhint-disable-next-line check-send-result
        s.endpoint.send{value: fee.nativeFee + 3}(params, address(this));
        Vm.Log[] memory logs = vm.getRecordedLogs();

        (bytes memory header, bytes32 payloadHash, Vm.Log memory job) = _jobMatchingPacketSent(logs, s);
        uint256 accrued = SendLibBaseE2(payable(s.sendUln)).fees(address(s.dvn));
        assertEq(accrued, s.feeLib.FEE(), "DVN fee not accrued in the library");

        // The destination proves the log exactly as logged, commits, executes.
        s.dvn.verifyPacket(_proofOf(job));
        s.uln.commitVerification(header, payloadHash);
        s.endpoint.lzReceive(
            Origin(EID, _b32(address(this)), 1), address(s.oapp), _guid(logs, address(s.endpoint)), _message(), ""
        );
        assertEq(s.oapp.lastMessage(), _message(), "the job logged through SendUln302 did not deliver");
    }

    function testBatchedSendsAndPaddedOptionsLogFixedSizeJobs() public {
        Stack memory s = _stack(new EndpointV2(EID, address(this)));
        bytes32 receiver = _b32(address(s.oapp));

        // A 9,000-byte message and 200 executor lzReceive options.
        bytes memory bigMessage = new bytes(9000);
        bytes memory paddedOptions = hex"0003";
        for (uint256 i = 0; i < 200; i++) {
            paddedOptions = abi.encodePacked(paddedOptions, uint8(1), uint16(17), uint8(1), uint128(200_000));
        }

        vm.recordLogs();
        this.sendBoth(
            s.endpoint,
            MessagingParams(EID, receiver, _message(), _options(), false),
            MessagingParams(EID, receiver, bigMessage, paddedOptions, false)
        );
        Vm.Log[] memory logs = vm.getRecordedLogs();

        uint256 jobs;
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].emitter == address(s.dvn) && logs[i].topics[0] == JOB_ASSIGNED_SIG_T) {
                jobs++;
                assertEq(logs[i].data.length, 224, "job log grew with the message or options");
                (bytes memory header, , ) = abi.decode(logs[i].data, (bytes, bytes32, uint64));
                assertEq(uint64(bytes8(_slice(header, 1, 8))), jobs, "nonce out of order");
            }
        }
        assertEq(jobs, 2, "not one job per send");
    }

    function testAnAltEndpointSendAccruesInItsToken() public {
        MockToken alt = new MockToken();
        Stack memory s = _stack(EndpointV2(address(new EndpointV2Alt(EID, address(this), address(alt)))));
        MessagingParams memory params = MessagingParams(EID, _b32(address(s.oapp)), _message(), _options(), false);

        MessagingFee memory fee = s.endpoint.quote(params, address(this));
        assertTrue(alt.transfer(address(s.endpoint), fee.nativeFee), "fee transfer failed");

        vm.recordLogs();
        // solhint-disable-next-line check-send-result
        s.endpoint.send(params, address(this));
        _jobMatchingPacketSent(vm.getRecordedLogs(), s);

        // The DVN's fee sits in the library in the alt token; withdrawFee pulls it.
        address to = address(0xF00D);
        s.dvn.withdrawFee(s.sendUln, to, s.feeLib.FEE());
        assertEq(alt.balanceOf(to), s.feeLib.FEE(), "withdrawFee did not pay out in the alt token");
    }

    function testASendPayingInLzTokenLogsItsJob() public {
        Stack memory s = _stack(new EndpointV2(EID, address(this)));
        MockToken lz = new MockToken();
        s.endpoint.setLzToken(address(lz));
        TreasuryStub treasury = new TreasuryStub();
        SendLibBaseE2(payable(s.sendUln)).setTreasury(address(treasury));
        MessagingParams memory params = MessagingParams(EID, _b32(address(s.oapp)), _message(), _options(), true);

        MessagingFee memory fee = s.endpoint.quote(params, address(this));
        assertEq(fee.lzTokenFee, treasury.FEE(), "treasury not quoted in LZ token");
        assertTrue(lz.transfer(address(s.endpoint), fee.lzTokenFee), "LZ token transfer failed");

        vm.recordLogs();
        // solhint-disable-next-line check-send-result
        s.endpoint.send{value: fee.nativeFee}(params, address(this));
        _jobMatchingPacketSent(vm.getRecordedLogs(), s);
        assertEq(lz.balanceOf(s.sendUln), treasury.FEE(), "LZ token fee did not reach the library");
    }

    function testReplyFromLzReceiveLogsItsOwnJob() public {
        Stack memory s = _stack(new EndpointV2(EID, address(this)));
        ReplyingOApp replier = new ReplyingOApp(s.endpoint, EID, _b32(address(s.oapp)), _options());
        vm.deal(address(replier), 1 ether);

        vm.recordLogs();
        // solhint-disable-next-line check-send-result
        s.endpoint.send{value: 1 ether}(
            MessagingParams(EID, _b32(address(replier)), _message(), _options(), false), address(this)
        );
        Vm.Log[] memory logs = vm.getRecordedLogs();
        (bytes memory header, bytes32 payloadHash, Vm.Log memory job) = _jobMatchingPacketSent(logs, s);
        s.dvn.verifyPacket(_proofOf(job));
        s.uln.commitVerification(header, payloadHash);

        vm.recordLogs();
        s.endpoint.lzReceive(
            Origin(EID, _b32(address(this)), 1), address(replier), _guid(logs, address(s.endpoint)), _message(), ""
        );
        (bytes memory replyHeader, , ) = _jobMatchingPacketSent(vm.getRecordedLogs(), s);
        assertEq(bytes32(_slice(replyHeader, 13, 32)), _b32(address(replier)), "reply job names another sender");
    }

    function testALibraryFlippedMidSendRevertsThatSend() public {
        // The OApp's own delegate moves its send library after the executor
        // is paid and before this DVN is: the job no longer matches the send.
        Stack memory s = _stack(new EndpointV2(EID, address(this)));
        s.endpoint.setDelegate(address(s.executor));
        s.executor.armFlip(s.endpoint, address(this), EID, s.endpoint.blockedLibrary());

        vm.expectRevert(IFdcVerifierDVN.JobMismatchesSend.selector);
        // solhint-disable-next-line check-send-result
        s.endpoint.send{value: 1 ether}(
            MessagingParams(EID, _b32(address(s.oapp)), _message(), _options(), false), address(this)
        );
    }

    // ── helpers ──────────────────────────────────────────────────────────────

    // One chain looping back to itself: the proxy is its own source, as the
    // one-address mesh makes usual.
    function _stack(
        EndpointV2 _endpoint
    )
        private
        returns (Stack memory s)
    {
        s.endpoint = _endpoint;
        s.oapp = new MockOApp();
        s.executor = new ExecutorStub();
        s.uln = new ReceiveUln302(address(_endpoint));
        s.feeLib = new FlatFeeLib();
        s.dvn = FdcVerifierDVN(
            address(
                new FdcVerifierDVNProxy(
                    address(new FdcVerifierDVN(address(_endpoint))),
                    address(new MockRelay()),
                    address(s.uln),
                    EID,
                    address(this),
                    address(s.feeLib),
                    new address[](0)
                )
            )
        );
        s.sendUln = _deploySendUln302(address(_endpoint));
        address[] memory libs = new address[](1);
        libs[0] = s.sendUln;
        s.dvn.addMessageLibs(libs);

        address[] memory required = new address[](1);
        required[0] = address(s.dvn);
        SetDefaultUlnConfigParam[] memory uln = new SetDefaultUlnConfigParam[](1);
        uln[0] = SetDefaultUlnConfigParam({
            eid: EID,
            config: UlnConfig({
                confirmations: SEND_CONFS,
                requiredDVNCount: 1,
                optionalDVNCount: 0,
                optionalDVNThreshold: 0,
                requiredDVNs: required,
                optionalDVNs: new address[](0)
            })
        });
        UlnBase(s.sendUln).setDefaultUlnConfigs(uln);
        s.uln.setDefaultUlnConfigs(uln);

        SetDefaultExecutorConfigParam[] memory exec = new SetDefaultExecutorConfigParam[](1);
        exec[0] = SetDefaultExecutorConfigParam(EID, ExecutorConfig(10_000, address(s.executor)));
        SendLibBaseE2(payable(s.sendUln)).setDefaultExecutorConfigs(exec);

        _endpoint.registerLibrary(s.sendUln);
        _endpoint.registerLibrary(address(s.uln));
        _endpoint.setDefaultSendLibrary(EID, s.sendUln);
        _endpoint.setDefaultReceiveLibrary(EID, address(s.uln), 0);

        uint32[] memory eids = new uint32[](1);
        eids[0] = EID;
        IFdcVerifierDVN.SrcConfig[] memory configs = new IFdcVerifierDVN.SrcConfig[](1);
        configs[0] = IFdcVerifierDVN.SrcConfig({
            fdcSourceId: FDC_SOURCE_ID,
            srcDvn: address(s.dvn),
            requiredConfirmations: 2
        });
        s.dvn.setSrcConfigs(eids, configs);
    }

    function _deploySendUln302(
        address _endpoint
    )
        private
        returns (address lib)
    {
        bytes memory code = abi.encodePacked(
            vm.parseJsonBytes(vm.readFile(SEND_ULN_302_ARTIFACT), ".bytecode"),
            abi.encode(_endpoint, uint256(200_000), uint256(100_000))
        );
        // Creation from raw bytecode; the source does not compile here.
        // solhint-disable-next-line no-inline-assembly
        assembly {
            lib := create(0, add(code, 0x20), mload(code))
        }
        require(lib != address(0), "SendUln302 deploy failed");
    }

    // Exactly one job from the DVN, naming the header and payload hash of the
    // packet the Endpoint emitted in PacketSent.
    function _jobMatchingPacketSent(
        Vm.Log[] memory _logs,
        Stack memory _s
    )
        private pure
        returns (bytes memory header, bytes32 payloadHash, Vm.Log memory job)
    {
        uint256 found;
        bytes memory packet;
        for (uint256 i = 0; i < _logs.length; i++) {
            if (_logs[i].emitter == address(_s.dvn) && _logs[i].topics[0] == JOB_ASSIGNED_SIG_T) {
                job = _logs[i];
                found++;
            }
            if (_logs[i].emitter == address(_s.endpoint) && _logs[i].topics[0] == PACKET_SENT_SIG_T) {
                (packet, , ) = abi.decode(_logs[i].data, (bytes, bytes, address));
            }
        }
        assertEq(found, 1, "not exactly one job logged");
        assertEq(job.data.length, 224, "job log is not fixed-size");
        uint64 confirmations;
        (header, payloadHash, confirmations) = abi.decode(job.data, (bytes, bytes32, uint64));
        assertEq(confirmations, SEND_CONFS, "logged confirmations are not the send config's");
        assertEq(header, _slice(packet, 0, 81), "job header is not PacketSent's");
        assertEq(
            payloadHash, keccak256(_slice(packet, 81, packet.length - 81)), "job payload hash is not PacketSent's"
        );
    }

    function _guid(
        Vm.Log[] memory _logs,
        address _endpoint
    )
        private pure
        returns (bytes32)
    {
        for (uint256 i = 0; i < _logs.length; i++) {
            if (_logs[i].emitter == _endpoint && _logs[i].topics[0] == PACKET_SENT_SIG_T) {
                (bytes memory packet, , ) = abi.decode(_logs[i].data, (bytes, bytes, address));
                return bytes32(_slice(packet, 81, 32));
            }
        }
        revert("no PacketSent");
    }

    function _proofOf(
        Vm.Log memory _job
    )
        private pure
        returns (IEVMTransaction.Proof memory proof)
    {
        IEVMTransaction.Event[] memory events = new IEVMTransaction.Event[](1);
        events[0] = IEVMTransaction.Event({
            logIndex: LOG_INDEX,
            emitterAddress: _job.emitter,
            topics: _job.topics,
            data: _job.data,
            removed: false
        });
        uint32[] memory logIndices = new uint32[](1);
        logIndices[0] = LOG_INDEX;
        proof = IEVMTransaction.Proof({
            merkleProof: new bytes32[](2),
            data: IEVMTransaction.Response({
                attestationType: bytes32("EVMTransaction"),
                sourceId: FDC_SOURCE_ID,
                votingRound: 999,
                lowestUsedTimestamp: 0,
                requestBody: IEVMTransaction.RequestBody({
                    transactionHash: bytes32("tx"),
                    requiredConfirmations: uint16(SEND_CONFS),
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
                    input: hex"00",
                    status: 1,
                    events: events
                })
            })
        });
    }

    function _message() private pure returns (bytes memory) {
        return abi.encode(address(0xB0B), uint256(1e18));
    }

    // Type-3 options: one executor lzReceive option, 200k gas.
    function _options() private pure returns (bytes memory) {
        return abi.encodePacked(uint16(3), uint8(1), uint16(17), uint8(1), uint128(200_000));
    }

    function _b32(address _addr) private pure returns (bytes32) {
        return bytes32(uint256(uint160(_addr)));
    }

    function _slice(
        bytes memory _data,
        uint256 _start,
        uint256 _length
    )
        private pure
        returns (bytes memory out)
    {
        out = new bytes(_length);
        for (uint256 i = 0; i < _length; i++) {
            out[i] = _data[_start + i];
        }
    }
}
