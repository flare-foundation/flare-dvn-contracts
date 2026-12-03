// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Test} from "forge-std/Test.sol";

import {FdcVerifierDVN} from "../contracts/dvn/implementation/FdcVerifierDVN.sol";
import {FdcVerifierDVNProxy} from "../contracts/dvn/implementation/FdcVerifierDVNProxy.sol";
import {FdcVerifierUpgradeMock} from "./utils/FdcVerifierUpgradeMock.sol";
import {FdcVerifierNestedMigrationMock} from "./utils/FdcVerifierNestedMigrationMock.sol";
import {FdcVerifierDVNHarness} from "./utils/FdcVerifierDVNHarness.sol";
import {IFdcVerifierDVN} from "../contracts/userInterfaces/IFdcVerifierDVN.sol";
import {IOwnableWithTimelock} from "../contracts/userInterfaces/IOwnableWithTimelock.sol";
import {IPausableWithRoles} from "../contracts/userInterfaces/IPausableWithRoles.sol";
import {IEVMTransaction} from "flare-periphery/src/flare/IEVMTransaction.sol";
import {ILayerZeroDVN} from "@layerzerolabs/lz-evm-messagelib-v2/contracts/uln/interfaces/ILayerZeroDVN.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {MockRelay} from "./utils/MockRelay.sol";
import {MockReceiveUln302} from "./utils/MockReceiveUln302.sol";
import {MockSendLib} from "./utils/MockSendLib.sol";
import {MockFeeLib} from "./utils/MockFeeLib.sol";
import {MockEndpoint} from "./utils/MockEndpoint.sol";

