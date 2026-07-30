// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {Test} from "forge-std/Test.sol";
import {DeployDvnStack} from "../deployment/scripts/DeployDvnStack.s.sol";
import {FdcVerifierDVN} from "../contracts/dvn/implementation/FdcVerifierDVN.sol";
import {FdcDVNFeeLib} from "../contracts/dvn/implementation/FdcDVNFeeLib.sol";
import {IFdcDVNFeeLib} from "../contracts/userInterfaces/IFdcDVNFeeLib.sol";
import {MockRelay} from "./utils/MockRelay.sol";
import {PartialFeeLibStub} from "./utils/PartialFeeLibStub.sol";
import {MockReceiveUln302} from "./utils/MockReceiveUln302.sol";

// Exposes the script's internals (casts, sentinels, and the broadcast-free
// `_run`) so the orchestration can be tested with synthetic configs.
contract DeployHarness is DeployDvnStack {
    function runWith(string calldata _config, string calldata _networkName, address _deployer) external {
        _run(_config, _networkName, _deployer);
    }

    function sourceExists(string calldata _config, uint256 _index) external view returns (bool) {
        return _sourceExists(_config, _index);
    }

    function dstConfigExists(string calldata _config, uint256 _index) external view returns (bool) {
        return _dstConfigExists(_config, _index);
    }

    function getDeployedFeeLib() external view returns (FdcDVNFeeLib) {
        return deployedFeeLib;
    }

    function getDeployedDvn() external view returns (FdcVerifierDVN) {
        return deployedDvn;
    }

    function getWiredFeeLibAddr() external view returns (address) {
        return feeLibAddr;
    }

    function network() external view returns (string memory) {
        return _network();
    }

    function validateFeeLib(address _feeLib, uint32 _fdcHomeEid) external view {
        _validateFeeLib(_feeLib, _fdcHomeEid);
    }

    function checkDefaultUlnConfirmations(address _receiveUln302, uint32 _srcEid, uint16 _required)
        external view
    {
        _checkDefaultUlnConfirmations(_receiveUln302, _srcEid, _required);
    }

    function getImplementations() external view returns (address, address) {
        return (feeLibImplementation, dvnImplementation);
    }

    function toUint8(uint256 _value) external pure returns (uint8) {
        return _toUint8(_value);
    }

    function toUint16(uint256 _value) external pure returns (uint16) {
        return _toUint16(_value);
    }

    function toUint64(uint256 _value) external pure returns (uint64) {
        return _toUint64(_value);
    }

    function toUint32(uint256 _value) external pure returns (uint32) {
        return _toUint32(_value);
    }

    function toUint128(uint256 _value) external pure returns (uint128) {
        return _toUint128(_value);
    }

}

