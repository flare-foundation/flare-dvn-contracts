// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {Test} from "forge-std/Test.sol";
import {DeployDvnStack} from "../deployment/scripts/DeployDvnStack.s.sol";
import {FdcVerifierDVN} from "../contracts/dvn/implementation/FdcVerifierDVN.sol";
import {FdcDVNFeeLib} from "../contracts/dvn/implementation/FdcDVNFeeLib.sol";
import {FtsoV2PriceStore} from "../contracts/ftso/implementation/FtsoV2PriceStore.sol";
import {MockRelay} from "./utils/MockRelay.sol";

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

    function getDeployedStore() external view returns (FtsoV2PriceStore) {
        return deployedStore;
    }

    function getDeployedFeeLib() external view returns (FdcDVNFeeLib) {
        return deployedFeeLib;
    }

    function getDeployedDvn() external view returns (FdcVerifierDVN) {
        return deployedDvn;
    }

    function getWiredStoreAddr() external view returns (address) {
        return storeAddr;
    }

    function getWiredFeeLibAddr() external view returns (address) {
        return feeLibAddr;
    }

    function getImplementations() external view returns (address, address, address) {
        return (storeImplementation, feeLibImplementation, dvnImplementation);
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

    function toBytes21(bytes32 _value) external pure returns (bytes21) {
        return _toBytes21(_value);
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

    function testToBytes21AcceptsPaddedFeedId() public view {
        // FLR/USD, zero-padded to bytes32.
        bytes32 padded = 0x01464c522f555344000000000000000000000000000000000000000000000000;
        assertEq(harness.toBytes21(padded), bytes21(padded));
    }

    function testToBytes21RevertsOnDirtyPadding() public {
        // A nonzero byte in the low 11 bytes means the id was mistyped.
        bytes32 dirty = 0x01464c522f555344000000000000000000000000000000000000000000000001;
        vm.expectRevert(
            abi.encodeWithSelector(DeployDvnStack.InvalidFeedIdPadding.selector, dirty)
        );
        harness.toBytes21(dirty);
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
    string private constant FLR_ID = "0x01464c522f555344000000000000000000000000000000000000000000000000";
    string private constant ETH_ID = "0x014554482f555344000000000000000000000000000000000000000000000000";
    string private constant DST_ONE =
        "[{\"dstEid\":40161,\"fixedUsd\":\"300000000000000000\","
        "\"gasUnits\":450000,\"callDataSize\":8000,\"gasPremiumBps\":12000}]";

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
            "\"store\":{\"feedId\":\"", FLR_ID, "\",\"minTurnoutBIPS\":100},",
            "\"feeLib\":{\"priceFeed\":\"", vm.toString(PRICE_FEED), "\",",
            "\"srcNativeDecimals\":18,",
            "\"srcNativeFeedId\":\"", FLR_ID, "\",",
            "\"maxSrcUsdAgeSeconds\":86400},",
            "\"dstConfigs\":[{\"dstEid\":40161,\"fixedUsd\":\"300000000000000000\",",
            "\"gasUnits\":450000,\"callDataSize\":8000,\"gasPremiumBps\":12000}]",
            "}"
        );
    }

    // Full stack config parameterized on the store/fee-lib feed ids and the
    // dstConfigs fragment, for exercising the config-validation gates.
    function _stackConfig(
        address _relay,
        string memory _storeFeedId,
        string memory _feeLibFeedId,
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
            "\"store\":{\"feedId\":\"", _storeFeedId, "\",\"minTurnoutBIPS\":100},",
            "\"feeLib\":{\"priceFeed\":\"", vm.toString(PRICE_FEED), "\",",
            "\"srcNativeDecimals\":18,",
            "\"srcNativeFeedId\":\"", _feeLibFeedId, "\",",
            "\"maxSrcUsdAgeSeconds\":86400},",
            "\"dstConfigs\":", _dstConfigs,
            "}"
        );
    }

    function _relayForStack() internal returns (MockRelay relay) {
        vm.warp(1_000_000);
        relay = new MockRelay();
        relay.setSchedule(100_000, 90);
    }

    function testFullStackDeployment() public {
        MockRelay relay = _relayForStack();
        harness.runWith(_fullConfig(address(relay)), "unit", address(harness));

        FtsoV2PriceStore store = harness.getDeployedStore();
        FdcDVNFeeLib feeLib = harness.getDeployedFeeLib();
        FdcVerifierDVN dvn = harness.getDeployedDvn();

        // Store wired to the relay, schedule read from it.
        assertEq(store.relay(), address(relay), "store relay");
        assertEq(store.firstVotingRoundStartTs(), 100_000, "schedule not read from relay");
        assertEq(store.minTurnoutBIPS(), 100);

        // Fee lib wired to the store and PriceFeed, dst config applied.
        assertEq(feeLib.ftsoV2Source(), address(store), "USD source not defaulted to store");
        assertEq(feeLib.priceFeed(), PRICE_FEED);
        assertEq(feeLib.maxSrcUsdAgeSeconds(), 86400);
        (uint128 fixedUsd, uint64 gasUnits, uint32 callDataSize, uint16 gasPremiumBps) =
            feeLib.dstConfigs(40161);
        assertEq(fixedUsd, 0.3e18, "dst fixedUsd");
        assertEq(gasUnits, 450_000, "dst gasUnits");
        assertEq(callDataSize, 8_000, "dst callDataSize");
        assertEq(gasPremiumBps, 12_000, "dst premium");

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
        assertEq(store.getTimelockDurationSeconds(), TIMELOCK_SECONDS, "store timelock");
        assertEq(feeLib.getTimelockDurationSeconds(), TIMELOCK_SECONDS, "fee lib timelock");
        assertEq(dvn.getTimelockDurationSeconds(), TIMELOCK_SECONDS, "DVN timelock");
        assertEq(store.owner(), address(harness));
        assertEq(store.pendingOwner(), GOV, "store governance not nominated");
        assertEq(feeLib.pendingOwner(), GOV, "fee lib governance not nominated");
        assertEq(dvn.pendingOwner(), GOV, "DVN governance not nominated");
    }

    function testDstConfigsDeclaredButEmptyIsAllowed() public {
        // Same status as empty pause-role sets: a placeholder, not an error.
        // The stack comes up receive-only and every quote fails closed.
        MockRelay relay = _relayForStack();
        harness.runWith(_stackConfig(address(relay), FLR_ID, FLR_ID, "[]"), "unit", address(harness));

        FdcDVNFeeLib feeLib = harness.getDeployedFeeLib();
        assertTrue(address(feeLib) != address(0), "fee lib should still be deployed");
        (, uint64 gasUnits, , ) = feeLib.dstConfigs(40161);
        assertEq(gasUnits, 0, "no destination should be priced");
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
            "\"feeLib\":{\"address\":\"", vm.toString(address(existingFeeLib)), "\"},",
            "\"dstConfigs\":[]",
            "}"
        );
        second.runWith(json, "unit", address(second));

        assertEq(second.getWiredFeeLibAddr(), address(existingFeeLib), "reused fee lib not wired");
        (, uint64 gasUnits, , ) = existingFeeLib.dstConfigs(40161);
        assertEq(gasUnits, 450_000, "reused fee lib's existing config was disturbed");
    }

    function testDuplicateDstEidReverts() public {
        MockRelay relay = _relayForStack();
        // Both entries carry fee-lib-valid values (gasUnits/callDataSize
        // nonzero, gasPremiumBps >= 10000) so the first setDstConfig succeeds
        // and the duplicate eid is what trips the guard.
        string memory dup = string.concat(
            "[{\"dstEid\":40161,\"fixedUsd\":\"1\",\"gasUnits\":100000,\"callDataSize\":100,\"gasPremiumBps\":10000},",
            "{\"dstEid\":40161,\"fixedUsd\":\"2\",\"gasUnits\":200000,\"callDataSize\":200,\"gasPremiumBps\":11000}]"
        );
        vm.expectRevert(bytes("duplicate dstEid in dstConfigs"));
        harness.runWith(_stackConfig(address(relay), FLR_ID, FLR_ID, dup), "unit", address(harness));
    }

    function testFeedIdMismatchWithDeployedStoreReverts() public {
        // Store publishes FLR/USD but the fee lib expects ETH/USD; every
        // nonzero-fixedUsd quote would later revert WrongFeedId.
        MockRelay relay = _relayForStack();
        vm.expectRevert(bytes("feeLib.srcNativeFeedId does not match the store feedId"));
        harness.runWith(_stackConfig(address(relay), FLR_ID, ETH_ID, DST_ONE), "unit", address(harness));
    }

    function testReuseStoreWithFreshFeeLibChecksFeedCoherence() public {
        // Regression: a fresh fee lib defaulting its USD source to a REUSED
        // store must read the store's feedId through its address, not the
        // zero deployed-this-run handle (which would revert the deploy).
        MockRelay relay = _relayForStack();
        harness.runWith(_fullConfig(address(relay)), "unit", address(harness));
        address existingStore = address(harness.getDeployedStore());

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
            "\"store\":{\"address\":\"", vm.toString(existingStore), "\"},",
            "\"feeLib\":{\"priceFeed\":\"", vm.toString(PRICE_FEED), "\",",
            "\"srcNativeDecimals\":18,\"srcNativeFeedId\":\"", FLR_ID, "\",",
            "\"maxSrcUsdAgeSeconds\":86400}",
            "}"
        );
        second.runWith(json, "unit", address(second));

        assertEq(second.getDeployedFeeLib().ftsoV2Source(), existingStore, "USD source not the reused store");
        assertEq(second.getWiredStoreAddr(), existingStore, "store not wired");
    }

    function testReusePathsValidateAndWire() public {
        MockRelay relay = _relayForStack();
        harness.runWith(_fullConfig(address(relay)), "unit", address(harness));
        address existingStore = address(harness.getDeployedStore());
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
            "\"store\":{\"address\":\"", vm.toString(existingStore), "\"},",
            "\"feeLib\":{\"address\":\"", vm.toString(existingFeeLib), "\"}",
            "}"
        );
        second.runWith(json, "unit", address(second));

        assertEq(address(second.getDeployedStore()), address(0), "store redeployed");
        assertEq(second.getWiredStoreAddr(), existingStore, "store not wired");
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
        vm.expectRevert(bytes("owner missing: ownership would never be handed over"));
        harness.runWith(json, "unit", address(harness));

        assertEq(address(harness.getDeployedStore()), address(0), "store deployed despite a bad config");
        assertEq(address(harness.getDeployedDvn()), address(0), "DVN deployed despite a bad config");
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

    // Config with a fee lib but nothing to price against: no store, no
    // explicit ftsoV2Source, so the source falls back to zero.
    function _sourcelessFeeLibConfig(address _relay) internal pure returns (string memory) {
        return vm.replace(
            _fullConfig(_relay),
            string.concat("\"store\":{\"feedId\":\"", FLR_ID, "\",\"minTurnoutBIPS\":100},"),
            ""
        );
    }

    function testFeeLibWithoutUsdSourceRevertsOffFlare() public {
        // Zero resolves through Flare's ContractRegistry, which has no code
        // here, so every fixedUsd quote would revert on the empty response.
        MockRelay relay = _relayForStack();
        vm.expectRevert(bytes("feeLib has no USD source: add a store or feeLib.ftsoV2Source"));
        harness.runWith(_sourcelessFeeLibConfig(address(relay)), "unit", address(harness));

        assertEq(address(harness.getDeployedFeeLib()), address(0), "fee lib deployed despite a bad config");
    }

    function testFeeLibWithoutUsdSourceAllowedOnFlareChain() public {
        // On Flare the registry is the intended source, so zero is correct.
        MockRelay relay = _relayForStack();
        harness.runWith(_sourcelessFeeLibConfig(address(relay)), "coston2", address(harness));

        assertEq(harness.getDeployedFeeLib().ftsoV2Source(), address(0), "USD source should stay registry-resolved");
    }

    function testImplementationsAreRecordedSeparatelyFromProxies() public {
        // Needed for source verification and as upgrade baselines, so they
        // must be captured, not just the proxies in front of them.
        MockRelay relay = _relayForStack();
        harness.runWith(_fullConfig(address(relay)), "unit", address(harness));

        (address storeImpl, address feeLibImpl, address dvnImpl) = harness.getImplementations();
        assertTrue(storeImpl != address(0), "store implementation not recorded");
        assertTrue(feeLibImpl != address(0), "fee lib implementation not recorded");
        assertTrue(dvnImpl != address(0), "DVN implementation not recorded");
        assertTrue(storeImpl != address(harness.getDeployedStore()), "store impl equals its proxy");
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
            "\"feeLib\":{\"address\":\"", vm.toString(existingFeeLib), "\"}",
            "}"
        );
        second.runWith(json, "unit", address(second));

        (address storeImpl, address feeLibImpl, address dvnImpl) = second.getImplementations();
        assertEq(storeImpl, address(0), "no store was deployed");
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
            "{\"relay\":\"", vm.toString(address(relay)), "\",",
            "\"owner\":\"", vm.toString(GOV), "\",\"timelockDurationSeconds\":0,",
            "\"feeLib\":{\"address\":\"", vm.toString(address(0xDEAD)), "\"}}"
        );
        vm.expectRevert(bytes("feeLib.address has no code"));
        harness.runWith(json, "unit", address(harness));
    }

    function testReuseRevertStoreRelayMismatch() public {
        MockRelay relay = _relayForStack();
        harness.runWith(_fullConfig(address(relay)), "unit", address(harness));
        address existingStore = address(harness.getDeployedStore());

        DeployHarness second = new DeployHarness();
        string memory json = string.concat(
            "{\"relay\":\"", vm.toString(address(0xBAD)), "\",",
            "\"owner\":\"", vm.toString(GOV), "\",\"timelockDurationSeconds\":0,",
            "\"store\":{\"address\":\"", vm.toString(existingStore), "\"}}"
        );
        vm.expectRevert(bytes("store.address relay mismatch"));
        second.runWith(json, "unit", address(second));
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