contract FdcVerifierDVNTest is Test {
    // Deployment parameters.
    uint32 private constant LOCAL_EID = 202;

    // Configured source chain.
    address private constant SRC_DVN = address(0xE7D0);
    bytes32 private constant FDC_SOURCE_ID = bytes32("testSRC");
    uint32 private constant SRC_EID = 101;
    uint16 private constant REQ_CONFS = 2;

    // A second source chain for multi-pathway tests.
    address private constant SRC_DVN_B = address(0xE7D1);
    bytes32 private constant FDC_SOURCE_ID_B = bytes32("testSRC2");
    uint32 private constant SRC_EID_B = 303;
    uint16 private constant REQ_CONFS_B = 5;

    // Packet field fixtures.
    uint64 private constant NONCE = 7;
    bytes32 private constant SENDER = keccak256("sender");
    bytes32 private constant RECEIVER = keccak256("receiver");
    bytes32 private constant GUID = keccak256("guid");
    uint32 private constant LOG_INDEX = 5;
    address private constant SEND_LIB = address(0x5EDB);
    // The OApp whose send the unit fixtures' Endpoint reports in progress.
    address private constant JOB_SENDER = address(0xABCD);
    uint64 private constant VOTING_ROUND = 999;

    // Timelock duration used by the timelock tests.
    uint256 private constant TIMELOCK = 1 days;

    // Independent copies of production constants: fixtures must not read
    // them from the contract under test, or a mistyped production constant
    // would follow itself.
    bytes32 private constant JOB_ASSIGNED_SIG_T = keccak256("JobAssigned(bytes,bytes32,uint64)");
    bytes32 private constant EVM_TX_TYPE_T = bytes32("EVMTransaction");
    uint256 private constant FDC_PROTOCOL_ID_T = 200;

    FdcVerifierDVN private dvn;
    FdcVerifierDVN private impl;
    MockRelay private relay;
    MockReceiveUln302 private uln;
    MockSendLib private sendLib;
    MockEndpoint private lzEndpoint;

    // Mirror of the contract event so vm.expectEmit can match it.
    event Verified(
        bytes32 indexed packetKey,
        uint64 indexed fdcVotingRound,
        bytes32 indexed receiver,
        uint32 srcEid,
        uint32 dstEid,
        bytes32 sender,
        uint64 nonce,
        bytes32 payloadHash,
        uint64 provenConfirmations
    );

    function setUp() public {
        relay = new MockRelay();
        uln = new MockReceiveUln302();
        sendLib = new MockSendLib();
        lzEndpoint = new MockEndpoint();
        // A send by JOB_SENDER to SRC_EID through SEND_LIB, mid-flight.
        lzEndpoint.setSendContext(SRC_EID, JOB_SENDER);
        lzEndpoint.setSendLibrary(JOB_SENDER, SRC_EID, SEND_LIB);
        impl = new FdcVerifierDVN(address(lzEndpoint));
        dvn = FdcVerifierDVN(
            address(
                new FdcVerifierDVNProxy(
                    address(impl), address(relay), address(uln), LOCAL_EID, address(this),
                    address(new MockFeeLib()), new address[](0)
                )
            )
        );
        dvn.setSrcConfigs(_eids(SRC_EID), _srcConfigs(_srcConfig()));
    }

    // ── Initialization (via proxy) ────────────────────────────────────────────

    function testInitializeSetsState() public view {
        assertEq(address(dvn.relay()), address(relay));
        assertEq(dvn.receiveUln302(), address(uln));
        assertEq(dvn.localEid(), LOCAL_EID);
        assertEq(dvn.owner(), address(this));
        assertEq(dvn.endpoint(), address(lzEndpoint), "endpoint not read through the proxy");
    }

    function testConstructorRevertZeroEndpoint() public {
        vm.expectRevert(IFdcVerifierDVN.ZeroAddress.selector);
        new FdcVerifierDVN(address(0));
    }

    function testInitializeRevertZeroRelay() public {
        // The fee lib is deployed before the expectation: `new` is a call, and it
        // would otherwise consume the expectRevert instead of the proxy doing so.
        address lib = address(new MockFeeLib());
        vm.expectRevert(IFdcVerifierDVN.ZeroAddress.selector);
        new FdcVerifierDVNProxy(
            address(impl), address(0), address(uln), LOCAL_EID, address(this), lib, new address[](0)
        );
    }

    function testInitializeRevertZeroReceiveUln() public {
        vm.expectRevert(IFdcVerifierDVN.ZeroAddress.selector);
        new FdcVerifierDVNProxy(
            address(impl), address(relay), address(0), LOCAL_EID, address(this), address(0), new address[](0)
        );
    }

    function testInitializeRevertZeroLocalEid() public {
        vm.expectRevert(IFdcVerifierDVN.InvalidEid.selector);
        new FdcVerifierDVNProxy(
            address(impl), address(relay), address(uln), 0, address(this), address(0), new address[](0)
        );
    }

    function testInitializeRevertZeroOwner() public {
        vm.expectRevert(
            abi.encodeWithSelector(Ownable.OwnableInvalidOwner.selector, address(0))
        );
        new FdcVerifierDVNProxy(
            address(impl), address(relay), address(uln), LOCAL_EID, address(0), address(0), new address[](0)
        );
    }

    function testInitializeWiresSendSide() public {
        // The send-side wiring (fee lib + message-lib allowlist) is set at
        // initialization, so a deployment is born configured.
        address[] memory libs = new address[](1);
        libs[0] = address(sendLib);
        FdcVerifierDVN wired = FdcVerifierDVN(
            address(
                new FdcVerifierDVNProxy(
                    address(impl), address(relay), address(uln), LOCAL_EID, address(this),
                    address(0xFEE1), libs
                )
            )
        );
        assertEq(address(wired.feeLib()), address(0xFEE1), "fee lib not wired at initialization");
        assertTrue(wired.isMessageLib(address(sendLib)), "message lib not allowlisted at initialization");
    }

    function testImplementationCannotBeInitialized() public {
        // The implementation disables initializers in its constructor.
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        impl.initialize(address(relay), address(uln), LOCAL_EID, address(this), address(0), new address[](0));
    }

    function testImplementationInitializerLockedAtMax() public {
        // _disableInitializers() locks the version at the maximum, which blocks
        // every initializer and reinitializer — stronger than only proving that
        // initialize() reverts. The validator waives the constructor, so this is
        // the check that the lock actually holds.
        FdcVerifierDVNHarness harness = new FdcVerifierDVNHarness(address(lzEndpoint));
        assertEq(harness.initializedVersion(), type(uint64).max, "implementation not locked at max version");
    }

    function testCannotReinitializeProxy() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        dvn.initialize(address(relay), address(uln), LOCAL_EID, address(this), address(0), new address[](0));
    }

    function testOwnershipTransferOneStep() public {
        // One step by decision: atomic and immediate, unrecoverable if the
        // target is wrong - the deploy pre-flight's owner checks are the
        // guard, not an acceptance step.
        address newOwner = address(0xA11CE);
        dvn.transferOwnership(newOwner);
        assertEq(dvn.owner(), newOwner, "ownership must move in one step");
    }

    function testRenounceOwnershipDisabled() public {
        vm.expectRevert(IOwnableWithTimelock.RenounceDisabled.selector);
        dvn.renounceOwnership();
        assertEq(dvn.owner(), address(this), "owner orphaned");
    }

    function testRenounceOwnershipDisabledForNonOwner() public {
        vm.prank(address(0xBEEF));
        vm.expectRevert(IOwnableWithTimelock.RenounceDisabled.selector);
        dvn.renounceOwnership();
    }

    // ── Source config administration ─────────────────────────────────────────

    function testSetSrcConfigsStoresAndEmits() public {
        IFdcVerifierDVN.SrcConfig memory config = IFdcVerifierDVN.SrcConfig({
            fdcSourceId: FDC_SOURCE_ID_B,
            srcDvn: SRC_DVN_B,
            requiredConfirmations: REQ_CONFS_B
        });

        vm.expectEmit(true, true, true, true);
        emit IFdcVerifierDVN.SrcConfigSet(SRC_EID_B, config);
        dvn.setSrcConfigs(_eids(SRC_EID_B), _srcConfigs(config));

        (bytes32 fdcSourceId, address srcDvn, uint16 confs) = dvn.srcConfigs(SRC_EID_B);
        assertEq(fdcSourceId, FDC_SOURCE_ID_B);
        assertEq(srcDvn, SRC_DVN_B);
        assertEq(confs, REQ_CONFS_B);
    }

    function testSetSrcConfigsOverwritesInPlace() public {
        // Correcting a floor must not need a remove first: that would leave a
        // window where the source verifies nothing.
        IFdcVerifierDVN.SrcConfig memory config = _srcConfig();
        config.requiredConfirmations = REQ_CONFS + 5;

        vm.expectEmit(true, true, true, true);
        emit IFdcVerifierDVN.SrcConfigSet(SRC_EID, config);
        dvn.setSrcConfigs(_eids(SRC_EID), _srcConfigs(config));

        (, , uint16 confs) = dvn.srcConfigs(SRC_EID);
        assertEq(confs, REQ_CONFS + 5, "confirmations not updated in place");
        assertEq(dvn.getConfiguredSrcEids().length, 1, "an upsert must not duplicate the eid");
    }

    function testSetSrcConfigsRevertNonOwner() public {
        vm.prank(address(0xBEEF));
        vm.expectRevert(
            abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(0xBEEF))
        );
        dvn.setSrcConfigs(_eids(SRC_EID_B), _srcConfigs(_srcConfig()));
    }

    function testSetSrcConfigsRevertZeroEid() public {
        vm.expectRevert(IFdcVerifierDVN.InvalidEid.selector);
        dvn.setSrcConfigs(_eids(0), _srcConfigs(_srcConfig()));
    }

    function testSetSrcConfigsRevertZeroFdcSourceId() public {
        IFdcVerifierDVN.SrcConfig memory config = _srcConfig();
        config.fdcSourceId = bytes32(0);
        vm.expectRevert(IFdcVerifierDVN.InvalidSrcConfig.selector);
        dvn.setSrcConfigs(_eids(SRC_EID_B), _srcConfigs(config));
    }

    function testSetSrcConfigsRevertZeroSrcDvn() public {
        IFdcVerifierDVN.SrcConfig memory config = _srcConfig();
        config.srcDvn = address(0);
        vm.expectRevert(IFdcVerifierDVN.ZeroAddress.selector);
        dvn.setSrcConfigs(_eids(SRC_EID_B), _srcConfigs(config));
    }

    function testSetSrcConfigsRevertZeroConfirmations() public {
        IFdcVerifierDVN.SrcConfig memory config = _srcConfig();
        config.requiredConfirmations = 0;
        vm.expectRevert(IFdcVerifierDVN.InvalidConfirmations.selector);
        dvn.setSrcConfigs(_eids(SRC_EID_B), _srcConfigs(config));
    }

    function testRemoveSrcConfigsDeletesAndEmits() public {
        vm.expectEmit(true, true, true, true);
        emit IFdcVerifierDVN.SrcConfigRemoved(SRC_EID);
        dvn.removeSrcConfigs(_eids(SRC_EID));

        (bytes32 fdcSourceId, , ) = dvn.srcConfigs(SRC_EID);
        assertEq(fdcSourceId, bytes32(0), "config not deleted");
    }

    function testRemoveSrcConfigsAllowsReAdd() public {
        dvn.removeSrcConfigs(_eids(SRC_EID));
        dvn.setSrcConfigs(_eids(SRC_EID), _srcConfigs(_srcConfig()));
        dvn.verifyPacket(_validProof());
        assertTrue(_hasVote(_defaultHeader(), _defaultPayloadHash()));
    }

    function testConfiguredSrcEidsMirrorTheConfigs() public {
        // Sources are the trust surface: what this DVN accepts must be
        // readable on-chain, tracking add and remove exactly.
        uint32[] memory eids = dvn.getConfiguredSrcEids();
        assertEq(eids.length, 1, "setUp configures exactly one source");
        assertEq(eids[0], SRC_EID, "the configured eid is missing");

        dvn.setSrcConfigs(_eids(40999), _srcConfigs(_srcConfig()));
        eids = dvn.getConfiguredSrcEids();
        assertEq(eids.length, 2, "the add was not tracked");

        dvn.removeSrcConfigs(_eids(SRC_EID));
        eids = dvn.getConfiguredSrcEids();
        assertEq(eids.length, 1, "remove did not shrink the set");
        assertEq(eids[0], 40999, "the wrong eid was removed");
    }

    function testRemoveSrcConfigsRevertNotConfigured() public {
        vm.expectRevert(
            abi.encodeWithSelector(IFdcVerifierDVN.SrcNotConfigured.selector, SRC_EID_B)
        );
        dvn.removeSrcConfigs(_eids(SRC_EID_B));
    }

    function testRemoveSrcConfigsRevertNonOwner() public {
        vm.prank(address(0xBEEF));
        vm.expectRevert(
            abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(0xBEEF))
        );
        dvn.removeSrcConfigs(_eids(SRC_EID));
    }

    function testSetSrcConfigsWritesEveryBatchEntry() public {
        uint32[] memory eids = new uint32[](2);
        eids[0] = SRC_EID_B;
        eids[1] = 40999;
        IFdcVerifierDVN.SrcConfig[] memory configs = new IFdcVerifierDVN.SrcConfig[](2);
        configs[0] = _srcConfig();
        configs[1] = _srcConfig();
        configs[1].requiredConfirmations = REQ_CONFS_B;

        vm.expectEmit(true, true, true, true);
        emit IFdcVerifierDVN.SrcConfigSet(eids[0], configs[0]);
        vm.expectEmit(true, true, true, true);
        emit IFdcVerifierDVN.SrcConfigSet(eids[1], configs[1]);
        dvn.setSrcConfigs(eids, configs);

        (bytes32 fdcSourceId, , ) = dvn.srcConfigs(SRC_EID_B);
        (, , uint16 confs) = dvn.srcConfigs(40999);
        assertEq(fdcSourceId, FDC_SOURCE_ID, "first entry not written");
        assertEq(confs, REQ_CONFS_B, "second entry not written");
        assertEq(dvn.getConfiguredSrcEids().length, 3, "both eids must be tracked");
    }

    function testSetSrcConfigsRevertLengthMismatch() public {
        uint32[] memory twoEids = new uint32[](2);
        twoEids[0] = SRC_EID_B;
        twoEids[1] = 40999;
        IFdcVerifierDVN.SrcConfig[] memory twoConfigs = new IFdcVerifierDVN.SrcConfig[](2);
        twoConfigs[0] = _srcConfig();
        twoConfigs[1] = _srcConfig();

        vm.expectRevert(IFdcVerifierDVN.LengthMismatch.selector);
        dvn.setSrcConfigs(twoEids, _srcConfigs(_srcConfig()));

        // The surplus direction is the one only a length check catches: the
        // loop is bounded by the eids, so an extra config would be dropped.
        vm.expectRevert(IFdcVerifierDVN.LengthMismatch.selector);
        dvn.setSrcConfigs(_eids(SRC_EID_B), twoConfigs);
    }

    function testSetSrcConfigsRevertsWholeBatchOnOneBadEntry() public {
        uint32[] memory eids = new uint32[](2);
        eids[0] = SRC_EID_B;
        eids[1] = 0;
        IFdcVerifierDVN.SrcConfig[] memory configs = new IFdcVerifierDVN.SrcConfig[](2);
        configs[0] = _srcConfig();
        configs[1] = _srcConfig();

        vm.expectRevert(IFdcVerifierDVN.InvalidEid.selector);
        dvn.setSrcConfigs(eids, configs);

        (bytes32 fdcSourceId, , ) = dvn.srcConfigs(SRC_EID_B);
        assertEq(fdcSourceId, bytes32(0), "the valid entry must not survive the revert");
    }

    function testSetSrcConfigsRepeatedEidLeavesTheLastInForce() public {
        // Nothing on-chain rejects a repeat now that this is an upsert, so the
        // deploy script is what refuses a duplicated srcEid in the config.
        uint32[] memory eids = new uint32[](2);
        eids[0] = SRC_EID_B;
        eids[1] = SRC_EID_B;
        IFdcVerifierDVN.SrcConfig[] memory configs = new IFdcVerifierDVN.SrcConfig[](2);
        configs[0] = _srcConfig();
        configs[1] = _srcConfig();
        configs[1].requiredConfirmations = REQ_CONFS_B;

        dvn.setSrcConfigs(eids, configs);

        (, , uint16 confs) = dvn.srcConfigs(SRC_EID_B);
        assertEq(confs, REQ_CONFS_B, "the last entry must win");
        assertEq(dvn.getConfiguredSrcEids().length, 2, "the repeat must not duplicate the eid");
    }

    function testRemoveSrcConfigsDeletesEveryBatchEntry() public {
        dvn.setSrcConfigs(_eids(SRC_EID_B), _srcConfigs(_srcConfig()));
        uint32[] memory eids = new uint32[](2);
        eids[0] = SRC_EID;
        eids[1] = SRC_EID_B;

        dvn.removeSrcConfigs(eids);

        assertEq(dvn.getConfiguredSrcEids().length, 0, "both eids must be gone");
    }

    function testRemoveSrcConfigsRevertsWholeBatchOnUnconfigured() public {
        uint32[] memory eids = new uint32[](2);
        eids[0] = SRC_EID;
        eids[1] = SRC_EID_B;

        vm.expectRevert(
            abi.encodeWithSelector(IFdcVerifierDVN.SrcNotConfigured.selector, SRC_EID_B)
        );
        dvn.removeSrcConfigs(eids);

        (bytes32 fdcSourceId, , ) = dvn.srcConfigs(SRC_EID);
        assertEq(fdcSourceId, FDC_SOURCE_ID, "the removable entry must survive the revert");
    }

    // ── Send side: getFee / assignJob ─────────────────────────────────────────

    function testGetFeeRevertZeroQuote() public {
        // A configured fee lib returning zero would sell verification for free.
        // There is no longer an unset-fee-lib state, so this is the remaining way
        // to reach a zero quote and it has to fail closed.
        MockFeeLib(address(dvn.feeLib())).setQuoteZero(true);
        vm.expectRevert(
            abi.encodeWithSelector(IFdcVerifierDVN.ZeroFeeQuoted.selector, SRC_EID)
        );
        dvn.getFee(SRC_EID, REQ_CONFS, address(0xABCD), "");
    }

    function testAssignJobRevertZeroQuote() public {
        // The same guard on the paid path: assignJob must not accept a job the
        // message library will never be charged for.
        dvn.addMessageLibs(_one(SEND_LIB));
        MockFeeLib(address(dvn.feeLib())).setQuoteZero(true);

        vm.prank(SEND_LIB);
        vm.expectRevert(
            abi.encodeWithSelector(IFdcVerifierDVN.ZeroFeeQuoted.selector, SRC_EID)
        );
        dvn.assignJob(_assignJobParam(), "");
    }

    function testAssignJobRevertNotMessageLib() public {
        vm.expectRevert(IFdcVerifierDVN.OnlyMessageLib.selector);
        dvn.assignJob(_assignJobParam(), "");
    }

    function testAssignJobRevertNonZeroValue() public {
        dvn.addMessageLibs(_one(SEND_LIB));
        vm.deal(SEND_LIB, 1 ether);

        vm.prank(SEND_LIB);
        vm.expectRevert(IFdcVerifierDVN.NonZeroValue.selector);
        dvn.assignJob{value: 1 ether}(_assignJobParam(), "");

        assertEq(address(dvn).balance, 0, "value must not be trapped");
    }

    function testAssignJobRevertAfterDisallow() public {
        dvn.addMessageLibs(_one(SEND_LIB));
        dvn.removeMessageLibs(_one(SEND_LIB));

        vm.prank(SEND_LIB);
        vm.expectRevert(IFdcVerifierDVN.OnlyMessageLib.selector);
        dvn.assignJob(_assignJobParam(), "");
    }

    function testQuoteAcceptsMaxProvableConfirmations() public {
        // uint16 max is the most an FDC proof can encode — quoting/assigning
        // at exactly that is fine.
        dvn.getFee(SRC_EID, uint64(type(uint16).max), address(0), "");

        dvn.addMessageLibs(_one(SEND_LIB));
        ILayerZeroDVN.AssignJobParam memory param = _assignJobParam();
        param.confirmations = uint64(type(uint16).max);
        vm.prank(SEND_LIB);
        dvn.assignJob(param, "");
    }

    function testQuoteRevertsAboveMaxProvableConfirmations() public {
        // A requirement above uint16 could never be proven by FDC, so the send
        // side rejects it up front instead of letting the worker buy a doomed
        // proof.
        uint64 tooMany = uint64(type(uint16).max) + 1;

        vm.expectRevert(
            abi.encodeWithSelector(IFdcVerifierDVN.ConfirmationsExceedFdcMax.selector, tooMany)
        );
        dvn.getFee(SRC_EID, tooMany, address(0), "");

        dvn.addMessageLibs(_one(SEND_LIB));
        ILayerZeroDVN.AssignJobParam memory param = _assignJobParam();
        param.confirmations = tooMany;
        vm.prank(SEND_LIB);
        vm.expectRevert(
            abi.encodeWithSelector(IFdcVerifierDVN.ConfirmationsExceedFdcMax.selector, tooMany)
        );
        dvn.assignJob(param, "");
    }

    function testAddRemoveMessageLibs() public {
        vm.expectEmit(true, true, true, true);
        emit IFdcVerifierDVN.MessageLibAdded(SEND_LIB);
        dvn.addMessageLibs(_one(SEND_LIB));
        assertTrue(dvn.isMessageLib(SEND_LIB), "not allowlisted");
        assertEq(dvn.getMessageLibs().length, 1, "getMessageLibs wrong length");
        assertEq(dvn.getMessageLibs()[0], SEND_LIB, "getMessageLibs wrong entry");

        vm.expectRevert(abi.encodeWithSelector(IFdcVerifierDVN.MessageLibAlreadyAdded.selector, SEND_LIB));
        dvn.addMessageLibs(_one(SEND_LIB));

        vm.expectEmit(true, true, true, true);
        emit IFdcVerifierDVN.MessageLibRemoved(SEND_LIB);
        dvn.removeMessageLibs(_one(SEND_LIB));
        assertFalse(dvn.isMessageLib(SEND_LIB), "still allowlisted");
        assertEq(dvn.getMessageLibs().length, 0, "getMessageLibs not empty after remove");

        vm.expectRevert(abi.encodeWithSelector(IFdcVerifierDVN.NotMessageLib.selector, SEND_LIB));
        dvn.removeMessageLibs(_one(SEND_LIB));
    }

    function testAddMessageLibsRevertZeroAddress() public {
        vm.expectRevert(IFdcVerifierDVN.ZeroAddress.selector);
        dvn.addMessageLibs(_one(address(0)));
    }

    function testMessageLibsSetAddRemoveMiddle() public {
        address libA = makeAddr("libA");
        address libB = makeAddr("libB");
        address libC = makeAddr("libC");
        address[] memory three = new address[](3);
        three[0] = libA;
        three[1] = libB;
        three[2] = libC;
        dvn.addMessageLibs(three);
        assertEq(dvn.getMessageLibs().length, 3, "expected 3 libs");

        // Remove the middle one (swap-and-pop); the others remain and enumeration
        // stays correct regardless of order.
        dvn.removeMessageLibs(_one(libB));
        assertTrue(dvn.isMessageLib(libA), "libA dropped");
        assertFalse(dvn.isMessageLib(libB), "libB not removed");
        assertTrue(dvn.isMessageLib(libC), "libC dropped");

        address[] memory remaining = dvn.getMessageLibs();
        assertEq(remaining.length, 2, "expected 2 after removal");
        bool hasA = remaining[0] == libA || remaining[1] == libA;
        bool hasC = remaining[0] == libC || remaining[1] == libC;
        assertTrue(hasA && hasC, "remaining set should be {libA, libC}");
    }

    function testAddMessageLibsRevertNonOwner() public {
        vm.prank(address(0xBEEF));
        vm.expectRevert(
            abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(0xBEEF))
        );
        dvn.addMessageLibs(_one(SEND_LIB));
    }

    function testRemoveMessageLibsRevertNonOwner() public {
        dvn.addMessageLibs(_one(SEND_LIB));
        vm.prank(address(0xBEEF));
        vm.expectRevert(
            abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(0xBEEF))
        );
        dvn.removeMessageLibs(_one(SEND_LIB));
    }

    function testAddMessageLibsBatchIsAtomic() public {
        address libA = makeAddr("libA");
        address[] memory dup = new address[](2);
        dup[0] = libA;
        dup[1] = libA; // duplicate: the second entry reverts the whole batch

        vm.expectRevert(abi.encodeWithSelector(IFdcVerifierDVN.MessageLibAlreadyAdded.selector, libA));
        dvn.addMessageLibs(dup);

        // Atomic: the first (valid) entry is rolled back with the revert.
        assertFalse(dvn.isMessageLib(libA), "batch was not atomic");
        assertEq(dvn.getMessageLibs().length, 0, "set not empty after reverted batch");
    }

    function testWithdrawFeePassthrough() public {
        dvn.addMessageLibs(_one(address(sendLib)));

        vm.expectEmit(true, true, true, true);
        emit IFdcVerifierDVN.FeeWithdrawn(address(sendLib), address(0xFEE), 123);
        dvn.withdrawFee(address(sendLib), address(0xFEE), 123);

        assertEq(sendLib.callCount(), 1);
        assertEq(sendLib.lastTo(), address(0xFEE));
        assertEq(sendLib.lastAmount(), 123);
    }

    function testWithdrawFeeIsTimelocked() public {
        dvn.addMessageLibs(_one(address(sendLib)));
        uint256 start = vm.getBlockTimestamp();
        dvn.setTimelockDuration(TIMELOCK);

        bytes memory encodedCall = abi.encodeCall(dvn.withdrawFee, (address(sendLib), address(0xFEE), 123));
        dvn.withdrawFee(address(sendLib), address(0xFEE), 123);
        assertEq(sendLib.callCount(), 0, "fees moved before the delay");

        vm.warp(start + TIMELOCK);
        dvn.executeTimelockedCall(encodedCall);
        assertEq(sendLib.callCount(), 1, "fees not moved after the delay");
        assertEq(sendLib.lastTo(), address(0xFEE), "recipient changed");
        assertEq(sendLib.lastAmount(), 123, "amount changed");
    }

    function testWithdrawFeeRevertUnknownLib() public {
        vm.expectRevert(IFdcVerifierDVN.OnlyMessageLib.selector);
        dvn.withdrawFee(address(sendLib), address(0xFEE), 123);
    }

    function testWithdrawFeeRevertZeroRecipient() public {
        dvn.addMessageLibs(_one(address(sendLib)));
        vm.expectRevert(IFdcVerifierDVN.ZeroAddress.selector);
        dvn.withdrawFee(address(sendLib), address(0), 123);
    }

    function testWithdrawFeeRevertNonOwner() public {
        dvn.addMessageLibs(_one(address(sendLib)));
        vm.prank(address(0xBEEF));
        vm.expectRevert(
            abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(0xBEEF))
        );
        dvn.withdrawFee(address(sendLib), address(0xFEE), 123);
    }

    // ── Fee lib hook ──────────────────────────────────────────────────────────

    function testSetFeeLibStoresAndEmits() public {
        MockFeeLib lib = new MockFeeLib();

        vm.expectEmit(true, true, true, true);
        emit IFdcVerifierDVN.FeeLibSet(address(lib));
        dvn.setFeeLib(address(lib));
        assertEq(address(dvn.feeLib()), address(lib));
    }

    function testSetFeeLibRejectsZero() public {
        // Clearing it used to make every quote zero, which read as a fail-closed
        // incident lever while being the one action that gives verification away.
        address lib = address(new MockFeeLib());
        dvn.setFeeLib(lib);
        vm.expectRevert(IFdcVerifierDVN.ZeroAddress.selector);
        dvn.setFeeLib(address(0));
        assertEq(address(dvn.feeLib()), lib, "the previous fee lib must survive");
    }

    function testSetFeeLibRevertNonOwner() public {
        vm.prank(address(0xBEEF));
        vm.expectRevert(
            abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(0xBEEF))
        );
        dvn.setFeeLib(address(0xF33));
    }

    function testSetReceiveUln302StoresAndEmits() public {
        MockReceiveUln302 newUln = new MockReceiveUln302();

        vm.expectEmit(true, true, true, true);
        emit IFdcVerifierDVN.ReceiveUln302Set(address(newUln));
        dvn.setReceiveUln302(address(newUln));
        assertEq(dvn.receiveUln302(), address(newUln));
    }

    function testSetReceiveUln302RejectsZero() public {
        // A zero would make every verifyPacket revert with no way back except
        // an upgrade, so the migration setter cannot clear the library.
        address before = dvn.receiveUln302();
        vm.expectRevert(IFdcVerifierDVN.ZeroAddress.selector);
        dvn.setReceiveUln302(address(0));
        assertEq(dvn.receiveUln302(), before, "the previous receive library must survive");
    }

    function testSetReceiveUln302RevertNonOwner() public {
        vm.prank(address(0xBEEF));
        vm.expectRevert(
            abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(0xBEEF))
        );
        dvn.setReceiveUln302(address(0xF33));
    }

    function testVerifyPacketVotesIntoTheNewReceiveUln302() public {
        // A LayerZero receive-library migration: votes must follow the switch,
        // and the ones already cast stay behind in the old library.
        MockReceiveUln302 newUln = new MockReceiveUln302();
        dvn.setReceiveUln302(address(newUln));

        dvn.verifyPacket(_validProof());

        assertEq(newUln.callCount(), 1, "the vote did not follow the switch");
        assertEq(uln.callCount(), 0, "the old library must not be voted into");
    }

    function testGetFeeDelegatesToFeeLib() public {
        dvn.setFeeLib(address(new MockFeeLib()));

        // The mock echoes a hash of all arguments, proving exact forwarding.
        // Options are necessarily empty: the DVN rejects any other value.
        uint256 expected = uint256(
            keccak256(abi.encode(SRC_EID, uint64(REQ_CONFS), address(0xABCD), bytes("")))
        );
        assertEq(dvn.getFee(SRC_EID, REQ_CONFS, address(0xABCD), ""), expected);
    }

    function testGetFeeRevertWithOptions() public {
        // MockFeeLib prices any options happily, so only the DVN's own guard can
        // fail this - the fee lib's copy is never reached.
        dvn.setFeeLib(address(new MockFeeLib()));

        vm.expectRevert(IFdcVerifierDVN.UnsupportedOptions.selector);
        dvn.getFee(SRC_EID, REQ_CONFS, address(0xABCD), "opt");
    }

    function testAssignJobDelegatesToFeeLib() public {
        dvn.setFeeLib(address(new MockFeeLib()));
        dvn.addMessageLibs(_one(SEND_LIB));

        ILayerZeroDVN.AssignJobParam memory param = _assignJobParam();
        uint256 expected = uint256(
            keccak256(abi.encode(param.dstEid, param.confirmations, param.sender, bytes("")))
        );

        vm.prank(SEND_LIB);
        uint256 fee = dvn.assignJob(param, "");
        assertEq(fee, expected);
    }

    function testAssignJobRevertWithOptions() public {
        // The paid path: a job carrying an instruction this DVN cannot honour
        // must not be sold, whatever the configured fee lib would charge for it.
        dvn.setFeeLib(address(new MockFeeLib()));
        dvn.addMessageLibs(_one(SEND_LIB));

        vm.prank(SEND_LIB);
        vm.expectRevert(IFdcVerifierDVN.UnsupportedOptions.selector);
        dvn.assignJob(_assignJobParam(), "opt");
    }

    function testAssignJobLogsJobAssigned() public {
        dvn.setFeeLib(address(new MockFeeLib()));
        dvn.addMessageLibs(_one(SEND_LIB));
        ILayerZeroDVN.AssignJobParam memory param = _assignJobParam();

        vm.expectEmit(address(dvn));
        emit IFdcVerifierDVN.JobAssigned(param.packetHeader, param.payloadHash, param.confirmations);
        vm.prank(SEND_LIB);
        dvn.assignJob(param, "");
    }

    // ── assignJob: bound to the Endpoint's send ───────────────────────────────

    function testAssignJobRevertOutsideSend() public {
        dvn.addMessageLibs(_one(SEND_LIB));
        lzEndpoint.setSendContext(0, address(0));

        vm.prank(SEND_LIB);
        vm.expectRevert(IFdcVerifierDVN.NotInSend.selector);
        dvn.assignJob(_assignJobParam(), "");
    }

    function testAssignJobRevertHeaderOneByteShort() public {
        dvn.addMessageLibs(_one(SEND_LIB));
        ILayerZeroDVN.AssignJobParam memory param = _assignJobParam();
        param.packetHeader = new bytes(80);

        vm.prank(SEND_LIB);
        vm.expectRevert(abi.encodeWithSelector(IFdcVerifierDVN.WrongPacketHeaderLength.selector, 80));
        dvn.assignJob(param, "");
    }

    function testAssignJobRevertHeaderOneByteLong() public {
        // Every field still reads correctly, so only the exact length rejects it.
        dvn.addMessageLibs(_one(SEND_LIB));
        ILayerZeroDVN.AssignJobParam memory param = _assignJobParam();
        param.packetHeader = abi.encodePacked(param.packetHeader, bytes1(0));

        vm.prank(SEND_LIB);
        vm.expectRevert(abi.encodeWithSelector(IFdcVerifierDVN.WrongPacketHeaderLength.selector, 82));
        dvn.assignJob(param, "");
    }

    function testAssignJobRevertParamSenderNotSending() public {
        ILayerZeroDVN.AssignJobParam memory param = _assignJobParam();
        param.sender = address(0xBEEF);
        _expectJobMismatch(param);
    }

    function testAssignJobRevertParamDstEidNotSendDst() public {
        ILayerZeroDVN.AssignJobParam memory param = _assignJobParam();
        param.dstEid = SRC_EID + 1;
        _expectJobMismatch(param);
    }

    function testAssignJobRevertHeaderSenderDirtyHighBits() public {
        // Same low 20 bytes: only a full-word comparison tells them apart.
        ILayerZeroDVN.AssignJobParam memory param = _assignJobParam();
        bytes32 dirty = bytes32(uint256(uint160(JOB_SENDER)) | (uint256(1) << 255));
        param.packetHeader = _header(1, NONCE, LOCAL_EID, dirty, SRC_EID, RECEIVER);
        _expectJobMismatch(param);
    }

    function testAssignJobRevertHeaderDstEidNotSendDst() public {
        ILayerZeroDVN.AssignJobParam memory param = _assignJobParam();
        param.packetHeader = _header(1, NONCE, LOCAL_EID, _jobSender(), SRC_EID + 1, RECEIVER);
        _expectJobMismatch(param);
    }

    function testAssignJobRevertHeaderWrongVersion() public {
        ILayerZeroDVN.AssignJobParam memory param = _assignJobParam();
        param.packetHeader = _header(2, NONCE, LOCAL_EID, _jobSender(), SRC_EID, RECEIVER);
        _expectJobMismatch(param);
    }

    function testAssignJobRevertHeaderSrcEidNotThisChain() public {
        ILayerZeroDVN.AssignJobParam memory param = _assignJobParam();
        param.packetHeader = _header(1, NONCE, LOCAL_EID + 1, _jobSender(), SRC_EID, RECEIVER);
        _expectJobMismatch(param);
    }

    function testAssignJobRevertCallerNotSelectedLibrary() public {
        // Allowlisted, but not the library this send goes through.
        lzEndpoint.setSendLibrary(JOB_SENDER, SRC_EID, address(0x5EDC));
        _expectJobMismatch(_assignJobParam());
    }

    // ── Timelock ──────────────────────────────────────────────────────────────

    function testTimelockDurationInitiallyZero() public view {
        assertEq(dvn.getTimelockDurationSeconds(), 0);
    }

    function testSetTimelockDurationDirectWhenZero() public {
        // With duration 0 the timelock is off, so the call executes directly.
        dvn.setTimelockDuration(TIMELOCK);
        assertEq(dvn.getTimelockDurationSeconds(), TIMELOCK);
    }

    function testSetTimelockDurationRevertTooLong() public {
        vm.expectRevert(IOwnableWithTimelock.TimelockDurationTooLong.selector);
        dvn.setTimelockDuration(7 days + 1);
    }

    function testSetTimelockDurationRevertNonOwner() public {
        vm.prank(address(0xBEEF));
        vm.expectRevert(
            abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(0xBEEF))
        );
        dvn.setTimelockDuration(TIMELOCK);
    }

    function testSetSrcConfigsRevertNonOwnerWhenTimelockActive() public {
        // With the timelock armed, even queueing must be owner-only.
        dvn.setTimelockDuration(TIMELOCK);
        vm.prank(address(0xBEEF));
        vm.expectRevert(
            abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(0xBEEF))
        );
        dvn.setSrcConfigs(_eids(SRC_EID_B), _srcConfigs(_srcConfig()));
    }

    function testSetTimelockDurationQueuedOnceActive() public {
        dvn.setTimelockDuration(TIMELOCK);

        // Changing the duration is itself timelocked now.
        dvn.setTimelockDuration(2 days);
        assertEq(dvn.getTimelockDurationSeconds(), TIMELOCK, "applied without delay");

        vm.warp(block.timestamp + TIMELOCK);
        dvn.executeTimelockedCall(abi.encodeCall(dvn.setTimelockDuration, (2 days)));
        assertEq(dvn.getTimelockDurationSeconds(), 2 days);
    }

    function testSetSrcConfigsTimelockQueueAndExecute() public {
        dvn.setTimelockDuration(TIMELOCK);
        IFdcVerifierDVN.SrcConfig memory config = IFdcVerifierDVN.SrcConfig({
            fdcSourceId: FDC_SOURCE_ID_B,
            srcDvn: SRC_DVN_B,
            requiredConfirmations: REQ_CONFS_B
        });
        bytes memory encodedCall = abi.encodeCall(dvn.setSrcConfigs, (_eids(SRC_EID_B), _srcConfigs(config)));

        // The owner's call only queues.
        vm.expectEmit(true, true, true, true);
        emit IOwnableWithTimelock.CallTimelocked(
            encodedCall,
            keccak256(encodedCall),
            block.timestamp + TIMELOCK
        );
        dvn.setSrcConfigs(_eids(SRC_EID_B), _srcConfigs(config));

        (bytes32 fdcSourceId, , ) = dvn.srcConfigs(SRC_EID_B);
        assertEq(fdcSourceId, bytes32(0), "config applied without delay");
        assertEq(
            dvn.getExecuteTimelockedCallTimestamp(encodedCall),
            block.timestamp + TIMELOCK
        );

        // After the delay anyone can execute.
        vm.warp(block.timestamp + TIMELOCK);
        vm.expectEmit(true, true, true, true);
        emit IFdcVerifierDVN.SrcConfigSet(SRC_EID_B, config);
        vm.expectEmit(true, true, true, true);
        emit IOwnableWithTimelock.TimelockedCallExecuted(keccak256(encodedCall));
        vm.prank(address(0xD00D));
        dvn.executeTimelockedCall(encodedCall);

        (fdcSourceId, , ) = dvn.srcConfigs(SRC_EID_B);
        assertEq(fdcSourceId, FDC_SOURCE_ID_B, "config not applied after execute");
    }

    function testExecuteTimelockedCallRevertTooEarly() public {
        dvn.setTimelockDuration(TIMELOCK);
        bytes memory encodedCall = abi.encodeCall(
            dvn.setSrcConfigs,
            (_eids(SRC_EID_B), _srcConfigs(_srcConfig()))
        );
        dvn.setSrcConfigs(_eids(SRC_EID_B), _srcConfigs(_srcConfig()));

        vm.warp(block.timestamp + TIMELOCK - 1);
        vm.expectRevert(IOwnableWithTimelock.TimelockNotAllowedYet.selector);
        dvn.executeTimelockedCall(encodedCall);
    }

    function testExecuteTimelockedCallRevertUnknownCall() public {
        vm.expectRevert(IOwnableWithTimelock.TimelockInvalidSelector.selector);
        dvn.executeTimelockedCall(hex"12345678");
    }

    function testExecuteTimelockedCallRevertAlreadyExecuted() public {
        dvn.setTimelockDuration(TIMELOCK);
        bytes memory encodedCall = abi.encodeCall(
            dvn.setSrcConfigs,
            (_eids(SRC_EID_B), _srcConfigs(_srcConfig()))
        );
        dvn.setSrcConfigs(_eids(SRC_EID_B), _srcConfigs(_srcConfig()));

        vm.warp(block.timestamp + TIMELOCK);
        dvn.executeTimelockedCall(encodedCall);
        vm.expectRevert(IOwnableWithTimelock.TimelockInvalidSelector.selector);
        dvn.executeTimelockedCall(encodedCall);
    }

    function testQueueSameCallAgainResetsDelay() public {
        // vm.getBlockTimestamp instead of block.timestamp: under via_ir the
        // optimizer may rematerialize TIMESTAMP reads (constant in a real
        // transaction), which vm.warp violates.
        uint256 start = vm.getBlockTimestamp();
        dvn.setTimelockDuration(TIMELOCK);
        bytes memory encodedCall = abi.encodeCall(
            dvn.setSrcConfigs,
            (_eids(SRC_EID_B), _srcConfigs(_srcConfig()))
        );
        dvn.setSrcConfigs(_eids(SRC_EID_B), _srcConfigs(_srcConfig()));

        // Re-queueing the identical call restarts its delay.
        vm.warp(start + TIMELOCK / 2);
        dvn.setSrcConfigs(_eids(SRC_EID_B), _srcConfigs(_srcConfig()));
        assertEq(dvn.getExecuteTimelockedCallTimestamp(encodedCall), start + TIMELOCK / 2 + TIMELOCK);

        // At the original deadline the restarted delay has not passed yet.
        vm.warp(start + TIMELOCK);
        vm.expectRevert(IOwnableWithTimelock.TimelockNotAllowedYet.selector);
        dvn.executeTimelockedCall(encodedCall);
    }

    function testGetExecuteTimelockedCallTimestampRevertUnknownCall() public {
        vm.expectRevert(IOwnableWithTimelock.TimelockInvalidSelector.selector);
        dvn.getExecuteTimelockedCallTimestamp(hex"12345678");
    }

    function testExecuteTimelockedCallBubblesRevert() public {
        // Validations run at execution time, not at queueing: an invalid
        // config queues cleanly and reverts with the underlying error later.
        dvn.setTimelockDuration(TIMELOCK);
        bytes memory encodedCall = abi.encodeCall(
            dvn.setSrcConfigs,
            (_eids(0), _srcConfigs(_srcConfig()))
        );
        dvn.setSrcConfigs(_eids(0), _srcConfigs(_srcConfig()));

        uint256 eta = block.timestamp + TIMELOCK;
        vm.warp(eta);
        vm.expectRevert(IFdcVerifierDVN.InvalidEid.selector);
        dvn.executeTimelockedCall(encodedCall);
        // EVM atomicity restores the deleted queue entry, so a failed
        // execution leaves the call live rather than consuming it.
        assertEq(
            dvn.getExecuteTimelockedCallTimestamp(encodedCall),
            eta,
            "failed execution consumed the queue entry"
        );
    }

    function testCancelTimelockedCall() public {
        dvn.setTimelockDuration(TIMELOCK);
        bytes memory encodedCall = abi.encodeCall(
            dvn.setSrcConfigs,
            (_eids(SRC_EID_B), _srcConfigs(_srcConfig()))
        );
        dvn.setSrcConfigs(_eids(SRC_EID_B), _srcConfigs(_srcConfig()));

        vm.expectEmit(true, true, true, true);
        emit IOwnableWithTimelock.TimelockedCallCanceled(keccak256(encodedCall));
        dvn.cancelTimelockedCall(encodedCall);

        vm.warp(block.timestamp + TIMELOCK);
        vm.expectRevert(IOwnableWithTimelock.TimelockInvalidSelector.selector);
        dvn.executeTimelockedCall(encodedCall);
    }

    function testCancelTimelockedCallRevertNonOwner() public {
        dvn.setTimelockDuration(TIMELOCK);
        bytes memory encodedCall = abi.encodeCall(
            dvn.setSrcConfigs,
            (_eids(SRC_EID_B), _srcConfigs(_srcConfig()))
        );
        dvn.setSrcConfigs(_eids(SRC_EID_B), _srcConfigs(_srcConfig()));

        vm.prank(address(0xBEEF));
        vm.expectRevert(
            abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(0xBEEF))
        );
        dvn.cancelTimelockedCall(encodedCall);
    }

    function testCancelTimelockedCallRevertUnknownCall() public {
        vm.expectRevert(IOwnableWithTimelock.TimelockInvalidSelector.selector);
        dvn.cancelTimelockedCall(hex"12345678");
    }

    function testRemoveSrcConfigsInstantDespiteTimelock() public {
        // The new-vote stop must act immediately even with the timelock active.
        dvn.setTimelockDuration(TIMELOCK);
        dvn.removeSrcConfigs(_eids(SRC_EID));

        (bytes32 fdcSourceId, , ) = dvn.srcConfigs(SRC_EID);
        assertEq(fdcSourceId, bytes32(0), "remove was delayed");
    }

    function testStaleQueuedAddResurrectsRemovedSource() public {
        // Executable documentation of an ACCEPTED risk (see the incident
        // runbook in docs/operations.md): queue entries have no expiry or
        // config generation, so a matured queued add survives a failed execution
        // (EVM atomicity restores the deleted entry) and can resurrect a
        // just-removed source with no fresh delay or approval. Operators must
        // cancel queued calls for an EID before removing it.
        uint256 start = vm.getBlockTimestamp();
        dvn.setTimelockDuration(TIMELOCK);

        // Queue a config for the EID and let it mature without executing it.
        IFdcVerifierDVN.SrcConfig memory config = IFdcVerifierDVN.SrcConfig({
            fdcSourceId: FDC_SOURCE_ID,
            srcDvn: SRC_DVN,
            requiredConfirmations: REQ_CONFS
        });
        bytes memory encodedCall = abi.encodeCall(dvn.setSrcConfigs, (_eids(SRC_EID), _srcConfigs(config)));
        dvn.setSrcConfigs(_eids(SRC_EID), _srcConfigs(config));
        vm.warp(start + TIMELOCK);
        assertEq(
            dvn.getExecuteTimelockedCallTimestamp(encodedCall),
            start + TIMELOCK,
            "the queued call should still be pending"
        );

        // Incident: the owner removes the source. Anyone then replays the
        // stale queued call and the source is back.
        dvn.removeSrcConfigs(_eids(SRC_EID));
        vm.prank(address(0xBEEF));
        dvn.executeTimelockedCall(encodedCall);

        (bytes32 fdcSourceId, , ) = dvn.srcConfigs(SRC_EID);
        assertEq(fdcSourceId, FDC_SOURCE_ID, "stale queued add did not resurrect the source");
    }

    function testQueuedAddSurvivesOwnershipRotation() public {
        // Queue entries carry no proposer identity: a proposal queued by the
        // previous owner remains executable by anyone after rotation, without
        // the new owner's approval (runbook: cancel queued calls on rotation).
        uint256 start = vm.getBlockTimestamp();
        dvn.setTimelockDuration(TIMELOCK);
        bytes memory encodedCall = abi.encodeCall(
            dvn.setSrcConfigs,
            (_eids(SRC_EID_B), _srcConfigs(_srcConfig()))
        );
        dvn.setSrcConfigs(_eids(SRC_EID_B), _srcConfigs(_srcConfig()));

        address newOwner = address(0xA11CE);
        dvn.transferOwnership(newOwner);

        vm.warp(start + TIMELOCK);
        vm.prank(address(0xBEEF));
        dvn.executeTimelockedCall(encodedCall);

        (bytes32 fdcSourceId, , ) = dvn.srcConfigs(SRC_EID_B);
        assertEq(fdcSourceId, FDC_SOURCE_ID, "inherited proposal not executable after rotation");
    }

    function testSupersededTimelockDurationCallsExecuteInAnyOrder() public {
        // Two matured setTimelockDuration queues stay independently
        // executable in arbitrary order — the superseded one can still be
        // executed last (runbook: cancel superseded queues).
        uint256 start = vm.getBlockTimestamp();
        dvn.setTimelockDuration(TIMELOCK);

        bytes memory toTwoDays = abi.encodeCall(dvn.setTimelockDuration, (2 days));
        bytes memory toThreeDays = abi.encodeCall(dvn.setTimelockDuration, (3 days));
        dvn.setTimelockDuration(2 days); // queues
        dvn.setTimelockDuration(3 days); // queues

        vm.warp(start + TIMELOCK);
        dvn.executeTimelockedCall(toThreeDays);
        assertEq(dvn.getTimelockDurationSeconds(), 3 days);

        // The older, superseded intent still applies afterwards.
        dvn.executeTimelockedCall(toTwoDays);
        assertEq(dvn.getTimelockDurationSeconds(), 2 days, "superseded queue was not executable");
    }

    // ── Upgradeability (UUPS) ─────────────────────────────────────────────────

    function testUpgradeImmediateWhenTimelockOff() public {
        // Timelock duration is 0 by default, so the owner's upgrade applies at
        // once. Proxy storage — config, initialized deployment params, the
        // message-lib set, and the fee lib — must survive.
        dvn.addMessageLibs(_one(SEND_LIB));
        MockFeeLib mockFeeLib = new MockFeeLib();
        dvn.setFeeLib(address(mockFeeLib));

        MockEndpoint nextEndpoint = new MockEndpoint();
        nextEndpoint.setSendContext(SRC_EID, JOB_SENDER);
        nextEndpoint.setSendLibrary(JOB_SENDER, SRC_EID, SEND_LIB);
        address v2 = address(new FdcVerifierUpgradeMock(address(nextEndpoint)));
        dvn.upgradeToAndCall(v2, "");

        assertEq(FdcVerifierUpgradeMock(address(dvn)).version(), 2, "upgrade did not take");
        assertEq(dvn.localEid(), LOCAL_EID, "localEid lost on upgrade");
        (bytes32 fdcSourceId, address srcDvn, uint16 confirmations) = dvn.srcConfigs(SRC_EID);
        assertEq(fdcSourceId, FDC_SOURCE_ID, "source config lost on upgrade");
        assertEq(srcDvn, SRC_DVN, "source DVN lost on upgrade");
        assertEq(confirmations, REQ_CONFS, "source confirmations lost on upgrade");
        assertTrue(dvn.isMessageLib(SEND_LIB), "message lib lost on upgrade");
        assertEq(dvn.getMessageLibs().length, 1, "message-lib set lost on upgrade");
        assertEq(address(dvn.feeLib()), address(mockFeeLib), "fee lib lost on upgrade");
        uint32[] memory eids = dvn.getConfiguredSrcEids();
        assertEq(eids.length, 1, "configured source set lost on upgrade");
        assertEq(eids[0], SRC_EID, "configured source lost on upgrade");
        // The endpoint lives in the new implementation's code, not in storage.
        assertEq(dvn.endpoint(), address(nextEndpoint), "endpoint not read through the upgraded proxy");
        // With the old endpoint out of its send, only the new one can admit this job.
        lzEndpoint.setSendContext(0, address(0));
        vm.prank(SEND_LIB);
        dvn.assignJob(_assignJobParam(), "");
    }

    function testUpgradeIsTimelocked() public {
        address v2 = address(new FdcVerifierUpgradeMock(address(lzEndpoint)));
        uint256 start = vm.getBlockTimestamp();
        dvn.setTimelockDuration(TIMELOCK);

        // Owner's call only queues; the implementation is unchanged.
        bytes memory encodedCall = abi.encodeCall(dvn.upgradeToAndCall, (v2, ""));
        dvn.upgradeToAndCall(v2, "");
        vm.expectRevert(); // version() doesn't exist on V1 yet
        FdcVerifierUpgradeMock(address(dvn)).version();

        // After the delay, anyone executes it and the upgrade lands.
        vm.warp(start + TIMELOCK);
        dvn.executeTimelockedCall(encodedCall);
        assertEq(FdcVerifierUpgradeMock(address(dvn)).version(), 2, "upgrade not applied after delay");
    }

    function testUpgradeRevertNonOwner() public {
        address v2 = address(new FdcVerifierUpgradeMock(address(lzEndpoint)));
        vm.prank(address(0xBEEF));
        vm.expectRevert(
            abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(0xBEEF))
        );
        dvn.upgradeToAndCall(v2, "");
    }

    function testUpgradeExecuteRevertsBeforeDelay() public {
        address v2 = address(new FdcVerifierUpgradeMock(address(lzEndpoint)));
        dvn.setTimelockDuration(TIMELOCK);

        // Owner queues the upgrade; executing it before the delay elapses reverts.
        bytes memory encodedCall = abi.encodeCall(dvn.upgradeToAndCall, (v2, ""));
        dvn.upgradeToAndCall(v2, "");
        vm.expectRevert(IOwnableWithTimelock.TimelockNotAllowedYet.selector);
        dvn.executeTimelockedCall(encodedCall);
    }

    function testUpgradeExecutesOnlyQueuedImplementation() public {
        address queued = address(new FdcVerifierUpgradeMock(address(lzEndpoint)));
        address other = address(new FdcVerifierUpgradeMock(address(lzEndpoint)));
        uint256 start = vm.getBlockTimestamp();
        dvn.setTimelockDuration(TIMELOCK);

        // Queue an upgrade to `queued`, then after the delay try to execute a
        // different implementation. Only the exact queued calldata was recorded,
        // so the substitute reverts and the queued one still applies.
        dvn.upgradeToAndCall(queued, "");
        vm.warp(start + TIMELOCK);

        vm.expectRevert(IOwnableWithTimelock.TimelockInvalidSelector.selector);
        dvn.executeTimelockedCall(abi.encodeCall(dvn.upgradeToAndCall, (other, "")));

        dvn.executeTimelockedCall(abi.encodeCall(dvn.upgradeToAndCall, (queued, "")));
        assertEq(FdcVerifierUpgradeMock(address(dvn)).version(), 2, "queued upgrade did not apply");
    }

    // ── Pausing ───────────────────────────────────────────────────────────────

    function testPauseBlocksVerifyPacket() public {
        dvn.addPausers(_one(address(this)));
        dvn.pause();
        assertTrue(dvn.isPaused(), "not paused");

        // Reverts on the pause guard, before any Relay interaction.
        IEVMTransaction.Proof memory proof = _validProof();
        vm.expectRevert(IPausableWithRoles.IsPaused.selector);
        dvn.verifyPacket(proof);
    }

    function testUnpauseRestoresVerifyPacket() public {
        dvn.addPausers(_one(address(this)));
        dvn.addUnpausers(_one(address(this)));
        dvn.pause();
        dvn.unpause();
        assertFalse(dvn.isPaused(), "still paused");

        dvn.verifyPacket(_validProof());
        assertTrue(_hasVote(_defaultHeader(), _defaultPayloadHash()), "verify did not resume after unpause");
    }

    function testPauseBlocksAssignJob() public {
        // The pause is a mesh-wide kill switch: a paused instance stops taking
        // on obligations, not just stops verifying.
        dvn.addMessageLibs(_one(SEND_LIB));
        dvn.addPausers(_one(address(this)));
        dvn.pause();

        ILayerZeroDVN.AssignJobParam memory param = _assignJobParam();
        vm.prank(SEND_LIB);
        vm.expectRevert(IPausableWithRoles.IsPaused.selector);
        dvn.assignJob(param, "");
    }

    function testPauseBlocksGetFee() public {
        // A quote requested while paused must fail rather than advertise a
        // route the DVN will not sell; without this, quote() would succeed
        // ahead of a send that assignJob rejects while the pause holds.
        dvn.addPausers(_one(address(this)));
        dvn.pause();

        vm.expectRevert(IPausableWithRoles.IsPaused.selector);
        dvn.getFee(SRC_EID, REQ_CONFS, address(0xABCD), "");
    }

    function testUnpauseRestoresAssignJob() public {
        dvn.addMessageLibs(_one(SEND_LIB));
        dvn.addPausers(_one(address(this)));
        dvn.addUnpausers(_one(address(this)));
        dvn.pause();
        dvn.unpause();

        ILayerZeroDVN.AssignJobParam memory param = _assignJobParam();
        vm.prank(SEND_LIB);
        assertGt(dvn.assignJob(param, ""), 0, "assignJob did not resume after unpause");
    }

    function testPauseRevertNonPauser() public {
        vm.expectRevert(abi.encodeWithSelector(IPausableWithRoles.NotPauser.selector, address(this)));
        dvn.pause();
    }

    function testUnpauseRevertNonUnpauser() public {
        dvn.addPausers(_one(address(this)));
        dvn.pause();
        vm.expectRevert(abi.encodeWithSelector(IPausableWithRoles.NotUnpauser.selector, address(this)));
        dvn.unpause();
    }

    function testAddRemovePausers() public {
        address pauser = makeAddr("pauser");
        dvn.addPausers(_one(pauser));
        assertTrue(dvn.isPauser(pauser), "pauser not added");
        assertEq(dvn.getPausers().length, 1, "getPausers wrong length");

        vm.expectRevert(abi.encodeWithSelector(IPausableWithRoles.PauserAlreadyAdded.selector, pauser));
        dvn.addPausers(_one(pauser));

        dvn.removePausers(_one(pauser));
        assertFalse(dvn.isPauser(pauser), "pauser not removed");

        vm.expectRevert(abi.encodeWithSelector(IPausableWithRoles.NotPauser.selector, pauser));
        dvn.removePausers(_one(pauser));
    }

    function testAddPausersRevertNonOwner() public {
        vm.prank(address(0xBEEF));
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(0xBEEF)));
        dvn.addPausers(_one(address(0xBEEF)));
    }

    function testPauseUnpauseImmediateEvenWithTimelock() public {
        // Role management is timelocked (unpauser removal aside), but
        // pause/unpause themselves are not: an incident responder must act
        // without waiting for the delay.
        dvn.addPausers(_one(address(this)));
        dvn.addUnpausers(_one(address(this)));
        dvn.setTimelockDuration(TIMELOCK);

        dvn.pause();
        assertTrue(dvn.isPaused(), "pause was delayed by the timelock");
        dvn.unpause();
        assertFalse(dvn.isPaused(), "unpause was delayed by the timelock");
    }

    function testAddPausersIsTimelocked() public {
        address pauser = makeAddr("pauser");
        uint256 start = vm.getBlockTimestamp();
        dvn.setTimelockDuration(TIMELOCK);

        // Owner's call only queues; the role is not granted yet.
        bytes memory encodedCall = abi.encodeCall(dvn.addPausers, (_one(pauser)));
        dvn.addPausers(_one(pauser));
        assertFalse(dvn.isPauser(pauser), "pauser granted before the delay");

        vm.warp(start + TIMELOCK);
        dvn.executeTimelockedCall(encodedCall);
        assertTrue(dvn.isPauser(pauser), "pauser not granted after the delay");
    }

    function testAddMessageLibsIsTimelocked() public {
        address lib = makeAddr("lateLib");
        uint256 start = vm.getBlockTimestamp();
        dvn.setTimelockDuration(TIMELOCK);

        // Allowlisting a library lets it assign jobs and is a target of
        // withdrawFee, so it is an expansion of trust and waits like one.
        bytes memory encodedCall = abi.encodeCall(dvn.addMessageLibs, (_one(lib)));
        dvn.addMessageLibs(_one(lib));
        assertFalse(dvn.isMessageLib(lib), "library allowed before the delay");

        vm.warp(start + TIMELOCK);
        dvn.executeTimelockedCall(encodedCall);
        assertTrue(dvn.isMessageLib(lib), "library not allowed after the delay");
    }

    function testSetReceiveUln302IsTimelocked() public {
        address newUln = address(new MockReceiveUln302());
        address before = dvn.receiveUln302();
        uint256 start = vm.getBlockTimestamp();
        dvn.setTimelockDuration(TIMELOCK);

        bytes memory encodedCall = abi.encodeCall(dvn.setReceiveUln302, (newUln));
        dvn.setReceiveUln302(newUln);
        assertEq(dvn.receiveUln302(), before, "receive library replaced before the delay");

        vm.warp(start + TIMELOCK);
        dvn.executeTimelockedCall(encodedCall);
        assertEq(dvn.receiveUln302(), newUln, "receive library not replaced after the delay");
    }

    function testSetFeeLibIsTimelocked() public {
        address newLib = address(new MockFeeLib());
        address before = address(dvn.feeLib());
        uint256 start = vm.getBlockTimestamp();
        dvn.setTimelockDuration(TIMELOCK);

        bytes memory encodedCall = abi.encodeCall(dvn.setFeeLib, (newLib));
        dvn.setFeeLib(newLib);
        assertEq(address(dvn.feeLib()), before, "fee lib replaced before the delay");

        vm.warp(start + TIMELOCK);
        dvn.executeTimelockedCall(encodedCall);
        assertEq(address(dvn.feeLib()), newLib, "fee lib not replaced after the delay");
    }

    function testRemovalsStayImmediateWhileTheTimelockIsArmed() public {
        // The reductions are the incident levers: they must not wait behind the
        // same delay that guards the expansions above.
        dvn.addMessageLibs(_one(SEND_LIB));
        dvn.setTimelockDuration(TIMELOCK);

        dvn.removeMessageLibs(_one(SEND_LIB));
        assertFalse(dvn.isMessageLib(SEND_LIB), "removeMessageLibs was delayed");

        dvn.removeSrcConfigs(_eids(SRC_EID));
        (bytes32 fdcSourceId, , ) = dvn.srcConfigs(SRC_EID);
        assertEq(fdcSourceId, bytes32(0), "removeSrcConfigs was delayed");
    }

    function _one(address _account) private pure returns (address[] memory arr) {
        arr = new address[](1);
        arr[0] = _account;
    }

    // ── verifyPacket: happy path ──────────────────────────────────────────────

    function testVerifyPacketSuccess() public {
        IEVMTransaction.Proof memory proof = _validProof();

        vm.expectEmit(true, true, true, true);
        emit Verified(
            _defaultKey(),
            VOTING_ROUND,
            RECEIVER,
            SRC_EID,
            LOCAL_EID,
            SENDER,
            NONCE,
            _defaultPayloadHash(),
            uint64(REQ_CONFS)
        );

        dvn.verifyPacket(proof);

        assertTrue(_hasVote(_defaultHeader(), _defaultPayloadHash()), "vote not stored");
        // The exact tuple forwarded to the Relay: protocol id, round, the
        // leaf over the attested response, and the untouched Merkle proof.
        assertEq(relay.verifyCallCount(), 1, "Relay.verify not called once");
        assertEq(relay.lastProtocolId(), FDC_PROTOCOL_ID_T, "wrong Relay protocol id");
        assertEq(relay.lastVotingRound(), VOTING_ROUND, "wrong voting round forwarded");
        assertEq(relay.lastLeaf(), keccak256(abi.encode(proof.data)), "wrong leaf hashed");
        assertEq(relay.lastProofHash(), keccak256(abi.encode(proof.merkleProof)), "Merkle proof not forwarded");
        assertEq(uln.callCount(), 1, "ReceiveUln302.verify not called once");
        assertEq(uln.lastPayloadHash(), _defaultPayloadHash(), "wrong payloadHash");
        assertEq(uln.lastConfirmations(), uint64(REQ_CONFS), "wrong confirmations");
        assertEq(uln.lastHeader(), _defaultHeader(), "wrong header forwarded");
    }

    function testVerifyPacketSecondSource() public {
        dvn.setSrcConfigs(
            _eids(SRC_EID_B),
            _srcConfigs(IFdcVerifierDVN.SrcConfig({
                fdcSourceId: FDC_SOURCE_ID_B,
                srcDvn: SRC_DVN_B,
                requiredConfirmations: REQ_CONFS_B
            })));

        bytes memory header = _header(1, NONCE, SRC_EID_B, SENDER, LOCAL_EID, RECEIVER);
        IEVMTransaction.Proof memory proof = _proofFor(header, _defaultPayloadHash(),
            FDC_SOURCE_ID_B,
            SRC_DVN_B,
            REQ_CONFS_B
        );

        dvn.verifyPacket(proof);

        assertTrue(_hasVote(header, _defaultPayloadHash()));
        assertEq(uln.lastConfirmations(), uint64(REQ_CONFS_B), "per-source confirmations");
    }

    function testVerifyPacketSendsNoValueToRelay() public {
        dvn.verifyPacket(_validProof());

        assertEq(relay.lastValue(), 0, "value forwarded to Relay");
        assertEq(address(relay).balance, 0, "Relay holds value");
        assertEq(address(dvn).balance, 0, "value stuck in verifier");
        assertTrue(_hasVote(_defaultHeader(), _defaultPayloadHash()));
    }

    function testVerifyPacketRejectsAttachedValue() public {
        // Non-payable: attaching value reverts at the dispatcher, before the
        // Relay or the ULN is reached. The caller is a funded EOA rather than
        // this contract on purpose — a payable implementation would have
        // accepted the value and refunded it successfully here, so a
        // refund-failure revert would not distinguish the two.
        address worker = address(0xBEEF);
        vm.deal(worker, 1 ether);
        bytes memory call_ = abi.encodeCall(IFdcVerifierDVN.verifyPacket, (_validProof()));

        vm.prank(worker);
        // solhint-disable-next-line avoid-low-level-calls
        (bool ok, ) = address(dvn).call{value: 1 ether}(call_);

        assertFalse(ok, "value accepted by a non-payable entry point");
        assertEq(relay.verifyCallCount(), 0, "Relay reached despite attached value");
        assertEq(uln.callCount(), 0, "ULN reached despite attached value");
        assertEq(worker.balance, 1 ether, "caller lost value");
    }

    function testVerifyPacketSucceedsWhileExemptAgainstPostedFee() public {
        // A mirror Relay posts a fee and exempts this DVN; the exemption is
        // what makes the zero-value call payable there.
        relay.setFee(FDC_PROTOCOL_ID_T, 1 ether);
        relay.setFeeExempt(address(dvn), true);

        dvn.verifyPacket(_validProof());

        assertEq(relay.lastValue(), 0, "value forwarded to Relay");
        assertTrue(_hasVote(_defaultHeader(), _defaultPayloadHash()));
    }

    function testVerifyPacketThroughZeroFeePredecessor() public {
        // The path this change is about: a round below the cutover is served
        // by the predecessor, which grants no exemption. Both hops carry zero
        // because every Relay reachable by delegation is a home deployment,
        // and home mode charges nothing.
        relay.setSigningPolicySetter(address(0x5165));
        MockRelay predecessor = new MockRelay();
        predecessor.setSigningPolicySetter(address(0x5165));
        relay.setPredecessor(predecessor, VOTING_ROUND + 1);

        dvn.verifyPacket(_validProof());

        assertEq(relay.lastValue(), 0, "value sent to the configured Relay");
        assertEq(predecessor.lastValue(), 0, "value forwarded to the predecessor");
        assertEq(predecessor.verifyCallCount(), 1, "predecessor not reached");
        assertTrue(_hasVote(_defaultHeader(), _defaultPayloadHash()));
    }

    function testVerifyPacketRejectedByFeeChargingPredecessor() public {
        // Documents the unsupported topology rather than a live risk: in
        // the supported canonical topology only a home Relay may carry a
        // predecessor and home mode cannot post a fee. Nothing here enforces
        // the predecessor's fee, so if one ever charged, we fail closed.
        relay.setSigningPolicySetter(address(0x5165));
        MockRelay predecessor = new MockRelay();
        predecessor.setSigningPolicySetter(address(0x5165));
        predecessor.setFee(FDC_PROTOCOL_ID_T, 1 ether);
        relay.setPredecessor(predecessor, VOTING_ROUND + 1);

        vm.expectRevert(bytes("too low fee"));
        dvn.verifyPacket(_validProof());
    }

    function testVerifyPacketRevertsWhenRelayChargesThisDvn() public {
        // The deployment invariant is that every supported Relay charges this
        // DVN nothing. Where that does not hold, verification fails closed
        // instead of quietly paying.
        relay.setFee(FDC_PROTOCOL_ID_T, 1 ether);

        vm.expectRevert(bytes("too low fee"));
        dvn.verifyPacket(_validProof());
    }

    function testVerifyPacketRedundantSubmissionReverts() public {
        // A submission that neither creates nor strengthens the active vote
        // reverts as a whole rather than paying for a no-op ULN overwrite.
        IEVMTransaction.Proof memory proof = _validProof();
        dvn.verifyPacket(proof);

        vm.expectRevert(
            abi.encodeWithSelector(IFdcVerifierDVN.AlreadyVerified.selector, uint64(REQ_CONFS))
        );
        dvn.verifyPacket(proof);
        assertEq(uln.callCount(), 1, "redundant submission reached ULN");
    }

    function testVerifyPacketReverifyAfterVoteConsumed() public {
        // Re-verification must stay possible after commitVerification consumes
        // the vote (the nilify recovery flow re-verifies the same packet).
        IEVMTransaction.Proof memory proof = _validProof();
        dvn.verifyPacket(proof);
        uln.consume(keccak256(_defaultHeader()), _defaultPayloadHash(), address(dvn));

        dvn.verifyPacket(proof);

        assertEq(uln.callCount(), 2, "re-verify not forwarded to ULN");
        assertTrue(_hasVote(_defaultHeader(), _defaultPayloadHash()));
    }

    function testVerifyPacketAcceptsStrongerProof() public {
        // The config value is a floor; a proof requesting more confirmations
        // is stronger evidence, and the PROVEN value is what ULN records.
        IEVMTransaction.Proof memory proof = _proofFor(_defaultHeader(), _defaultPayloadHash(),
            FDC_SOURCE_ID,
            SRC_DVN,
            REQ_CONFS + 10
        );

        // The event carries the proven value, not merely the configured floor.
        vm.expectEmit(true, true, true, true);
        emit Verified(
            _defaultKey(),
            VOTING_ROUND,
            RECEIVER,
            SRC_EID,
            LOCAL_EID,
            SENDER,
            NONCE,
            _defaultPayloadHash(),
            uint64(REQ_CONFS) + 10
        );
        dvn.verifyPacket(proof);

        assertEq(uln.lastConfirmations(), uint64(REQ_CONFS) + 10, "proven confirmations not forwarded");
    }

    function testVerifyPacketUpgradesActiveVote() public {
        // A stronger proof may replace an active weaker vote...
        dvn.verifyPacket(_validProof());
        IEVMTransaction.Proof memory stronger = _proofFor(_defaultHeader(), _defaultPayloadHash(),
            FDC_SOURCE_ID,
            SRC_DVN,
            REQ_CONFS + 3
        );
        // The strengthening re-verification emits the proven count too, so
        // the two events differ only in that field.
        vm.expectEmit(true, true, true, true);
        emit Verified(
            _defaultKey(),
            VOTING_ROUND,
            RECEIVER,
            SRC_EID,
            LOCAL_EID,
            SENDER,
            NONCE,
            _defaultPayloadHash(),
            uint64(REQ_CONFS) + 3
        );
        dvn.verifyPacket(stronger);
        assertEq(uln.lastConfirmations(), uint64(REQ_CONFS) + 3, "vote not upgraded");

        // ...but a weaker (or equal) one must never downgrade it back.
        IEVMTransaction.Proof memory weaker = _validProof();
        vm.expectRevert(
            abi.encodeWithSelector(IFdcVerifierDVN.AlreadyVerified.selector, uint64(REQ_CONFS) + 3)
        );
        dvn.verifyPacket(weaker);
    }

    function testVerifyPacketStrongerPolicyAfterReAdd() public {
        // Incident drill: a packet is verified under the old 2-conf policy, the
        // source is removed and re-added at a stronger policy. The old active
        // vote must not satisfy the new minimum, and a fresh stronger proof
        // must be accepted as an upgrade.
        dvn.verifyPacket(_validProof());

        dvn.removeSrcConfigs(_eids(SRC_EID));
        dvn.setSrcConfigs(
            _eids(SRC_EID),
            _srcConfigs(IFdcVerifierDVN.SrcConfig({
                fdcSourceId: FDC_SOURCE_ID,
                srcDvn: SRC_DVN,
                requiredConfirmations: REQ_CONFS + 3
            })));

        bytes32 headerHash = keccak256(_defaultHeader());
        assertTrue(
            dvn.needsVerification(headerHash, _defaultPayloadHash(), uint64(REQ_CONFS) + 3),
            "weak old vote reported as sufficient"
        );

        // The old exact-2-confs proof now falls below the floor.
        IEVMTransaction.Proof memory weak = _validProof();
        vm.expectRevert(
            abi.encodeWithSelector(
                IFdcVerifierDVN.WrongConfirmations.selector,
                REQ_CONFS,
                REQ_CONFS + 3
            )
        );
        dvn.verifyPacket(weak);

        IEVMTransaction.Proof memory strong = _proofFor(_defaultHeader(), _defaultPayloadHash(),
            FDC_SOURCE_ID,
            SRC_DVN,
            REQ_CONFS + 3
        );
        dvn.verifyPacket(strong);
        assertEq(uln.lastConfirmations(), uint64(REQ_CONFS) + 3, "stronger re-proof not recorded");
    }

    function testNeedsVerificationTracksLiveVote() public {
        bytes32 headerHash = keccak256(_defaultHeader());
        bytes32 payloadHash = _defaultPayloadHash();

        // No vote yet: submission is needed.
        assertTrue(
            dvn.needsVerification(headerHash, payloadHash, uint64(REQ_CONFS)),
            "should need verification initially"
        );

        dvn.verifyPacket(_validProof());

        // Active vote covers the minimum: no re-submission needed. A
        // consumer needing more still reports true.
        assertFalse(
            dvn.needsVerification(headerHash, payloadHash, uint64(REQ_CONFS)),
            "active vote still reported as needed"
        );
        assertTrue(
            dvn.needsVerification(headerHash, payloadHash, uint64(REQ_CONFS) + 1),
            "weak vote reported as sufficient for a stronger consumer"
        );

        // commitVerification consumes the vote: needed again.
        uln.consume(headerHash, payloadHash, address(dvn));
        assertTrue(
            dvn.needsVerification(headerHash, payloadHash, uint64(REQ_CONFS)),
            "consumed vote not reported as needed"
        );
    }

    function testNeedsVerificationRevertAboveFdcMax() public {
        // The receive-side config is independent of the send side, so a
        // requirement no FDC proof can satisfy must fail loudly here rather
        // than answer "true" forever and loop the worker.
        uint64 tooDeep = uint64(type(uint16).max) + 1;
        vm.expectRevert(
            abi.encodeWithSelector(IFdcVerifierDVN.ConfirmationsExceedFdcMax.selector, tooDeep)
        );
        dvn.needsVerification(keccak256(_defaultHeader()), _defaultPayloadHash(), tooDeep);
    }

    function testNeedsVerificationAcceptsFdcMax() public view {
        // The ceiling itself is provable, so the probe must still answer.
        assertTrue(
            dvn.needsVerification(
                keccak256(_defaultHeader()), _defaultPayloadHash(), uint64(type(uint16).max)
            )
        );
    }

    function testFuzzVerifyPacketForwardsTheLoggedPayloadHash(
        bytes32 _payloadHash
    )
        public
    {
        // The DVN never sees the message, so it forwards the hash as logged.
        dvn.verifyPacket(_proofFor(_defaultHeader(), _payloadHash, FDC_SOURCE_ID, SRC_DVN, REQ_CONFS));

        assertEq(uln.lastPayloadHash(), _payloadHash, "payload hash not forwarded as logged");
        assertEq(uln.lastHeader(), _defaultHeader(), "header bytes corrupted");
    }

    function testDistinctPacketsBothVerify() public {
        dvn.verifyPacket(_validProof());

        // A second packet differing only by nonce yields a distinct key.
        bytes memory header = _header(1, NONCE + 1, SRC_EID, SENDER, LOCAL_EID, RECEIVER);
        dvn.verifyPacket(_proofWithHeader(header));

        assertEq(uln.callCount(), 2, "second packet not verified");
        assertTrue(_hasVote(_defaultHeader(), _defaultPayloadHash()));
        assertTrue(_hasVote(header, _defaultPayloadHash()));
    }

    // ── verifyPacket: proof and Relay reverts ─────────────────────────────────

    function testVerifyPacketRevertInvalidProof() public {
        relay.setVerifyReturn(false);
        IEVMTransaction.Proof memory proof = _validProof();
        vm.expectRevert(IFdcVerifierDVN.InvalidProof.selector);
        dvn.verifyPacket(proof);
    }

    function testVerifyPacketBubblesRelayRevert() public {
        // The canonical Relay reverts internally on a bad proof rather than
        // returning false; that revert must bubble through verifyPacket
        // (InvalidProof only covers a Relay that returns false).
        relay.setVerifyRevert(true);
        IEVMTransaction.Proof memory proof = _validProof();
        vm.expectRevert(MockRelay.MockRelayRevert.selector);
        dvn.verifyPacket(proof);
    }

    function testVerifyPacketChecksTheJobBeforeTheRelay() public {
        // Unrelated attestations are rejected before the fee-exempt Relay call.
        relay.setVerifyRevert(true);
        IEVMTransaction.Proof memory proof = _validProof();
        proof.data.responseBody.events[0].emitterAddress = address(0xBAD);
        vm.expectRevert(abi.encodeWithSelector(IFdcVerifierDVN.WrongEmitter.selector, address(0xBAD)));
        dvn.verifyPacket(proof);
    }

    // ── verifyPacket: response-envelope reverts ───────────────────────────────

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
        // Below the configured floor; stronger proofs are accepted instead.
        IEVMTransaction.Proof memory proof = _validProof();
        proof.data.requestBody.requiredConfirmations = REQ_CONFS - 1;
        vm.expectRevert(
            abi.encodeWithSelector(
                IFdcVerifierDVN.WrongConfirmations.selector,
                REQ_CONFS - 1,
                REQ_CONFS
            )
        );
        dvn.verifyPacket(proof);
    }

    function testVerifyPacketRevertListEventsFalse() public {
        IEVMTransaction.Proof memory proof = _validProof();
        proof.data.requestBody.listEvents = false;
        vm.expectRevert(IFdcVerifierDVN.MissingRequestedLog.selector);
        dvn.verifyPacket(proof);
    }

    function testVerifyPacketRevertNoRequestedLogs() public {
        // An empty logIndices list means "all events" in FDC; the contract
        // must only accept requests pinned to exactly one log.
        IEVMTransaction.Proof memory proof = _validProof();
        proof.data.requestBody.logIndices = new uint32[](0);
        vm.expectRevert(
            abi.encodeWithSelector(
                IFdcVerifierDVN.UnexpectedRequestedLogCount.selector,
                0
            )
        );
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

    function testVerifyPacketRevertNoReturnedEvents() public {
        IEVMTransaction.Proof memory proof = _validProof();
        proof.data.responseBody.events = new IEVMTransaction.Event[](0);
        vm.expectRevert(
            abi.encodeWithSelector(
                IFdcVerifierDVN.UnexpectedRequestedLogCount.selector,
                0
            )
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

    function testVerifyPacketRevertNoTopics() public {
        IEVMTransaction.Proof memory proof = _validProof();
        proof.data.responseBody.events[0].topics = new bytes32[](0);
        vm.expectRevert(IFdcVerifierDVN.JobAssignedLogMissing.selector);
        dvn.verifyPacket(proof);
    }

    function testVerifyPacketRevertJobAssignedLogMissing() public {
        IEVMTransaction.Proof memory proof = _validProof();
        bytes32[] memory topics = new bytes32[](1);
        topics[0] = bytes32("not-job-assigned");
        proof.data.responseBody.events[0].topics = topics;
        vm.expectRevert(IFdcVerifierDVN.JobAssignedLogMissing.selector);
        dvn.verifyPacket(proof);
    }

    function testVerifyPacketRevertExtraTopics() public {
        // JobAssigned declares no indexed parameters, so a genuine emission
        // carries exactly one topic; the right signature followed by extra
        // topics is not that event's shape.
        IEVMTransaction.Proof memory proof = _validProof();
        bytes32[] memory topics = new bytes32[](2);
        topics[0] = JOB_ASSIGNED_SIG_T;
        topics[1] = bytes32("extra");
        proof.data.responseBody.events[0].topics = topics;
        vm.expectRevert(IFdcVerifierDVN.JobAssignedLogMissing.selector);
        dvn.verifyPacket(proof);
    }

    function testVerifyPacketRevertPacketSentLog() public {
        // The endpoint's own log, which also carries the message and the
        // options, is not the one this DVN proves.
        IEVMTransaction.Proof memory proof = _validProof();
        bytes32[] memory topics = new bytes32[](1);
        topics[0] = keccak256("PacketSent(bytes,bytes,address)");
        proof.data.responseBody.events[0].topics = topics;
        proof.data.responseBody.events[0].data =
            abi.encode(abi.encodePacked(_defaultHeader(), GUID, _message()), bytes(""), SEND_LIB);
        vm.expectRevert(IFdcVerifierDVN.JobAssignedLogMissing.selector);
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

    // ── verifyPacket: packet-header reverts ───────────────────────────────────

    function testVerifyPacketRevertHeaderOneByteShort() public {
        IEVMTransaction.Proof memory proof = _validProof();
        proof.data.responseBody.events[0].data = _jobData(new bytes(80), _defaultPayloadHash());
        vm.expectRevert(
            abi.encodeWithSelector(IFdcVerifierDVN.WrongPacketHeaderLength.selector, 80)
        );
        dvn.verifyPacket(proof);
    }

    function testVerifyPacketRevertHeaderOneByteLong() public {
        // An extra byte leaves every field where the codec reads it, so only
        // the exact length rejects it; the ULN would key the vote by its hash.
        IEVMTransaction.Proof memory proof = _validProof();
        proof.data.responseBody.events[0].data =
            _jobData(abi.encodePacked(_defaultHeader(), bytes1(0)), _defaultPayloadHash());
        vm.expectRevert(
            abi.encodeWithSelector(IFdcVerifierDVN.WrongPacketHeaderLength.selector, 82)
        );
        dvn.verifyPacket(proof);
    }

    function testVerifyPacketDoesNotEnforceLoggedConfirmations() public {
        // The logged count is the worker's target, not a bound: a proof
        // below it, at the source floor, still votes at the proven count.
        IEVMTransaction.Proof memory proof = _validProof();
        proof.data.responseBody.events[0].data =
            _jobData(_defaultHeader(), _defaultPayloadHash(), uint64(REQ_CONFS) + 100);

        vm.expectEmit(true, true, true, true);
        emit Verified(
            _defaultKey(),
            VOTING_ROUND,
            RECEIVER,
            SRC_EID,
            LOCAL_EID,
            SENDER,
            NONCE,
            _defaultPayloadHash(),
            uint64(REQ_CONFS)
        );
        dvn.verifyPacket(proof);
        assertEq(uln.lastConfirmations(), uint64(REQ_CONFS), "logged count reached the vote");
    }

    function testVerifyPacketRevertCraftedEnvelopeOffset() public {
        // A hand-built JobAssigned envelope whose head word points past the
        // canonical three words. Bounds checks accept it - the slice is in
        // range - so without the offset pin the DVN would vote on a byte
        // range the encoder never produced. Pins the offset, not the bounds.
        IEVMTransaction.Proof memory proof = _validProof();
        bytes memory good = proof.data.responseBody.events[0].data;
        // Shift the first member's offset one word forward and pad so the
        // relocated length/header still land inside the buffer.
        bytes memory crafted = abi.encodePacked(bytes32(uint256(0x80)), good);
        proof.data.responseBody.events[0].data = crafted;

        vm.expectRevert(
            abi.encodeWithSelector(IFdcVerifierDVN.MalformedJobAssignedData.selector, 0x80)
        );
        dvn.verifyPacket(proof);
    }

    function testVerifyPacketRevertWrongPacketVersion() public {
        bytes memory header = _header(2, NONCE, SRC_EID, SENDER, LOCAL_EID, RECEIVER);
        IEVMTransaction.Proof memory proof = _proofWithHeader(header);
        vm.expectRevert(
            abi.encodeWithSelector(IFdcVerifierDVN.WrongPacketVersion.selector, 2)
        );
        dvn.verifyPacket(proof);
    }

    function testVerifyPacketRevertUnknownSource() public {
        bytes memory header = _header(1, NONCE, SRC_EID + 1, SENDER, LOCAL_EID, RECEIVER);
        IEVMTransaction.Proof memory proof = _proofWithHeader(header);
        vm.expectRevert(
            abi.encodeWithSelector(
                IFdcVerifierDVN.SrcNotConfigured.selector,
                SRC_EID + 1
            )
        );
        dvn.verifyPacket(proof);
    }

    function testVerifyPacketRevertRemovedSource() public {
        dvn.removeSrcConfigs(_eids(SRC_EID));

        IEVMTransaction.Proof memory proof = _validProof();
        vm.expectRevert(
            abi.encodeWithSelector(IFdcVerifierDVN.SrcNotConfigured.selector, SRC_EID)
        );
        dvn.verifyPacket(proof);
    }

    function testVerifyPacketRevertWrongPacketDstEid() public {
        bytes memory header = _header(1, NONCE, SRC_EID, SENDER, LOCAL_EID + 1, RECEIVER);
        IEVMTransaction.Proof memory proof = _proofWithHeader(header);
        vm.expectRevert(
            abi.encodeWithSelector(
                IFdcVerifierDVN.WrongPacketDstEid.selector,
                LOCAL_EID + 1
            )
        );
        dvn.verifyPacket(proof);
    }

    // ── Views ─────────────────────────────────────────────────────────────────

    function testRootAvailable() public {
        relay.setFinalized(FDC_PROTOCOL_ID_T, 1, true);
        assertTrue(dvn.rootAvailable(1));
        relay.setFinalized(FDC_PROTOCOL_ID_T, 1, false);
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
        bytes memory header = _header(1, _nonce, SRC_EID, _sender, LOCAL_EID, _receiver);
        bytes32 payloadHash = _defaultPayloadHash();
        bytes32 key = _keyOf(header, payloadHash);

        vm.expectEmit(true, true, true, true);
        emit Verified(
            key,
            VOTING_ROUND,
            _receiver,
            SRC_EID,
            LOCAL_EID,
            _sender,
            _nonce,
            payloadHash,
            uint64(REQ_CONFS)
        );

        dvn.verifyPacket(_proofWithHeader(header));

        assertTrue(_hasVote(header, payloadHash));
        assertEq(uln.lastPayloadHash(), payloadHash);
    }

    // ── Review round: boundary, permissionless, reentrancy, roles ────────────

    function testProductionConstantsMatchIndependentCopies() public view {
        assertEq(dvn.JOB_ASSIGNED_SIG(), JOB_ASSIGNED_SIG_T, "JobAssigned signature drifted");
        assertEq(dvn.EVM_TRANSACTION_ATTESTATION_TYPE(), EVM_TX_TYPE_T, "attestation type drifted");
        assertEq(dvn.FDC_PROTOCOL_ID(), FDC_PROTOCOL_ID_T, "FDC protocol id drifted");
    }

    function testVerifyPacketPermissionlessCaller() public {
        // verifyPacket is permissionless: the worker is never the owner, and
        // a stranger needs no funds because verification carries no value.
        address stranger = address(0x517A);
        IEVMTransaction.Proof memory proof = _validProof();

        vm.prank(stranger);
        dvn.verifyPacket(proof);

        assertTrue(_hasVote(_defaultHeader(), _defaultPayloadHash()), "stranger's vote not stored");
        assertEq(relay.lastValue(), 0, "value forwarded to Relay");
    }

    function testVerifyPacketReentrantWeakThenStrong() public {
        // The Relay reenters with a WEAK proof while the outer call carries a
        // STRONG one: the inner vote lands first, the outer strengthens it.
        IEVMTransaction.Proof memory weak = _validProof();
        IEVMTransaction.Proof memory strong =
            _proofFor(_defaultHeader(), _defaultPayloadHash(), FDC_SOURCE_ID, SRC_DVN, REQ_CONFS + 3);

        relay.setReenter(address(dvn), abi.encodeCall(dvn.verifyPacket, (weak)));
        dvn.verifyPacket(strong);

        (, uint64 confirmations) =
            uln.hashLookup(keccak256(_defaultHeader()), _defaultPayloadHash(), address(dvn));
        assertEq(confirmations, uint64(REQ_CONFS) + 3, "outer strong vote did not win");
        assertEq(uln.callCount(), 2, "inner reentrant vote missing");
    }

    function testVerifyPacketReentrantStrongThenWeak() public {
        // Inner STRONG, outer WEAK: the outer submission fails the
        // no-downgrade guard and the whole transaction — the inner vote
        // included — rolls back atomically.
        IEVMTransaction.Proof memory weak = _validProof();
        IEVMTransaction.Proof memory strong =
            _proofFor(_defaultHeader(), _defaultPayloadHash(), FDC_SOURCE_ID, SRC_DVN, REQ_CONFS + 3);

        relay.setReenter(address(dvn), abi.encodeCall(dvn.verifyPacket, (strong)));
        vm.expectRevert(
            abi.encodeWithSelector(IFdcVerifierDVN.AlreadyVerified.selector, uint64(REQ_CONFS) + 3)
        );
        dvn.verifyPacket(weak);

        (bool submitted, ) =
            uln.hashLookup(keccak256(_defaultHeader()), _defaultPayloadHash(), address(dvn));
        assertFalse(submitted, "rollback left a partial vote");
    }

    function testUnpauserRoleLifecycle() public {
        address u1 = address(0xAA1);
        address u2 = address(0xAA2);
        address[] memory both = new address[](2);
        both[0] = u1;
        both[1] = u2;

        dvn.addUnpausers(both);
        assertTrue(dvn.isUnpauser(u1));
        assertTrue(dvn.isUnpauser(u2));
        assertEq(dvn.getUnpausers().length, 2);

        // Duplicate additions and unknown removals revert (atomically).
        vm.expectRevert(abi.encodeWithSelector(IPausableWithRoles.UnpauserAlreadyAdded.selector, u1));
        dvn.addUnpausers(_one(u1));
        dvn.removeUnpausers(_one(u1));
        assertFalse(dvn.isUnpauser(u1));
        assertEq(dvn.getUnpausers().length, 1);
        vm.expectRevert(abi.encodeWithSelector(IPausableWithRoles.NotUnpauser.selector, u1));
        dvn.removeUnpausers(_one(u1));
    }

    function testPauserRoleManagementIsTimelocked() public {
        uint256 start = vm.getBlockTimestamp();
        dvn.setTimelockDuration(TIMELOCK);
        address pauser = address(0xAB);

        // Addition queues; nothing changes until executed after the delay.
        dvn.addPausers(_one(pauser));
        assertFalse(dvn.isPauser(pauser), "role granted before delay");
        vm.warp(start + TIMELOCK);
        dvn.executeTimelockedCall(abi.encodeCall(dvn.addPausers, (_one(pauser))));
        assertTrue(dvn.isPauser(pauser));

        // Removal is timelocked the same way.
        dvn.removePausers(_one(pauser));
        assertTrue(dvn.isPauser(pauser), "role removed before delay");
        vm.warp(start + 2 * TIMELOCK);
        dvn.executeTimelockedCall(abi.encodeCall(dvn.removePausers, (_one(pauser))));
        assertFalse(dvn.isPauser(pauser));
    }

    function testRemoveUnpausersIsImmediateWithActiveTimelock() public {
        // The one immediate pause-role change: abusing removal only keeps the
        // system paused, while a delay would shield a compromised unpauser
        // for the whole window. Addition still queues like the other roles.
        uint256 start = vm.getBlockTimestamp();
        dvn.setTimelockDuration(TIMELOCK);
        address unpauser = address(0xAC);

        dvn.addUnpausers(_one(unpauser));
        assertFalse(dvn.isUnpauser(unpauser), "role granted before delay");
        vm.warp(start + TIMELOCK);
        dvn.executeTimelockedCall(abi.encodeCall(dvn.addUnpausers, (_one(unpauser))));
        assertTrue(dvn.isUnpauser(unpauser));

        dvn.removeUnpausers(_one(unpauser));
        assertFalse(dvn.isUnpauser(unpauser), "removal waited for the timelock");
        // No queue entry was created: the ETA getter reverts on unknown calls.
        vm.expectRevert(IOwnableWithTimelock.TimelockInvalidSelector.selector);
        dvn.getExecuteTimelockedCallTimestamp(abi.encodeCall(dvn.removeUnpausers, (_one(unpauser))));
    }

    function testPauseRoleManagementRevertNonOwner() public {
        vm.startPrank(address(0xBEEF));
        bytes memory unauthorized =
            abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(0xBEEF));
        vm.expectRevert(unauthorized);
        dvn.addPausers(_one(address(1)));
        vm.expectRevert(unauthorized);
        dvn.removePausers(_one(address(1)));
        vm.expectRevert(unauthorized);
        dvn.addUnpausers(_one(address(1)));
        vm.expectRevert(unauthorized);
        dvn.removeUnpausers(_one(address(1)));
        vm.stopPrank();
    }

    function testPauseWinsBeforeRelayInteraction() public {
        // With a fee configured against this DVN, an unpaused call would
        // revert inside the Relay; paused, the pause guard wins and the Relay
        // is never consulted.
        relay.setFee(FDC_PROTOCOL_ID_T, 1 ether);
        dvn.addPausers(_one(address(this)));
        dvn.pause();

        IEVMTransaction.Proof memory proof = _validProof();
        vm.expectRevert(IPausableWithRoles.IsPaused.selector);
        dvn.verifyPacket(proof);
        assertEq(relay.verifyCallCount(), 0, "Relay consulted while paused");
    }

    function testAdminAvailableWhilePaused() public {
        // Pause guards the service entry points; incident levers and
        // send-side administration keep working.
        dvn.addPausers(_one(address(this)));
        dvn.pause();

        dvn.removeSrcConfigs(_eids(SRC_EID));
        dvn.setFeeLib(address(0xFEE2));
        assertEq(address(dvn.feeLib()), address(0xFEE2));
    }

    function testUpgradeWithMigrationData() public {
        // A realistic V2: appended state migrated via a reinitializer passed
        // through upgradeToAndCall data; every storage domain survives.
        dvn.addMessageLibs(_one(SEND_LIB));
        dvn.addPausers(_one(address(this)));

        address v2 = address(new FdcVerifierUpgradeMock(address(lzEndpoint)));
        dvn.upgradeToAndCall(v2, abi.encodeCall(FdcVerifierUpgradeMock.initializeV2, (42)));

        assertEq(FdcVerifierUpgradeMock(address(dvn)).newField(), 42, "migration did not run");
        assertEq(dvn.localEid(), LOCAL_EID, "sequential state lost");
        (bytes32 fdcSourceId, , ) = dvn.srcConfigs(SRC_EID);
        assertEq(fdcSourceId, FDC_SOURCE_ID, "source config lost");
        assertTrue(dvn.isMessageLib(SEND_LIB), "message lib lost");
        assertTrue(dvn.isPauser(address(this)), "pause role lost");
        assertEq(dvn.owner(), address(this), "owner lost");
    }

    function testQueuedTimelockedMigrationExecutesViaSelfCall() public {
        // Timelocked upgrade carrying migration data: the owner queues it,
        // then a stranger executes it after the delay. The migration runs as
        // a proxy self-call, so the onlyOwnerOrSelf reinitializer accepts it.
        uint256 start = vm.getBlockTimestamp();
        dvn.setTimelockDuration(TIMELOCK);

        address v2 = address(new FdcVerifierUpgradeMock(address(lzEndpoint)));
        bytes memory data = abi.encodeCall(FdcVerifierUpgradeMock.initializeV2, (42));
        bytes memory encodedCall = abi.encodeCall(dvn.upgradeToAndCall, (v2, data));
        dvn.upgradeToAndCall(v2, data); // owner's call only queues

        vm.warp(start + TIMELOCK);
        vm.prank(address(0x5732A)); // executed by a stranger, not the owner
        dvn.executeTimelockedCall(encodedCall);

        assertEq(FdcVerifierUpgradeMock(address(dvn)).newField(), 42, "queued migration did not run");
        assertEq(dvn.localEid(), LOCAL_EID, "sequential state lost");
    }

    function testQueuedMigrationCannotChainASecondTimelockedCall() public {
        // The executing flag must be single-use: consumed before the target
        // body runs, so a migration cannot ride it into a second privileged
        // call. Without that consumption an attacker-chosen address would gain
        // the pauser role through a queued upgrade, bypassing both the timelock
        // and onlyOwner.
        address attacker = address(0xA77ACC);
        uint256 start = vm.getBlockTimestamp();
        dvn.setTimelockDuration(TIMELOCK);

        address v2 = address(new FdcVerifierNestedMigrationMock(address(lzEndpoint)));
        bytes memory data = abi.encodeCall(FdcVerifierNestedMigrationMock.initializeV2, (attacker));
        bytes memory encodedCall = abi.encodeCall(dvn.upgradeToAndCall, (v2, data));
        dvn.upgradeToAndCall(v2, data); // owner's call only queues

        vm.warp(start + TIMELOCK);
        // The nested addPausers sees executing == false, falls through to the
        // queue path, and _checkOwner reverts because msg.sender is the proxy.
        vm.expectRevert(
            abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(dvn))
        );
        dvn.executeTimelockedCall(encodedCall);

        assertFalse(dvn.isPauser(attacker), "attacker gained a role through a queued migration");
    }

    function testMigrationReinitializerRejectsStranger() public {
        // An upgrade accidentally executed WITHOUT migration data leaves the
        // reinitializer unspent; the onlyOwnerOrSelf guard still stops a
        // stranger from seizing initialization.
        address v2 = address(new FdcVerifierUpgradeMock(address(lzEndpoint)));
        dvn.upgradeToAndCall(v2, "");
        vm.prank(address(0x5732A));
        vm.expectRevert(bytes("only owner or self"));
        FdcVerifierUpgradeMock(address(dvn)).initializeV2(99);
    }

    function testQueuingUpgradeWithValueReverts() public {
        // Queuing replays only calldata via a zero-value self-call, so a
        // payable upgradeToAndCall queued with value would trap that value.
        dvn.setTimelockDuration(TIMELOCK);
        address v2 = address(new FdcVerifierUpgradeMock(address(lzEndpoint)));
        vm.deal(address(this), 1 ether);
        vm.expectRevert(IOwnableWithTimelock.TimelockValueNotAllowed.selector);
        dvn.upgradeToAndCall{value: 1}(v2, "");
    }

    function testAddPauserRejectsZeroAddress() public {
        vm.expectRevert(IPausableWithRoles.ZeroPauseRoleAccount.selector);
        dvn.addPausers(_one(address(0)));
    }

    function testAddUnpauserRejectsZeroAddress() public {
        vm.expectRevert(IPausableWithRoles.ZeroPauseRoleAccount.selector);
        dvn.addUnpausers(_one(address(0)));
    }

    function testNeedsVerificationRevertsWhilePaused() public {
        // The receive-side worker probe fails closed during a pause: a true
        // here would send the worker to buy an attestation that verifyPacket
        // then rejects.
        dvn.addPausers(_one(address(this)));
        dvn.pause();

        vm.expectRevert(IPausableWithRoles.IsPaused.selector);
        dvn.needsVerification(keccak256(_defaultHeader()), _defaultPayloadHash(), REQ_CONFS);
    }

    function testNeedsVerificationTrueAfterSourceRemoval() public {
        // Source removal does not touch pause state or the ULN vote table, so
        // the probe still answers from live ULN state although verifyPacket
        // would revert on the missing config.
        dvn.removeSrcConfigs(_eids(SRC_EID));
        assertTrue(
            dvn.needsVerification(keccak256(_defaultHeader()), _defaultPayloadHash(), REQ_CONFS)
        );
    }

    // ── Helpers ───────────────────────────────────────────────────────────────

    /// @dev A fully valid proof for the default packet from the default source.
    function _validProof() internal view returns (IEVMTransaction.Proof memory) {
        return _proofWithHeader(_defaultHeader());
    }

    /// @dev Wraps a header and the default payload hash in an otherwise-valid
    ///      proof from the default source.
    function _proofWithHeader(
        bytes memory _header
    )
        internal view
        returns (IEVMTransaction.Proof memory)
    {
        return _proofFor(_header, _defaultPayloadHash(), FDC_SOURCE_ID, SRC_DVN, REQ_CONFS);
    }

    /// @dev Builds a valid proof for an arbitrary source: one JobAssigned event
    ///      logged by the given source DVN, matching logIndex.
    function _proofFor(
        bytes memory _header,
        bytes32 _payloadHash,
        bytes32 _fdcSourceId,
        address _emitter,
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
            emitterAddress: _emitter,
            topics: topics,
            data: _jobData(_header, _payloadHash),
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
                sourceId: _fdcSourceId,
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

    function _srcConfig() internal pure returns (IFdcVerifierDVN.SrcConfig memory) {
        return
            IFdcVerifierDVN.SrcConfig({
                fdcSourceId: FDC_SOURCE_ID,
                srcDvn: SRC_DVN,
                requiredConfirmations: REQ_CONFS
            });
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

    /// @dev The job SendUlnBase assigns for the send the fixture's Endpoint
    ///      reports: JOB_SENDER on this chain to SRC_EID.
    function _assignJobParam() internal pure returns (ILayerZeroDVN.AssignJobParam memory) {
        return
            ILayerZeroDVN.AssignJobParam({
                dstEid: SRC_EID,
                packetHeader: _header(1, NONCE, LOCAL_EID, _jobSender(), SRC_EID, RECEIVER),
                payloadHash: _defaultPayloadHash(),
                confirmations: REQ_CONFS,
                sender: JOB_SENDER
            });
    }

    function _jobSender() internal pure returns (bytes32) {
        return bytes32(uint256(uint160(JOB_SENDER)));
    }

    function _expectJobMismatch(
        ILayerZeroDVN.AssignJobParam memory _param
    )
        internal
    {
        dvn.addMessageLibs(_one(SEND_LIB));
        vm.prank(SEND_LIB);
        vm.expectRevert(IFdcVerifierDVN.JobMismatchesSend.selector);
        dvn.assignJob(_param, "");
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
        return _header(1, NONCE, SRC_EID, SENDER, LOCAL_EID, RECEIVER);
    }

    /// @dev What assignJob logs for a job at the default confirmations.
    function _jobData(
        bytes memory _packetHeader,
        bytes32 _payloadHash
    )
        internal pure
        returns (bytes memory)
    {
        return _jobData(_packetHeader, _payloadHash, REQ_CONFS);
    }

    function _jobData(
        bytes memory _packetHeader,
        bytes32 _payloadHash,
        uint64 _confirmations
    )
        internal pure
        returns (bytes memory)
    {
        return abi.encode(_packetHeader, _payloadHash, _confirmations);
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

    // The live ULN vote is the verification probe (the DVN keeps no separate
    // record; the Verified event is the historical trace).
    function _hasVote(
        bytes memory _hdr,
        bytes32 _payloadHash
    )
        internal view
        returns (bool)
    {
        (bool submitted, ) = uln.hashLookup(keccak256(_hdr), _payloadHash, address(dvn));
        return submitted;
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