contract DeployDvnStackTest is Test {
    DeployHarness private harness;

    function setUp() public {
        harness = new DeployHarness();
    }

    function testToUint8Boundaries() public {
        assertEq(harness.toUint8(type(uint8).max), type(uint8).max);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeployDvnStack.ConfigValueOutOfRange.selector, uint256(type(uint8).max) + 1, uint8(8)
            )
        );
        harness.toUint8(uint256(type(uint8).max) + 1);
    }

    function testToUint64Boundaries() public {
        assertEq(harness.toUint64(type(uint64).max), type(uint64).max);
        vm.expectRevert(
            abi.encodeWithSelector(
                DeployDvnStack.ConfigValueOutOfRange.selector, uint256(type(uint64).max) + 1, uint8(64)
            )
        );
        harness.toUint64(uint256(type(uint64).max) + 1);
    }

    function testToUint16AcceptsMax() public view {
        assertEq(harness.toUint16(type(uint16).max), type(uint16).max);
    }

    function testToUint16RevertsAboveMax() public {
        // Without the guard, 65537 would silently wrap to 1 — a one-confirmation
        // source config the operator never intended.
        vm.expectRevert(
            abi.encodeWithSelector(
                DeployDvnStack.ConfigValueOutOfRange.selector,
                uint256(type(uint16).max) + 1,
                uint8(16)
            )
        );
        harness.toUint16(uint256(type(uint16).max) + 1);
    }

    function testToUint32AcceptsMax() public view {
        assertEq(harness.toUint32(type(uint32).max), type(uint32).max);
    }

    function testToUint32RevertsAboveMax() public {
        // Guards localEid and srcEid against modulo-2^32 wraparound.
        vm.expectRevert(
            abi.encodeWithSelector(
                DeployDvnStack.ConfigValueOutOfRange.selector,
                uint256(type(uint32).max) + 1,
                uint8(32)
            )
        );
        harness.toUint32(uint256(type(uint32).max) + 1);
    }

    function testToUint128AcceptsMax() public view {
        assertEq(harness.toUint128(type(uint128).max), type(uint128).max);
    }

    function testToUint128RevertsAboveMax() public {
        vm.expectRevert(
            abi.encodeWithSelector(
                DeployDvnStack.ConfigValueOutOfRange.selector,
                uint256(type(uint128).max) + 1,
                uint8(128)
            )
        );
        harness.toUint128(uint256(type(uint128).max) + 1);
    }

    function testArrayElementSentinel() public view {
        // The deploy loops use element existence as the sentinel, so a
        // malformed element fails its own field parse loudly instead of
        // silently truncating the loop. Asserted through the production
        // helpers, not the cheatcode.
        string memory json = "{\"sources\":[{\"srcEid\":1},{\"bad\":2}]}";
        assertTrue(harness.sourceExists(json, 0));
        assertTrue(harness.sourceExists(json, 1), "malformed element must still enter the loop");
        assertFalse(harness.sourceExists(json, 2));
        string memory json2 = "{\"dstConfigs\":[{\"bad\":2}]}";
        assertTrue(harness.dstConfigExists(json2, 0));
        assertFalse(harness.dstConfigExists(json2, 1));
    }

    // ── Orchestration (broadcast-free `_run` with synthetic configs) ─────────

    uint256 private constant TIMELOCK_SECONDS = 3600;
    address private constant GOV = address(0x60F);
    address private constant PAUSER = address(0xA1);
    address private constant UNPAUSER = address(0xA2);
    address private constant SEND_LIB = address(0x5EDB);
    address private constant PRICE_FEED = address(0xFEED);
    string private constant DST_ONE =
        "[{\"dstEid\":40161,\"fixedUsd\":\"300000000000000000\"}]";

    function _fullConfig(address _relay) internal pure returns (string memory) {
        return string.concat(
            "{",
            "\"relay\":\"", vm.toString(_relay), "\",",
            "\"receiveUln302\":\"", vm.toString(address(0x0123)), "\",",
            "\"localEid\":40294,",
            "\"owner\":\"", vm.toString(GOV), "\",",
            "\"timelockDurationSeconds\":", vm.toString(TIMELOCK_SECONDS), ",",
            "\"pausers\":[\"", vm.toString(PAUSER), "\"],",
            "\"unpausers\":[\"", vm.toString(UNPAUSER), "\"],",
            "\"sendLibs\":[\"", vm.toString(SEND_LIB), "\"],",
            "\"sources\":[{\"srcEid\":40161,",
            "\"fdcSourceId\":\"0x7465737445544800000000000000000000000000000000000000000000000000\",",
            "\"sourceEndpointV2\":\"", vm.toString(address(0xE1D)), "\",",
            "\"requiredConfirmations\":2}],",
            "\"feeLib\":{\"priceFeed\":\"", vm.toString(PRICE_FEED), "\",",
            "\"srcNativeDecimals\":18,",
            "\"verifyGasUnits\":450000,\"verifyCallDataSize\":8000,",
            "\"rootRelayGasUnits\":500000,\"rootRelayCallDataSize\":5000,",
            "\"fdcHomeEid\":40294},",
            "\"dstConfigs\":[{\"dstEid\":40161,\"fixedUsd\":\"300000000000000000\"}]",
            "}"
        );
    }

    // Full stack config parameterized on the dstConfigs fragment, for
    // exercising the config-validation gates.
    function _stackConfig(
        address _relay,
        string memory _dstConfigs
    )
        internal pure
        returns (string memory)
    {
        return string.concat(
            "{",
            "\"relay\":\"", vm.toString(_relay), "\",",
            "\"receiveUln302\":\"", vm.toString(address(0x0123)), "\",",
            "\"localEid\":40294,",
            "\"owner\":\"", vm.toString(GOV), "\",",
            "\"timelockDurationSeconds\":0,",
            "\"sendLibs\":[\"", vm.toString(SEND_LIB), "\"],",
            "\"sources\":[{\"srcEid\":40161,",
            "\"fdcSourceId\":\"0x7465737445544800000000000000000000000000000000000000000000000000\",",
            "\"sourceEndpointV2\":\"", vm.toString(address(0xE1D)), "\",",
            "\"requiredConfirmations\":2}],",
            "\"feeLib\":{\"priceFeed\":\"", vm.toString(PRICE_FEED), "\",",
            "\"srcNativeDecimals\":18,",
            "\"verifyGasUnits\":450000,\"verifyCallDataSize\":8000,",
            "\"rootRelayGasUnits\":500000,\"rootRelayCallDataSize\":5000,",
            "\"fdcHomeEid\":40294},",

            "\"dstConfigs\":", _dstConfigs,
            "}"
        );
    }

    string private constant _NOTHING_PRICED =
        "sendLibs set but no destination is priced: declare receive-only or price one";

    // Declares the deployer as final owner, with `owner` set to `_owner`.
    function _keepDeployerAsOwner(
        string memory _json,
        address _owner
    )
        internal pure
        returns (string memory)
    {
        return vm.replace(
            _json,
            string.concat("\"owner\":\"", vm.toString(GOV), "\","),
            string.concat("\"owner\":\"", vm.toString(_owner), "\",\"keepDeployerAsOwner\":true,")
        );
    }

    // Send-enabled config reusing `_feeLib` and declaring one destination.
    function _reuseConfig(
        address _relay,
        address _feeLib,
        uint32 _dstEid,
        string memory _fixedUsd
    )
        internal pure
        returns (string memory)
    {
        return string.concat(
            "{\"relay\":\"", vm.toString(_relay), "\",",
            "\"receiveUln302\":\"", vm.toString(address(0x0123)), "\",",
            "\"localEid\":40294,",
            "\"owner\":\"", vm.toString(GOV), "\",",
            "\"timelockDurationSeconds\":0,",
            "\"sendLibs\":[\"", vm.toString(SEND_LIB), "\"],",
            "\"sources\":[],",
            "\"feeLib\":{\"fdcHomeEid\":40294,\"address\":\"", vm.toString(_feeLib), "\"},",
            "\"dstConfigs\":[{\"dstEid\":", vm.toString(_dstEid), ",\"fixedUsd\":\"", _fixedUsd, "\"}]",
            "}"
        );
    }

    // Declares receive-only, the honest shape for a config that prices nothing.
    function _receiveOnly(string memory _json) internal pure returns (string memory) {
        return vm.replace(
            _json,
            string.concat("\"sendLibs\":[\"", vm.toString(SEND_LIB), "\"]"),
            "\"sendLibs\":[]"
        );
    }

    function _relayForStack() internal returns (MockRelay relay) {
        vm.warp(1_000_000);
        relay = new MockRelay();
        // The fixtures model the FDC home chain - localEid and fdcHomeEid are
        // both 40294 - so its Relay must be the one that signs the roots.
        relay.setSigningPolicySetter(address(0x5165));
    }

    function testFullStackDeployment() public {
        MockRelay relay = _relayForStack();
        harness.runWith(_fullConfig(address(relay)), "unit", address(harness));

        FdcDVNFeeLib feeLib = harness.getDeployedFeeLib();
        FdcVerifierDVN dvn = harness.getDeployedDvn();

        // Fee lib wired to the PriceFeed, gas inputs and dst config applied.
        assertEq(feeLib.priceFeed(), PRICE_FEED);
        assertEq(feeLib.verifyGasUnits(), 450_000, "verify gasUnits");
        assertEq(feeLib.verifyCallDataSize(), 8_000, "verify callDataSize");
        assertEq(feeLib.rootRelayGasUnits(), 500_000, "root relay gasUnits");
        assertEq(feeLib.rootRelayCallDataSize(), 5_000, "root relay callDataSize");
        assertEq(feeLib.dstConfigs(40161), 0.3e18, "dst fixedUsd");

        // DVN wired to the fee lib, send lib, source, and pause roles.
        assertEq(address(dvn.feeLib()), address(feeLib), "DVN fee lib");
        assertTrue(dvn.isMessageLib(SEND_LIB), "send lib not allowlisted");
        (bytes32 fdcSourceId, address sourceEndpoint, uint16 confirmations) = dvn.sourceConfigs(40161);
        assertEq(fdcSourceId, bytes32("testETH"), "source id");
        assertEq(sourceEndpoint, address(0xE1D), "source endpoint");
        assertEq(confirmations, 2, "source confirmations");
        assertTrue(dvn.isPauser(PAUSER), "pauser not granted");
        assertTrue(dvn.isUnpauser(UNPAUSER), "unpauser not granted");

        // Timelock armed and governance nominated on all three (two-step:
        // the deployer remains owner until governance accepts).
        assertEq(feeLib.getTimelockDurationSeconds(), TIMELOCK_SECONDS, "fee lib timelock");
        assertEq(dvn.getTimelockDurationSeconds(), TIMELOCK_SECONDS, "DVN timelock");
        assertEq(feeLib.pendingOwner(), GOV, "fee lib governance not nominated");
        assertEq(dvn.pendingOwner(), GOV, "DVN governance not nominated");
    }

    function testAbsentDstConfigsBehavesLikeEmpty() public {
        // Every tracked config omits the key rather than setting [], and the
        // absent path used to return before the warning. Both must reach the
        // same state: the stack comes up with nothing priced.
        MockRelay relay = _relayForStack();
        string memory json = vm.replace(
            _fullConfig(address(relay)),
            ",\"dstConfigs\":[{\"dstEid\":40161,\"fixedUsd\":\"300000000000000000\"}]",
            ""
        );
        harness.runWith(_receiveOnly(json), "unit", address(harness));

        FdcDVNFeeLib feeLib = harness.getDeployedFeeLib();
        assertTrue(address(feeLib) != address(0), "fee lib should still deploy");
        assertEq(feeLib.dstConfigs(40161), 0, "no destination should be priced");
        vm.expectRevert(
            abi.encodeWithSelector(IFdcDVNFeeLib.UnknownDestination.selector, uint32(40161))
        );
        feeLib.getFee(40161, 2, address(0), "");
    }

    function testAbsentSendLibsKeyDeploysReceiveOnly() public {
        // `_addressArrayEmpty` documents absent and empty as the same state,
        // but the constructor read was unguarded, so an absent key warned and
        // then reverted inside the cheatcode.
        MockRelay relay = _relayForStack();
        string memory json = vm.replace(
            _fullConfig(address(relay)),
            string.concat("\"sendLibs\":[\"", vm.toString(SEND_LIB), "\"],"),
            ""
        );
        harness.runWith(json, "unit", address(harness));

        FdcVerifierDVN dvn = harness.getDeployedDvn();
        assertTrue(address(dvn) != address(0), "DVN should deploy without the key");
        assertEq(dvn.getMessageLibs().length, 0, "no message lib should be allowlisted");
    }

    function testSendLibsWithoutDstConfigsReverts() public {
        // The shape all three non-base configs ship: a send library allowlisted
        // while nothing is priced, so every getFee reverts UnknownDestination
        // and no OApp can quote or send. Contradictory, not merely incomplete.
        MockRelay relay = _relayForStack();
        string memory json = vm.replace(
            _fullConfig(address(relay)),
            ",\"dstConfigs\":[{\"dstEid\":40161,\"fixedUsd\":\"300000000000000000\"}]",
            ""
        );
        vm.expectRevert(bytes(_NOTHING_PRICED));
        harness.runWith(json, "unit", address(harness));
    }

    function testSendLibsWithoutDstConfigsAllowedOnLocal() public {
        MockRelay relay = _relayForStack();
        string memory json = vm.replace(
            _fullConfig(address(relay)),
            ",\"dstConfigs\":[{\"dstEid\":40161,\"fixedUsd\":\"300000000000000000\"}]",
            ""
        );
        harness.runWith(json, "local", address(harness));
        assertTrue(address(harness.getDeployedDvn()) != address(0), "should deploy on local");
    }

    function testDstConfigsDeclaredButEmptyIsAllowed() public {
        // Same status as empty pause-role sets: a placeholder, not an error.
        // The stack comes up receive-only and every quote fails closed.
        MockRelay relay = _relayForStack();
        harness.runWith(_receiveOnly(_stackConfig(address(relay), "[]")), "unit", address(harness));

        FdcDVNFeeLib feeLib = harness.getDeployedFeeLib();
        assertTrue(address(feeLib) != address(0), "fee lib should still be deployed");
        assertEq(feeLib.dstConfigs(40161), 0, "no destination should be priced");
    }

    function testEmptyDstConfigsWithReusedFeeLibDoesNotTouchIt() public {
        // Both conditions hold at once. Neither aborts, and the reused fee
        // lib must come through unmodified.
        MockRelay relay = _relayForStack();
        harness.runWith(_fullConfig(address(relay)), "unit", address(harness));
        FdcDVNFeeLib existingFeeLib = harness.getDeployedFeeLib();

        DeployHarness second = new DeployHarness();
        string memory json = string.concat(
            "{\"relay\":\"", vm.toString(address(relay)), "\",",
            "\"receiveUln302\":\"", vm.toString(address(0x0123)), "\",",
            "\"localEid\":40294,",
            "\"owner\":\"", vm.toString(GOV), "\",",
            "\"timelockDurationSeconds\":0,",
            "\"sendLibs\":[\"", vm.toString(SEND_LIB), "\"],",
            "\"sources\":[],",
            "\"feeLib\":{\"fdcHomeEid\":40294,\"address\":\"", vm.toString(address(existingFeeLib)), "\"},",
            "\"dstConfigs\":[]",
            "}"
        );
        second.runWith(_receiveOnly(json), "unit", address(second));

        assertEq(second.getWiredFeeLibAddr(), address(existingFeeLib), "reused fee lib not wired");
        assertEq(existingFeeLib.dstConfigs(40161), 0.3e18, "reused fee lib's config was disturbed");
    }

    function testDuplicateDstEidReverts() public {
        MockRelay relay = _relayForStack();
        // Both entries carry a nonzero fixedUsd so the first setDstConfig
        // succeeds and the duplicate eid is what trips the guard.
        string memory dup =
            "[{\"dstEid\":40161,\"fixedUsd\":\"1\"},{\"dstEid\":40161,\"fixedUsd\":\"2\"}]";
        vm.expectRevert(bytes("duplicate dstEid in dstConfigs"));
        harness.runWith(_stackConfig(address(relay), dup), "unit", address(harness));
    }

    function testReusePathsValidateAndWire() public {
        MockRelay relay = _relayForStack();
        harness.runWith(_fullConfig(address(relay)), "unit", address(harness));
        address existingFeeLib = address(harness.getDeployedFeeLib());

        // Second run reuses both; nothing is redeployed or reconfigured.
        DeployHarness second = new DeployHarness();
        string memory json = string.concat(
            "{",
            "\"relay\":\"", vm.toString(address(relay)), "\",",
            "\"receiveUln302\":\"", vm.toString(address(0x0123)), "\",",
            "\"localEid\":40294,",
            "\"owner\":\"", vm.toString(GOV), "\",",
            "\"timelockDurationSeconds\":0,",
            "\"sendLibs\":[\"", vm.toString(SEND_LIB), "\"],",
            "\"sources\":[],",
            "\"feeLib\":{\"fdcHomeEid\":40294,\"address\":\"", vm.toString(existingFeeLib), "\"}",
            "}"
        );
        second.runWith(_receiveOnly(json), "unit", address(second));

        assertEq(second.getWiredFeeLibAddr(), existingFeeLib, "fee lib not wired");
        assertEq(address(second.getDeployedDvn().feeLib()), existingFeeLib, "DVN not wired to reused fee lib");
        // Reused contracts keep their governance from the first run.
        assertEq(FdcDVNFeeLib(existingFeeLib).owner(), address(harness), "reused owner changed");
        assertEq(FdcDVNFeeLib(existingFeeLib).pendingOwner(), GOV, "reused nomination changed");
    }

    function testZeroOwnerRevertsBeforeAnythingIsDeployed() public {
        // A zero owner makes _handOver skip transferOwnership, so the handover
        // never happens and the deployer keeps immediate control. The
        // pre-flight must catch it before the first deployment, not after
        // three.
        MockRelay relay = _relayForStack();
        string memory json = vm.replace(
            _fullConfig(address(relay)),
            string.concat("\"owner\":\"", vm.toString(GOV), "\""),
            string.concat("\"owner\":\"", vm.toString(address(0)), "\"")
        );
        vm.expectRevert(bytes("owner missing: set it, or declare keepDeployerAsOwner"));
        harness.runWith(json, "unit", address(harness));

        assertEq(address(harness.getDeployedDvn()), address(0), "DVN deployed despite a bad config");
    }

    function testOwnerEqualToDeployerReverts() public {
        // `_handOver` skips the transfer for a deployer-owner exactly as it does
        // for a zero one, so the gate must cover both. `owner` names the target
        // governance, which the signing key never is.
        MockRelay relay = _relayForStack();
        string memory json = vm.replace(
            _fullConfig(address(relay)),
            string.concat("\"owner\":\"", vm.toString(GOV), "\""),
            string.concat("\"owner\":\"", vm.toString(address(harness)), "\"")
        );
        vm.expectRevert(bytes("owner is the deployer: declare keepDeployerAsOwner instead"));
        harness.runWith(json, "unit", address(harness));

        assertEq(address(harness.getDeployedDvn()), address(0), "nothing should deploy");
    }

    function testMirrorChainDeploysWithARemoteFdcHomeEid() public {
        // The shape two of the three tracked configs actually use: a mirror
        // Relay naming another chain as home. Every other deploy test models the
        // home chain, so without this the check could reject every valid mirror
        // config and the suite would stay green.
        MockRelay relay = _relayForStack();
        relay.setSigningPolicySetter(address(0));
        string memory json = vm.replace(
            _fullConfig(address(relay)),
            "\"localEid\":40294",
            "\"localEid\":40161"
        );

        harness.runWith(json, "unit", address(harness));

        assertEq(harness.getDeployedFeeLib().fdcHomeEid(), 40294, "home eid should survive the deploy");
        assertEq(harness.getDeployedDvn().localEid(), 40161, "this chain is the mirror, not the home");
    }

    function testReusedFeeLibExemptingADifferentChainReverts() public {
        // fdcHomeEid has no setter, so a lib from another mesh - or one predating
        // the field - would keep exempting a chain that needs relaying, and no
        // later governance call could correct it.
        MockRelay relay = _relayForStack();
        address stub = address(new PartialFeeLibStub(18, 450_000, 30295));

        vm.expectRevert(bytes("feeLib.address exempts a different chain from root relaying"));
        harness.validateFeeLib(stub, 40294);

        // And through the whole run, not just the helper.
        string memory json = _reuseConfig(address(relay), stub, 40161, "300000000000000000");
        vm.expectRevert(bytes("feeLib.address exempts a different chain from root relaying"));
        harness.runWith(json, "unit", address(harness));
    }

    function testFdcHomeEidClaimedOnAMirrorChainReverts() public {
        // The dangerous direction: claiming this chain is home when its Relay is
        // a mirror exempts a destination that really does need a root relayed,
        // so every quote for it silently drops that cost.
        MockRelay relay = _relayForStack();
        relay.setSigningPolicySetter(address(0));

        vm.expectRevert(bytes("fdcHomeEid must not be this chain's eid: its Relay is a mirror"));
        harness.runWith(_fullConfig(address(relay)), "unit", address(harness));

        assertEq(address(harness.getDeployedDvn()), address(0), "nothing should deploy");
    }

    function testFdcHomeEidPointingElsewhereOnTheHomeChainReverts() public {
        // The other direction: this chain's Relay signs the roots, so its own
        // eid is the exempt one and naming a different chain over-charges it.
        MockRelay relay = _relayForStack();
        string memory json = vm.replace(
            _fullConfig(address(relay)),
            "\"fdcHomeEid\":40294",
            "\"fdcHomeEid\":40161"
        );

        vm.expectRevert(bytes("fdcHomeEid must be this chain's eid: its Relay signs the roots"));
        harness.runWith(json, "unit", address(harness));

        assertEq(address(harness.getDeployedDvn()), address(0), "nothing should deploy");
    }

    function testKeepDeployerAsOwnerAllowsZeroOwnerOffLocal() public {
        // The posture a testnet wants: no governance address exists yet and the
        // deploying key is governance. Declared, so it deploys and warns.
        MockRelay relay = _relayForStack();
        string memory json = _keepDeployerAsOwner(_fullConfig(address(relay)), address(0));

        harness.runWith(json, "unit", address(harness));

        assertEq(harness.getDeployedDvn().owner(), address(harness), "deployer should stay owner");
        assertEq(harness.getDeployedDvn().pendingOwner(), address(0), "nothing should be nominated");
    }

    function testKeepDeployerAsOwnerAllowsOwnerEqualToDeployer() public {
        // The same intent spelled the other way: `owner` names the deploying
        // key rather than being left unfilled.
        MockRelay relay = _relayForStack();
        string memory json = _keepDeployerAsOwner(_fullConfig(address(relay)), address(harness));

        harness.runWith(json, "unit", address(harness));

        assertEq(harness.getDeployedDvn().owner(), address(harness), "deployer should stay owner");
        assertEq(harness.getDeployedDvn().pendingOwner(), address(0), "nothing should be nominated");
    }

    function testKeepDeployerAsOwnerSetFalseStillRequiresAnOwner() public {
        // Present-and-false must read as "not declared". Testing the key's
        // presence alone would let an explicit `false` open the gate.
        MockRelay relay = _relayForStack();
        string memory json = vm.replace(
            _fullConfig(address(relay)),
            string.concat("\"owner\":\"", vm.toString(GOV), "\","),
            string.concat("\"owner\":\"", vm.toString(address(0)), "\",\"keepDeployerAsOwner\":false,")
        );

        vm.expectRevert(bytes("owner missing: set it, or declare keepDeployerAsOwner"));
        harness.runWith(json, "unit", address(harness));

        assertEq(address(harness.getDeployedDvn()), address(0), "nothing should deploy");
    }

    function testKeepDeployerAsOwnerRejectsAThirdPartyOwner() public {
        // Contradiction: the flag says the deployer keeps control while `owner`
        // names governance, and _handOver would nominate it regardless.
        MockRelay relay = _relayForStack();
        string memory json = vm.replace(
            _fullConfig(address(relay)),
            string.concat("\"owner\":\"", vm.toString(GOV), "\","),
            string.concat("\"owner\":\"", vm.toString(GOV), "\",\"keepDeployerAsOwner\":true,")
        );

        vm.expectRevert(bytes("keepDeployerAsOwner set but owner names someone else"));
        harness.runWith(json, "unit", address(harness));

        assertEq(address(harness.getDeployedDvn()), address(0), "nothing should deploy");
    }

    function testOwnerEqualToDeployerAllowedOnLocal() public {
        MockRelay relay = _relayForStack();
        string memory json = vm.replace(
            _fullConfig(address(relay)),
            string.concat("\"owner\":\"", vm.toString(GOV), "\""),
            string.concat("\"owner\":\"", vm.toString(address(harness)), "\"")
        );
        harness.runWith(json, "local", address(harness));
        assertEq(harness.getDeployedDvn().owner(), address(harness), "deployer stays owner on local");
    }

    function testDstConfigsWithReusedFeeLibAreSkipped() public {
        // A config that both prices destinations and reuses a fee lib: the
        // configs cannot be applied, since setDstConfig is owner-only on the
        // existing lib. Receive-only, so the send-side gate stays out of the way
        // and what remains observable is that the reused lib is left untouched.
        MockRelay relay = _relayForStack();
        harness.runWith(_fullConfig(address(relay)), "unit", address(harness));
        FdcDVNFeeLib existing = harness.getDeployedFeeLib();
        assertEq(existing.dstConfigs(40161), 0.3e18, "first run should have priced 40161");

        DeployHarness second = new DeployHarness();
        // A different eid and price, so applying them would be visible.
        string memory json = _reuseConfig(address(relay), address(existing), 40245, "900000000000000000");
        second.runWith(_receiveOnly(json), "unit", address(second));

        assertEq(address(second.getDeployedFeeLib()), address(0), "no fee lib should be deployed");
        assertEq(second.getWiredFeeLibAddr(), address(existing), "reused fee lib not wired");
        assertEq(existing.dstConfigs(40245), 0, "the skipped config must not have been applied");
        assertEq(existing.dstConfigs(40161), 0.3e18, "the existing config must be untouched");
    }

    function testReusedFeeLibNotPricingTheDeclaredDestinationReverts() public {
        // The gate has to ask the wired lib, not the JSON: a reused lib keeps its
        // own configs, so declaring a destination it does not price would arm the
        // send side with nothing quotable and report success.
        MockRelay relay = _relayForStack();
        harness.runWith(_fullConfig(address(relay)), "unit", address(harness));
        FdcDVNFeeLib existing = harness.getDeployedFeeLib();

        DeployHarness second = new DeployHarness();
        string memory json = _reuseConfig(address(relay), address(existing), 40245, "900000000000000000");

        vm.expectRevert(bytes(_NOTHING_PRICED));
        second.runWith(json, "unit", address(second));

        assertEq(address(second.getDeployedDvn()), address(0), "nothing should deploy");
    }

    function testReusedFeeLibPricingTheDeclaredDestinationDeploys() public {
        // Same reuse path, declaring the destination the existing lib actually
        // prices: the send side can quote, so the gate lets it through.
        MockRelay relay = _relayForStack();
        harness.runWith(_fullConfig(address(relay)), "unit", address(harness));
        FdcDVNFeeLib existing = harness.getDeployedFeeLib();

        DeployHarness second = new DeployHarness();
        string memory json = _reuseConfig(address(relay), address(existing), 40161, "900000000000000000");
        second.runWith(json, "unit", address(second));

        assertTrue(address(second.getDeployedDvn()) != address(0), "should deploy");
        assertTrue(second.getDeployedDvn().isMessageLib(SEND_LIB), "send lib not allowlisted");
        assertEq(existing.dstConfigs(40161), 0.3e18, "the reused lib's price must be untouched");
    }

    function testZeroOwnerAllowedOnLocal() public {
        // The local dev chain is the one place a throwaway owner is fine.
        MockRelay relay = _relayForStack();
        string memory json = vm.replace(
            _fullConfig(address(relay)),
            string.concat("\"owner\":\"", vm.toString(GOV), "\""),
            string.concat("\"owner\":\"", vm.toString(address(0)), "\"")
        );
        harness.runWith(json, "local", address(harness));
        assertEq(harness.getDeployedDvn().owner(), address(harness), "deployer should stay owner on local");
    }

    function testImplementationsAreRecordedSeparatelyFromProxies() public {
        // Needed for source verification and as upgrade baselines, so they
        // must be captured, not just the proxies in front of them.
        MockRelay relay = _relayForStack();
        harness.runWith(_fullConfig(address(relay)), "unit", address(harness));

        (address feeLibImpl, address dvnImpl) = harness.getImplementations();
        assertTrue(feeLibImpl != address(0), "fee lib implementation not recorded");
        assertTrue(dvnImpl != address(0), "DVN implementation not recorded");
        assertTrue(feeLibImpl != address(harness.getDeployedFeeLib()), "fee lib impl equals its proxy");
        assertTrue(dvnImpl != address(harness.getDeployedDvn()), "DVN impl equals its proxy");
    }

    function testReusedProxyRecordsNoImplementation() public {
        // A reused proxy's implementation was not deployed here, so there is
        // nothing to record and the log must skip it rather than print zero.
        MockRelay relay = _relayForStack();
        harness.runWith(_fullConfig(address(relay)), "unit", address(harness));
        address existingFeeLib = address(harness.getDeployedFeeLib());

        DeployHarness second = new DeployHarness();
        string memory json = string.concat(
            "{\"relay\":\"", vm.toString(address(relay)), "\",",
            "\"receiveUln302\":\"", vm.toString(address(0x0123)), "\",",
            "\"localEid\":40294,",
            "\"owner\":\"", vm.toString(GOV), "\",",
            "\"timelockDurationSeconds\":0,",
            "\"sendLibs\":[\"", vm.toString(SEND_LIB), "\"],",
            "\"sources\":[],",
            "\"feeLib\":{\"fdcHomeEid\":40294,\"address\":\"", vm.toString(existingFeeLib), "\"}",
            "}"
        );
        second.runWith(_receiveOnly(json), "unit", address(second));

        (address feeLibImpl, address dvnImpl) = second.getImplementations();
        assertEq(feeLibImpl, address(0), "fee lib was reused, not deployed");
        assertTrue(dvnImpl != address(0), "the DVN is always deployed");
    }

    function testEmptySendLibsDeploysReceiveOnly() public {
        // base-sepolia ships this: no FDC source id exists for it, so it may
        // only receive. The DVN must still come up, with assignJob shut.
        MockRelay relay = _relayForStack();
        string memory json = vm.replace(
            _fullConfig(address(relay)),
            string.concat("\"sendLibs\":[\"", vm.toString(SEND_LIB), "\"]"),
            "\"sendLibs\":[]"
        );
        harness.runWith(json, "unit", address(harness));

        FdcVerifierDVN dvn = harness.getDeployedDvn();
        assertTrue(address(dvn) != address(0), "DVN should still deploy");
        assertEq(dvn.getMessageLibs().length, 0, "no message lib should be allowlisted");
        assertFalse(dvn.isMessageLib(SEND_LIB), "send lib must not be allowlisted");
    }

    function testMissingFeeLibRevertsOffLocal() public {
        // Without the gate the DVN deploys with feeLib == address(0), and
        // _quote returns 0, so every OApp job is quoted at 0 wei.
        MockRelay relay = _relayForStack();
        string memory json = vm.replace(
            _fullConfig(address(relay)),
            string.concat(
                "\"feeLib\":{\"priceFeed\":\"", vm.toString(PRICE_FEED), "\",",
                "\"srcNativeDecimals\":18,",
                "\"verifyGasUnits\":450000,\"verifyCallDataSize\":8000,",
                "\"rootRelayGasUnits\":500000,\"rootRelayCallDataSize\":5000,",
            "\"fdcHomeEid\":40294},"
            ),
            ""
        );
        vm.expectRevert(bytes("feeLib missing: a DVN without a fee lib quotes jobs at zero"));
        harness.runWith(json, "unit", address(harness));

        assertEq(address(harness.getDeployedDvn()), address(0), "DVN deployed with no fee lib");
    }

    function testMissingFeeLibAllowedOnLocal() public {
        // The local dev chain is the one place quoting at zero is acceptable.
        MockRelay relay = _relayForStack();
        string memory json = vm.replace(
            _fullConfig(address(relay)),
            string.concat(
                "\"feeLib\":{\"priceFeed\":\"", vm.toString(PRICE_FEED), "\",",
                "\"srcNativeDecimals\":18,",
                "\"verifyGasUnits\":450000,\"verifyCallDataSize\":8000,",
                "\"rootRelayGasUnits\":500000,\"rootRelayCallDataSize\":5000,",
            "\"fdcHomeEid\":40294},"
            ),
            ""
        );
        harness.runWith(json, "local", address(harness));

        FdcVerifierDVN dvn = harness.getDeployedDvn();
        assertTrue(address(dvn) != address(0), "DVN should still deploy on local");
        assertEq(address(dvn.feeLib()), address(0), "fee lib should be unset");
    }

    // ── _network(): the chain-id map ─────────────────────────────────────────

    function testNetworkMapsEverySupportedChainId() public {
        // Only the sepolia branch was exercised, so a wrong mapping would load
        // another chain's config: its relay, receiveUln302 and localEid.
        vm.chainId(114);
        assertEq(harness.network(), "coston2");
        vm.chainId(11155111);
        assertEq(harness.network(), "sepolia");
        vm.chainId(84532);
        assertEq(harness.network(), "base-sepolia");
        vm.chainId(31337);
        assertEq(harness.network(), "local");
    }

    function testNetworkRevertsOnUnsupportedChainId() public {
        // Resolving to a name instead would also disable the zero-owner and
        // missing-feeLib gates, both of which exempt "local".
        vm.chainId(999);
        vm.expectRevert(bytes("Unsupported chain id: 999"));
        harness.network();
    }

    // ── _validateFeeLib(): the reuse gates ───────────────────────────────────

    function testValidateFeeLibRejectsUninitializedDecimals() public {
        // Gas inputs present so only the decimals require can fire; a bare
        // implementation has both zero and would be caught by either.
        address stub = address(new PartialFeeLibStub(0, 450_000, 40294));
        vm.expectRevert(bytes("feeLib.address not initialized"));
        harness.validateFeeLib(stub, 40294);
    }

    function testValidateFeeLibRejectsMissingGasInputs() public {
        // The mirror: decimals set, gas inputs absent. Reusing this would wire
        // a fee lib whose every getFee reverts, then hand over governance
        // reporting success.
        address stub = address(new PartialFeeLibStub(18, 0, 40294));
        vm.expectRevert(bytes("feeLib.address not initialized"));
        harness.validateFeeLib(stub, 40294);
    }

    function testValidateFeeLibAcceptsAnInitializedOne() public {
        // Both present: the gates must not reject a healthy reuse target.
        harness.validateFeeLib(address(new PartialFeeLibStub(18, 450_000, 40294)), 40294);
    }

    // ── _checkDefaultUlnConfirmations() ──────────────────────────────────────

    function testUlnConfirmationsCheckSkipsCodelessReceiveUln() public {
        // Every other deploy test uses a code-less receiveUln302, so this is
        // the path they all take and the only one previously executed.
        harness.checkDefaultUlnConfirmations(address(0xBEEF), 40161, 2);
    }

    function testUlnConfirmationsCheckRunsAgainstALiveUln() public {
        // With code present the try/getUlnConfig path executes. Both the
        // below-default and at-or-above cases must complete; the warning
        // itself is console output, so only execution is asserted here.
        MockReceiveUln302 uln = new MockReceiveUln302();
        uln.setDefaultConfirmations(15);
        harness.checkDefaultUlnConfirmations(address(uln), 40161, 2);
        harness.checkDefaultUlnConfirmations(address(uln), 40161, 15);
        harness.checkDefaultUlnConfirmations(address(uln), 40161, 20);
    }

    function testNetworkArgMismatchReverts() public {
        // The RPC picks the config; the argument is only the operator's
        // intent. A Sepolia endpoint pasted under COSTON2_RPC_URL must abort
        // rather than quietly deploy a second Sepolia stack over the first.
        vm.chainId(11155111);
        vm.expectRevert(bytes("network mismatch: asked for coston2, the RPC is sepolia"));
        harness.run("coston2");
    }

    function testTimelockDurationAboveMaxReverts() public {
        MockRelay relay = _relayForStack();
        string memory json = vm.replace(
            _fullConfig(address(relay)),
            string.concat("\"timelockDurationSeconds\":", vm.toString(TIMELOCK_SECONDS)),
            "\"timelockDurationSeconds\":604801"
        );
        vm.expectRevert(bytes("timelockDurationSeconds exceeds 7 days"));
        harness.runWith(json, "unit", address(harness));
    }

    function testReuseRevertNoCode() public {
        MockRelay relay = _relayForStack();
        string memory json = string.concat(
            "{\"relay\":\"", vm.toString(address(relay)), "\",\"localEid\":40294,",
            "\"owner\":\"", vm.toString(GOV), "\",\"timelockDurationSeconds\":0,",
            "\"feeLib\":{\"fdcHomeEid\":40294,\"address\":\"", vm.toString(address(0xDEAD)), "\"}}"
        );
        vm.expectRevert(bytes("feeLib.address has no code"));
        harness.runWith(json, "unit", address(harness));
    }

    function testMalformedSourceElementRevertsLoudly() public {
        // A typo'd element must abort the deploy, not silently truncate.
        MockRelay relay = _relayForStack();
        string memory good = _fullConfig(address(relay));
        string memory json = vm.replace(
            good,
            "\"requiredConfirmations\":2}]",
            "\"requiredConfirmations\":2},{\"srcEidTypo\":40245}]"
        );
        // Deliberately without a selector: the abort comes from `vm.parseJsonUint`
        // failing to find the field, and pinning Foundry's internal cheatcode
        // message would make this brittle across versions. The property under
        // test is that a malformed element aborts the run rather than silently
        // truncating the loop.
        vm.expectRevert();
        harness.runWith(json, "unit", address(harness));
    }
}
