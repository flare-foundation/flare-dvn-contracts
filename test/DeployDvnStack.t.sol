// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Test} from "forge-std/Test.sol";
import {VmSafe} from "forge-std/Vm.sol";
import {DeployDvnStack} from "../deployment/scripts/DeployDvnStack.s.sol";
import {FdcVerifierDVN} from "../contracts/dvn/implementation/FdcVerifierDVN.sol";
import {FdcDVNFeeLib} from "../contracts/dvn/implementation/FdcDVNFeeLib.sol";
import {FdcDVNFeeLibProxy} from "../contracts/dvn/implementation/FdcDVNFeeLibProxy.sol";
import {IFdcDVNFeeLib} from "../contracts/userInterfaces/IFdcDVNFeeLib.sol";
import {IIFdcDVNFeeLib} from "../contracts/dvn/interface/IIFdcDVNFeeLib.sol";
import {MockRelay} from "./utils/MockRelay.sol";
import {MockReceiveUln302} from "./utils/MockReceiveUln302.sol";
import {SingletonFactoryCode} from "./utils/SingletonFactoryCode.sol";
import {FeeLibAdoptionEvasionMock} from "./utils/FeeLibAdoptionEvasionMock.sol";
import {ISingletonFactory} from "../deployment/scripts/ISingletonFactory.sol";
import {Create2} from "@openzeppelin/contracts/utils/Create2.sol";
import {Create3Deployer} from "../contracts/utils/implementation/Create3Deployer.sol";
import {Create3DeployerCode} from "../deployment/scripts/Create3DeployerCode.sol";
import {ICreate3Deployer} from "../contracts/userInterfaces/ICreate3Deployer.sol";

// Exposes the script's internals (casts, sentinels, and the broadcast-free
// `_run`) so the orchestration can be tested with synthetic configs.
contract DeployHarness is DeployDvnStack {
    function runWith(string calldata _config, address _deployer) external {
        _run(_config, _deployer);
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

    function getCreate3() external view returns (address) {
        return address(create3);
    }

    function network() external view returns (string memory) {
        return _network();
    }

    function requireCanonicalDeployer(string calldata _networkName, address _deployer) external pure {
        _requireCanonicalDeployer(_networkName, _deployer);
    }

    function canonicalDeployer() external pure returns (address) {
        return CANONICAL_DEPLOYER;
    }

    function requirePinnedAddresses(address _deployer, address _dvnPin, address _feeLibPin) external pure {
        _requirePinnedAddresses(_deployer, _dvnPin, _feeLibPin);
    }

    function predictProxy(address _deployer, bytes32 _salt) external pure returns (address) {
        return _predictProxy(_deployer, _salt);
    }

    function requireDeployerAgreesWithPins(address _deployer, address _dvnPin, address _feeLibPin) external view {
        _requireDeployerAgreesWithPins(_deployer, _dvnPin, _feeLibPin);
    }

    function requireLandedOnPin(address _deployed, address _pin, string calldata _what) external pure {
        _requireLandedOnPin(_deployed, _pin, _what);
    }

    function validateFoundFeeLib(address _feeLib, IIFdcDVNFeeLib.FeeLibConfig calldata _manifest) external view {
        _validateFoundFeeLib(_feeLib, _manifest);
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

    // Declares receive-only, the honest shape for a config that prices nothing.
    function _receiveOnly(string memory _json) internal pure returns (string memory) {
        return vm.replace(
            _json,
            string.concat("\"sendLibs\":[\"", vm.toString(SEND_LIB), "\"]"),
            "\"sendLibs\":[]"
        );
    }

    /// @dev The fee-lib manifest `_fullConfig` declares, as the struct the
    ///      script parses it into; the adoption tests perturb single fields.
    function _manifestConfig(uint32 _fdcHomeEid) private pure returns (IIFdcDVNFeeLib.FeeLibConfig memory) {
        return IIFdcDVNFeeLib.FeeLibConfig({
            srcNativeDecimals: 18,
            priceFeed: PRICE_FEED,
            verifyGasUnits: 450_000,
            verifyCallDataSize: 8000,
            rootRelayGasUnits: 500_000,
            rootRelayCallDataSize: 5000,
            fdcHomeEid: _fdcHomeEid
        });
    }

    /// @dev A fee-lib proxy at `_namespace`'s deterministic address backed by
    ///      an arbitrary implementation - what a hostile or ancient attempt
    ///      would leave. The proxy constructor delegatecalls initialize on it.
    function _placeFeeLibProxyWith(address _namespace, address _implementation) private returns (address) {
        address create3Deployer = Create2.computeAddress(
            CREATE3_DEPLOYER_SALT, keccak256(Create3DeployerCode.CREATION_CODE), SINGLETON_FACTORY
        );
        if (create3Deployer.code.length == 0) {
            ISingletonFactory(SINGLETON_FACTORY).deploy(Create3DeployerCode.CREATION_CODE, CREATE3_DEPLOYER_SALT);
        }
        vm.prank(_namespace);
        return ICreate3Deployer(create3Deployer).deploy(
            FEE_LIB_PROXY_SALT,
            abi.encodePacked(
                type(FdcDVNFeeLibProxy).creationCode,
                abi.encode(_implementation, _namespace, _manifestConfig(40294))
            )
        );
    }

    /// @dev The state a run that died between the proxies leaves behind: a fee
    ///      lib at `_namespace`'s deterministic address, owned by `_namespace`,
    ///      matching `_fullConfig`'s manifest except for the home eid given.
    ///      Requires the singleton factory (`_relayForStack` etches it).
    function _placeFeeLibFor(address _namespace, uint32 _fdcHomeEid) private returns (address) {
        address create3Deployer = Create2.computeAddress(
            CREATE3_DEPLOYER_SALT, keccak256(Create3DeployerCode.CREATION_CODE), SINGLETON_FACTORY
        );
        if (create3Deployer.code.length == 0) {
            ISingletonFactory(SINGLETON_FACTORY).deploy(Create3DeployerCode.CREATION_CODE, CREATE3_DEPLOYER_SALT);
        }
        IIFdcDVNFeeLib.FeeLibConfig memory config = _manifestConfig(_fdcHomeEid);
        vm.prank(_namespace);
        return ICreate3Deployer(create3Deployer).deploy(
            FEE_LIB_PROXY_SALT,
            abi.encodePacked(
                type(FdcDVNFeeLibProxy).creationCode,
                abi.encode(address(new FdcDVNFeeLib()), _namespace, config)
            )
        );
    }

    function _relayForStack() internal returns (MockRelay relay) {
        _placeSingletonFactory();
        vm.warp(1_000_000);
        relay = new MockRelay();
        // The fixtures model the FDC home chain - localEid and fdcHomeEid are
        // both 40294 - so its Relay must be the one that signs the roots.
        relay.setSigningPolicySetter(address(0x5165));
    }

    function testFullStackDeployment() public {
        MockRelay relay = _relayForStack();
        harness.runWith(_fullConfig(address(relay)), address(harness));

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

        // Timelock armed and governance nominated on both contracts
        // (two-step: the deployer remains owner until governance accepts).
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
        harness.runWith(_receiveOnly(json), address(harness));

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
        harness.runWith(json, address(harness));

        FdcVerifierDVN dvn = harness.getDeployedDvn();
        assertTrue(address(dvn) != address(0), "DVN should deploy without the key");
        assertEq(dvn.getMessageLibs().length, 0, "no message lib should be allowlisted");
    }

    function testSendLibsWithoutDstConfigsReverts() public {
        // A send library allowlisted while nothing is priced: every getFee
        // reverts UnknownDestination and no OApp can quote or send.
        // Contradictory, not merely incomplete.
        MockRelay relay = _relayForStack();
        string memory json = vm.replace(
            _fullConfig(address(relay)),
            ",\"dstConfigs\":[{\"dstEid\":40161,\"fixedUsd\":\"300000000000000000\"}]",
            ""
        );
        vm.expectRevert(bytes(_NOTHING_PRICED));
        harness.runWith(json, address(harness));
    }

    function testDstConfigsDeclaredButEmptyIsAllowed() public {
        // Same status as empty pause-role sets: a placeholder, not an error.
        // The stack comes up receive-only and every quote fails closed.
        MockRelay relay = _relayForStack();
        harness.runWith(_receiveOnly(_stackConfig(address(relay), "[]")), address(harness));

        FdcDVNFeeLib feeLib = harness.getDeployedFeeLib();
        assertTrue(address(feeLib) != address(0), "fee lib should still be deployed");
        assertEq(feeLib.dstConfigs(40161), 0, "no destination should be priced");
    }

    function testAnEmptyManifestClearsAFoundFeeLibsDestinations() public {
        // The manifest is the whole truth on adoption: declaring nothing
        // means supporting nothing, so the leftover destination is removed
        // rather than silently retained as a quotable route.
        MockRelay relay = _relayForStack();
        address existing = _placeFeeLibFor(address(harness), 40294);
        vm.prank(address(harness));
        FdcDVNFeeLib(existing).setDstConfig(40161, IFdcDVNFeeLib.DstConfig({fixedUsd: 0.3e18}));

        harness.runWith(_receiveOnly(_stackConfig(address(relay), "[]")), address(harness));

        assertEq(harness.getWiredFeeLibAddr(), existing, "found fee lib not wired");
        assertEq(FdcDVNFeeLib(existing).dstConfigs(40161), 0, "the undeclared destination survived");
        assertEq(FdcDVNFeeLib(existing).getConfiguredDstEids().length, 0, "the configured set is not empty");
    }

    // ── CREATE3 deterministic addresses ───────────────────────────────────────

    address private constant SINGLETON_FACTORY = 0xce0042B868300000d44A59004Da54A005ffdcf9f;
    bytes32 private constant CREATE3_DEPLOYER_SALT = keccak256("flare.dvn.Create3Deployer.v1");
    // Restated live pair, mirroring the script's _dvnSalt/_feeLibSalt while
    // the pins are zero. Setting the pins flips the script to the production
    // salts, so activation deliberately fails this suite until these two are
    // flipped with it.
    bytes32 private constant DVN_PROXY_SALT = keccak256("flare.dvn.verifier.rehearsal");
    bytes32 private constant FEE_LIB_PROXY_SALT = keccak256("flare.dvn.feeLib.rehearsal");
    // Restated production salts, which the pin check predicts against.
    bytes32 private constant PRODUCTION_DVN_SALT = keccak256("flare.dvn.verifier.v1");
    bytes32 private constant PRODUCTION_FEE_LIB_SALT = keccak256("flare.dvn.feeLib.v1");
    // ERC-1967 implementation slot, restated for reading found proxies.
    bytes32 private constant ERC1967_IMPLEMENTATION_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    function testProxiesLandWhereThePredictionSays() public {
        MockRelay relay = _relayForStack();

        harness.runWith(_fullConfig(address(relay)), address(harness));

        ICreate3Deployer deployer = ICreate3Deployer(harness.getCreate3());
        assertEq(
            address(deployer),
            Create2.computeAddress(
                CREATE3_DEPLOYER_SALT,
                keccak256(Create3DeployerCode.CREATION_CODE),
                SINGLETON_FACTORY
            ),
            "deployer not at its own predicted address"
        );
        // The harness is the caller here; under `forge script` broadcast it is
        // the signing account instead, which is why the salt is namespaced.
        assertEq(
            address(harness.getDeployedDvn()),
            deployer.addressOf(address(harness), DVN_PROXY_SALT),
            "DVN not at the predicted address"
        );
        assertEq(
            harness.getWiredFeeLibAddr(),
            deployer.addressOf(address(harness), FEE_LIB_PROXY_SALT),
            "fee lib not at the predicted address"
        );
    }

    function testFrozenCreationCodeMatchesTheSource() public view {
        // Only the production build settings mean anything here: coverage
        // compiles without via_ir and with instrumentation, so its recompiled
        // creation code legitimately differs from the frozen bytes.
        if (vm.isContext(VmSafe.ForgeContext.Coverage)) {
            return;
        }
        // The bytes are what addresses derive from, so if these part ways the
        // bytes win and Create3Deployer.sol is merely a stale description. Before
        // anything is deployed, re-freeze; afterwards, leave them and fix the
        // source or accept that it documents an older build.
        assertEq(
            keccak256(Create3DeployerCode.CREATION_CODE),
            keccak256(type(Create3Deployer).creationCode),
            "frozen creation code no longer matches Create3Deployer.sol"
        );
    }

    function testTheDeployerAddressIsPinned() public {
        // Restated rather than read from the script: the whole point is that a
        // build change fails here rather than silently moving every proxy.
        MockRelay relay = _relayForStack();
        harness.runWith(_fullConfig(address(relay)), address(harness));

        assertEq(
            harness.getCreate3(),
            0x4FAE96038011841666FCE9F1AB9A651aB324fC97,
            "Create3Deployer moved: bump CREATE3_DEPLOYER, and only before deploying"
        );
        assertEq(
            harness.getCreate3().codehash,
            bytes32(0x1e7149aa56cbfb78f5559312c8a648569ebf95caa9d9380bb301ac6e1a9d4667),
            "Create3Deployer runtime changed: update CREATE3_DEPLOYER_CODE_HASH with it"
        );
    }

    function testPredictionIgnoresChainIdAndNonce() public {
        MockRelay relay = _relayForStack();
        harness.runWith(_fullConfig(address(relay)), address(harness));

        ICreate3Deployer deployer = ICreate3Deployer(harness.getCreate3());
        address dvn = address(harness.getDeployedDvn());
        address feeLib = harness.getWiredFeeLibAddr();

        // What a second chain would compute for the same account and salts.
        vm.chainId(30295);
        vm.setNonce(address(harness), 99);
        assertEq(deployer.addressOf(address(harness), DVN_PROXY_SALT), dvn, "DVN address moved");
        assertEq(deployer.addressOf(address(harness), FEE_LIB_PROXY_SALT), feeLib, "fee lib address moved");
    }

    function testTwoChainsAgreeOnTheAddresses() public {
        // Two chains, modeled as two histories from one snapshot: different
        // chain ids, account nonces, implementations and constructor
        // arguments. The same (account, salt) pairs must land both proxies at
        // the same addresses, each chain keeping its own wiring behind them.
        MockRelay firstRelay = _relayForStack();
        MockRelay secondRelay = new MockRelay();
        secondRelay.setSigningPolicySetter(address(0x5165));
        uint256 snapshot = vm.snapshotState();

        vm.chainId(114);
        harness.runWith(_fullConfig(address(firstRelay)), address(harness));
        address dvn = address(harness.getDeployedDvn());
        address feeLib = harness.getWiredFeeLibAddr();
        (, address dvnImplementation) = harness.getImplementations();

        assertTrue(vm.revertToState(snapshot), "snapshot revert failed");
        vm.chainId(4242);
        vm.setNonce(address(harness), 77);
        harness.runWith(_fullConfig(address(secondRelay)), address(harness));

        assertEq(address(harness.getDeployedDvn()), dvn, "DVN address differs between chains");
        assertEq(harness.getWiredFeeLibAddr(), feeLib, "fee lib address differs between chains");
        (, address secondDvnImplementation) = harness.getImplementations();
        assertTrue(secondDvnImplementation != dvnImplementation, "the nonce bump did not move the implementation");
        assertEq(address(harness.getDeployedDvn().relay()), address(secondRelay), "second chain lost its own wiring");
    }

    function testWithoutTheSingletonFactoryTheRunAborts() public {
        // Deploying with nonce-derived addresses instead would silently break
        // the property; the remedy is to push EIP-2470's pre-signed transaction.
        vm.warp(1_000_000);
        MockRelay relay = new MockRelay();
        relay.setSigningPolicySetter(address(0xBEEF));

        vm.expectRevert(bytes("no genuine EIP-2470 factory on this chain"));
        harness.runWith(_fullConfig(address(relay)), address(harness));
    }

    function testAFactoryWithTheWrongCodeAbortsTheRun() public {
        // The factory is trusted by hash, not by address: on a counterfeit
        // chain, corrupt fork state or a wrong RPC, whatever answers at the
        // canonical address must not be handed the deployment.
        MockRelay relay = _relayForStack();
        vm.etch(SINGLETON_FACTORY, hex"60006000fd");

        vm.expectRevert(bytes("no genuine EIP-2470 factory on this chain"));
        harness.runWith(_fullConfig(address(relay)), address(harness));
    }

    function testADeployerWithTheWrongCodeAbortsTheRun() public {
        // Reuse is also by hash: CREATE2 fixes where the deployer must be,
        // not that this chain's copy of it is the frozen runtime.
        MockRelay relay = _relayForStack();
        vm.etch(0x4FAE96038011841666FCE9F1AB9A651aB324fC97, hex"60006000fd");

        vm.expectRevert(bytes("unexpected code at the Create3Deployer address"));
        harness.runWith(_fullConfig(address(relay)), address(harness));
    }

    function testTheDeployerIsReusedOnASecondRun() public {
        MockRelay relay = _relayForStack();
        harness.runWith(_fullConfig(address(relay)), address(harness));
        address deployer = harness.getCreate3();

        // A second stack on the same chain finds the deployer already there.
        DeployHarness second = new DeployHarness();
        second.runWith(_fullConfig(address(relay)), address(second));
        assertEq(second.getCreate3(), deployer, "deployer redeployed");
        assertTrue(
            address(second.getDeployedDvn()) != address(harness.getDeployedDvn()),
            "two callers reached one address"
        );
    }

    function testARealNetworkRefusesAnyOtherSigner() public {
        // The addresses only match across chains if one account signs them
        // all; a run signed by anything else must die before deploying a
        // parallel stack nothing else agrees with.
        vm.expectRevert(
            bytes("not the canonical deployer: proxy addresses derive from that account, so it must sign every chain")
        );
        harness.requireCanonicalDeployer("coston2", address(0xBAD));

        // The pinned account itself passes.
        harness.requireCanonicalDeployer("coston2", harness.canonicalDeployer());
    }

    function testLocalTakesAnySigner() public view {
        // Anvil keys are throwaways; nothing derived from them is published.
        harness.requireCanonicalDeployer("local", address(0xBAD));
    }

    function testProxyPinsMustBeSetTogether() public {
        // A partial activation - one pin set, one forgotten - must abort
        // before either prediction is consulted.
        vm.expectRevert(bytes("one proxy pin set without the other: production activation is partial"));
        harness.requirePinnedAddresses(address(0xACC), address(0xD00D), address(0));

        vm.expectRevert(bytes("one proxy pin set without the other: production activation is partial"));
        harness.requirePinnedAddresses(address(0xACC), address(0), address(0xD00D));

        // Both zero is the rehearsal phase: allowed.
        harness.requirePinnedAddresses(address(0xACC), address(0), address(0));
    }

    function testPinsFromRehearsalSaltsAbort() public {
        // The trap the pins exist for: computing them from whatever salts are
        // live. The check predicts against the production salts alone, so a
        // pin derived from the rehearsal pair can never activate anything.
        address deployer = address(0xACC);
        address dvnPin = harness.predictProxy(deployer, DVN_PROXY_SALT);
        address feeLibPin = harness.predictProxy(deployer, FEE_LIB_PROXY_SALT);

        vm.expectRevert(bytes("DVN would not land at the pinned address: wrong pin value or wrong account"));
        harness.requirePinnedAddresses(deployer, dvnPin, feeLibPin);
    }

    function testMismatchedPinsAbort() public {
        address deployer = address(0xACC);
        address dvnPin = harness.predictProxy(deployer, PRODUCTION_DVN_SALT);
        address feeLibPin = harness.predictProxy(deployer, PRODUCTION_FEE_LIB_SALT);

        // Correct pins pass: the activated state.
        harness.requirePinnedAddresses(deployer, dvnPin, feeLibPin);

        // Each prediction disagreeing aborts on its own message; a wrong
        // value or another account moves the prediction, never the pin.
        vm.expectRevert(bytes("DVN would not land at the pinned address: wrong pin value or wrong account"));
        harness.requirePinnedAddresses(deployer, feeLibPin, feeLibPin);

        vm.expectRevert(bytes("fee lib would not land at the pinned address: wrong pin value or wrong account"));
        harness.requirePinnedAddresses(deployer, dvnPin, dvnPin);

        vm.expectRevert(bytes("DVN would not land at the pinned address: wrong pin value or wrong account"));
        harness.requirePinnedAddresses(address(0xBAD), dvnPin, feeLibPin);
    }

    function testTheFrozenDeployerMustAgreeWithThePins() public {
        // The preflight predicts with the compiled OZ derivation; deployments
        // execute the frozen runtime. Production asks the frozen deployer
        // itself, so a derivation drift cannot pass the pins yet land
        // elsewhere.
        MockRelay relay = _relayForStack();
        harness.runWith(_fullConfig(address(relay)), address(harness));

        address deployer = address(0xACC);
        address dvnPin = harness.predictProxy(deployer, PRODUCTION_DVN_SALT);
        address feeLibPin = harness.predictProxy(deployer, PRODUCTION_FEE_LIB_SALT);

        // Agreement passes; zero pins are the rehearsal phase and skip.
        harness.requireDeployerAgreesWithPins(deployer, dvnPin, feeLibPin);
        harness.requireDeployerAgreesWithPins(deployer, address(0), address(0));

        vm.expectRevert(bytes("frozen deployer disagrees with the DVN pin"));
        harness.requireDeployerAgreesWithPins(deployer, feeLibPin, feeLibPin);

        vm.expectRevert(bytes("frozen deployer disagrees with the fee lib pin"));
        harness.requireDeployerAgreesWithPins(deployer, dvnPin, dvnPin);
    }

    function testDeploymentsMustLandOnActivePins() public {
        // The value deploy() returned is what everything downstream wires, so
        // it is checked against the pin directly, not only the predictions.
        harness.requireLandedOnPin(address(0xAB), address(0), "fee lib");
        harness.requireLandedOnPin(address(0xAB), address(0xAB), "fee lib");

        vm.expectRevert(bytes("fee lib landed off its production pin"));
        harness.requireLandedOnPin(address(0xAB), address(0xCD), "fee lib");
    }

    function testThePredictionMatchesTheDeployer() public {
        // The pin check restates the derivation rather than asking the
        // deployer; the two must agree or the pins would guard a fiction.
        MockRelay relay = _relayForStack();
        harness.runWith(_fullConfig(address(relay)), address(harness));

        assertEq(
            harness.predictProxy(address(harness), DVN_PROXY_SALT),
            ICreate3Deployer(harness.getCreate3()).addressOf(address(harness), DVN_PROXY_SALT),
            "restated derivation disagrees with the deployer"
        );
        assertEq(
            harness.predictProxy(address(harness), DVN_PROXY_SALT),
            address(harness.getDeployedDvn()),
            "prediction disagrees with where the DVN landed"
        );
    }

    function testAFactoryThatReportsFailureAbortsTheRun() public {
        // EIP-2470 returns zero rather than reverting when CREATE2 fails, so
        // without the landed-where check the run would carry on and every later
        // call would hit an address with no code. One constant return, so a
        // mocked call rather than a contract: the code still has to be there,
        // because the run checks the factory exists before calling it.
        MockRelay relay = _relayForStack();
        vm.mockCall(
            SINGLETON_FACTORY,
            abi.encodeWithSelector(ISingletonFactory.deploy.selector),
            abi.encode(address(0))
        );

        vm.expectRevert(bytes("Create3Deployer landed at an unexpected address"));
        harness.runWith(_fullConfig(address(relay)), address(harness));
    }

    /// @dev The real factory's runtime, not a mock: the script pins its code
    ///      hash, and EIP-2470 is stateless, so the bytes are all there is.
    function _placeSingletonFactory() private {
        if (SINGLETON_FACTORY.code.length == 0) {
            vm.etch(SINGLETON_FACTORY, SingletonFactoryCode.RUNTIME);
        }
    }

    function testDuplicateDstEidReverts() public {
        MockRelay relay = _relayForStack();
        // Both entries carry a nonzero fixedUsd so the first setDstConfig
        // succeeds and the duplicate eid is what trips the guard.
        string memory dup =
            "[{\"dstEid\":40161,\"fixedUsd\":\"1\"},{\"dstEid\":40161,\"fixedUsd\":\"2\"}]";
        vm.expectRevert(bytes("duplicate dstEid in dstConfigs"));
        harness.runWith(_stackConfig(address(relay), dup), address(harness));
    }

    function testAResumedRunFindsAndFinishesItsOwnFeeLib() public {
        // Recovery is by detection: a run that died between the proxies left
        // its fee lib at the deterministic address, deployer-owned. A rerun
        // must adopt it whole - manifest configs applied, timelock armed,
        // governance nominated, undeclared destinations reconciled away. A
        // config cannot name a fee lib address at all.
        MockRelay relay = _relayForStack();
        address existing = _placeFeeLibFor(address(harness), 40294);
        address placedImpl = address(uint160(uint256(vm.load(existing, ERC1967_IMPLEMENTATION_SLOT))));
        vm.startPrank(address(harness));
        FdcDVNFeeLib(existing).setDstConfig(40161, IFdcDVNFeeLib.DstConfig({fixedUsd: 0.9e18}));
        FdcDVNFeeLib(existing).setDstConfig(40999, IFdcDVNFeeLib.DstConfig({fixedUsd: 1e18}));
        vm.stopPrank();

        harness.runWith(_fullConfig(address(relay)), address(harness));

        assertEq(harness.getWiredFeeLibAddr(), existing, "the existing fee lib was not wired");
        assertEq(address(harness.getDeployedFeeLib()), existing, "the found lib was not adopted");
        // The old implementation's release cannot be proven, so adoption must
        // have upgraded the proxy to an implementation this run deployed.
        (address feeLibImpl, ) = harness.getImplementations();
        assertTrue(feeLibImpl != address(0), "no implementation recorded");
        assertTrue(feeLibImpl != placedImpl, "the earlier attempt's implementation was kept");
        assertEq(
            address(uint160(uint256(vm.load(existing, ERC1967_IMPLEMENTATION_SLOT)))),
            feeLibImpl,
            "the proxy was not upgraded to this run's implementation"
        );
        assertEq(address(harness.getDeployedDvn().feeLib()), existing, "DVN not wired to the existing lib");
        // The manifest wins over leftover state, and the found lib is carried
        // through timelock arming and the governance handover like any other.
        assertEq(FdcDVNFeeLib(existing).dstConfigs(40161), 0.3e18, "the manifest price was not applied");
        assertEq(FdcDVNFeeLib(existing).dstConfigs(40999), 0, "a route the manifest does not name survived");
        assertEq(FdcDVNFeeLib(existing).getTimelockDurationSeconds(), TIMELOCK_SECONDS, "timelock not armed");
        assertEq(FdcDVNFeeLib(existing).owner(), address(harness), "handover is two-step; owner must not move yet");
        assertEq(FdcDVNFeeLib(existing).pendingOwner(), GOV, "found lib was not nominated for handover");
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
        harness.runWith(json, address(harness));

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
        harness.runWith(json, address(harness));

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

        harness.runWith(json, address(harness));

        assertEq(harness.getDeployedFeeLib().fdcHomeEid(), 40294, "home eid should survive the deploy");
        assertEq(harness.getDeployedDvn().localEid(), 40161, "this chain is the mirror, not the home");
    }

    function testAFoundFeeLibExemptingADifferentChainReverts() public {
        // fdcHomeEid has no setter, so a lib from an older run - or one
        // predating the field - would keep exempting a chain that needs
        // relaying; only an upgrade with a migration could correct it, so
        // the script must refuse to adopt the mismatch.
        MockRelay relay = _relayForStack();
        _placeFeeLibFor(address(harness), 30295);
        vm.expectRevert(bytes("existing fee lib exempts a different chain from root relaying"));
        harness.runWith(_fullConfig(address(relay)), address(harness));
    }

    function testFdcHomeEidClaimedOnAMirrorChainReverts() public {
        // The dangerous direction: claiming this chain is home when its Relay is
        // a mirror exempts a destination that really does need a root relayed,
        // so every quote for it silently drops that cost.
        MockRelay relay = _relayForStack();
        relay.setSigningPolicySetter(address(0));

        vm.expectRevert(bytes("fdcHomeEid must not be this chain's eid: its Relay is a mirror"));
        harness.runWith(_fullConfig(address(relay)), address(harness));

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
        harness.runWith(json, address(harness));

        assertEq(address(harness.getDeployedDvn()), address(0), "nothing should deploy");
    }

    function testKeepDeployerAsOwnerAllowsZeroOwner() public {
        // The posture a testnet wants: no governance address exists yet and the
        // deploying key is governance. Declared, so it deploys and warns.
        MockRelay relay = _relayForStack();
        string memory json = _keepDeployerAsOwner(_fullConfig(address(relay)), address(0));

        harness.runWith(json, address(harness));

        assertEq(harness.getDeployedDvn().owner(), address(harness), "deployer should stay owner");
        assertEq(harness.getDeployedDvn().pendingOwner(), address(0), "nothing should be nominated");
    }

    function testKeepDeployerAsOwnerAllowsOwnerEqualToDeployer() public {
        // The same intent spelled the other way: `owner` names the deploying
        // key rather than being left unfilled.
        MockRelay relay = _relayForStack();
        string memory json = _keepDeployerAsOwner(_fullConfig(address(relay)), address(harness));

        harness.runWith(json, address(harness));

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
        harness.runWith(json, address(harness));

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
        harness.runWith(json, address(harness));

        assertEq(address(harness.getDeployedDvn()), address(0), "nothing should deploy");
    }

    function testDstConfigsAreReconciledOnAFoundFeeLib() public {
        // Adoption applies what the manifest declares and removes what it
        // does not: a route deleted from the manifest between the attempt and
        // the rerun must not stay quotable.
        MockRelay relay = _relayForStack();
        address existing = _placeFeeLibFor(address(harness), 40294);
        vm.prank(address(harness));
        FdcDVNFeeLib(existing).setDstConfig(40161, IFdcDVNFeeLib.DstConfig({fixedUsd: 0.3e18}));

        // A different eid and price, so both directions are visible.
        string memory json = _stackConfig(address(relay), "[{\"dstEid\":40245,\"fixedUsd\":\"900000000000000000\"}]");
        harness.runWith(_receiveOnly(json), address(harness));

        assertEq(address(harness.getDeployedFeeLib()), existing, "the found lib was not adopted");
        assertEq(FdcDVNFeeLib(existing).dstConfigs(40245), 0.9e18, "the declared config was not applied");
        assertEq(FdcDVNFeeLib(existing).dstConfigs(40161), 0, "the undeclared destination survived");
        uint32[] memory eids = FdcDVNFeeLib(existing).getConfiguredDstEids();
        assertEq(eids.length, 1, "the configured set was not reconciled");
        assertEq(eids[0], 40245, "the wrong destination survived");
    }

    function testImplementationsAreRecordedSeparatelyFromProxies() public {
        // Needed for source verification and as upgrade baselines, so they
        // must be captured, not just the proxies in front of them.
        MockRelay relay = _relayForStack();
        harness.runWith(_fullConfig(address(relay)), address(harness));

        (address feeLibImpl, address dvnImpl) = harness.getImplementations();
        assertTrue(feeLibImpl != address(0), "fee lib implementation not recorded");
        assertTrue(dvnImpl != address(0), "DVN implementation not recorded");
        assertTrue(feeLibImpl != address(harness.getDeployedFeeLib()), "fee lib impl equals its proxy");
        assertTrue(dvnImpl != address(harness.getDeployedDvn()), "DVN impl equals its proxy");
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
        harness.runWith(json, address(harness));

        FdcVerifierDVN dvn = harness.getDeployedDvn();
        assertTrue(address(dvn) != address(0), "DVN should still deploy");
        assertEq(dvn.getMessageLibs().length, 0, "no message lib should be allowlisted");
        assertFalse(dvn.isMessageLib(SEND_LIB), "send lib must not be allowlisted");
    }

    function testMissingFeeLibReverts() public {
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
        harness.runWith(json, address(harness));

        assertEq(address(harness.getDeployedDvn()), address(0), "DVN deployed with no fee lib");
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

    // ── _validateFoundFeeLib(): the adoption gates ───────────────────────────

    function testAFoundFeeLibMustBeInRecoveryPosture() public {
        // Adoption is only safe from the one state an interrupted run leaves:
        // deployer-owned, nothing pending, timelock unarmed. Each deviation
        // means a human already intervened - abort and let them finish.
        MockRelay relay = _relayForStack();
        address existing = _placeFeeLibFor(address(harness), 40294);
        string memory config = _fullConfig(address(relay));

        uint256 snapshot = vm.snapshotState();
        vm.prank(address(harness));
        FdcDVNFeeLib(existing).transferOwnership(GOV);
        vm.expectRevert(bytes("found fee lib has a pending owner: finish the earlier handover by hand"));
        harness.runWith(config, address(harness));

        vm.prank(GOV);
        FdcDVNFeeLib(existing).acceptOwnership();
        vm.expectRevert(bytes("found fee lib is not deployer-owned: finish the earlier attempt by hand"));
        harness.runWith(config, address(harness));

        assertTrue(vm.revertToState(snapshot), "snapshot revert failed");
        vm.prank(address(harness));
        FdcDVNFeeLib(existing).setTimelockDuration(60);
        vm.expectRevert(bytes("found fee lib has a timelock armed: finish the earlier attempt by hand"));
        harness.runWith(config, address(harness));
    }

    function testAFoundFeeLibMustMatchTheManifestExactly() public {
        // Any global field disagreeing means the manifest changed between the
        // attempt and the rerun; every one must abort, not reconcile.
        MockRelay relay = _relayForStack();
        address existing = _placeFeeLibFor(address(harness), 40294);
        bytes memory message = bytes(
            "found fee lib disagrees with today's manifest: fix the config or redeploy deliberately"
        );

        IIFdcDVNFeeLib.FeeLibConfig memory manifest = _manifestConfig(40294);
        harness.validateFoundFeeLib(existing, manifest);

        manifest = _manifestConfig(40294);
        manifest.srcNativeDecimals = 6;
        vm.expectRevert(message);
        harness.validateFoundFeeLib(existing, manifest);

        manifest = _manifestConfig(40294);
        manifest.priceFeed = address(0xDEAD);
        vm.expectRevert(message);
        harness.validateFoundFeeLib(existing, manifest);

        manifest = _manifestConfig(40294);
        manifest.verifyGasUnits = 1;
        vm.expectRevert(message);
        harness.validateFoundFeeLib(existing, manifest);

        manifest = _manifestConfig(40294);
        manifest.verifyCallDataSize = 1;
        vm.expectRevert(message);
        harness.validateFoundFeeLib(existing, manifest);

        manifest = _manifestConfig(40294);
        manifest.rootRelayGasUnits = 1;
        vm.expectRevert(message);
        harness.validateFoundFeeLib(existing, manifest);

        manifest = _manifestConfig(40294);
        manifest.rootRelayCallDataSize = 1;
        vm.expectRevert(message);
        harness.validateFoundFeeLib(existing, manifest);

        // The whole-run path uses the same gate.
        _relayForStack();
        string memory json = vm.replace(
            _fullConfig(address(relay)), "\"verifyGasUnits\":450000", "\"verifyGasUnits\":450001"
        );
        vm.expectRevert(message);
        harness.runWith(json, address(harness));
    }

    function testAFoundFeeLibWithAnEmptyImplementationSlotAborts() public {
        // Cannot happen to a healthy ERC-1967 proxy; if the slot reads zero,
        // whatever sits there is not what this run thinks it is adopting.
        MockRelay relay = _relayForStack();
        address existing = _placeFeeLibFor(address(harness), 40294);
        vm.store(existing, ERC1967_IMPLEMENTATION_SLOT, bytes32(0));

        vm.expectRevert(bytes("found fee lib has an empty implementation slot"));
        harness.runWith(_fullConfig(address(relay)), address(harness));
    }

    function testAnAdoptionUpgradeThatDoesNotLandAborts() public {
        // The old implementation performs the upgrade, and is exactly what
        // adoption must not trust: one that reports success while leaving
        // itself in place is caught by the slot check, not believed.
        MockRelay relay = _relayForStack();
        uint256 current = new FdcDVNFeeLib().FEE_LIB_VERSION();
        address mock = address(new FeeLibAdoptionEvasionMock(address(harness), false, current));
        _placeFeeLibProxyWith(address(harness), mock);

        vm.expectRevert(bytes("the adoption upgrade did not land: recover by hand"));
        harness.runWith(_fullConfig(address(relay)), address(harness));
    }

    function testAdoptionPostureIsRereadThroughTheNewImplementation() public {
        // This mock lies about governance while storing nothing, and its
        // upgrade genuinely lands: the pre-upgrade posture passes on the old
        // code's answers, so only the re-read through this build's code can
        // catch the empty ownership namespace behind them.
        MockRelay relay = _relayForStack();
        uint256 current = new FdcDVNFeeLib().FEE_LIB_VERSION();
        address mock = address(new FeeLibAdoptionEvasionMock(address(harness), true, current));
        _placeFeeLibProxyWith(address(harness), mock);

        vm.expectRevert(bytes("found fee lib is not deployer-owned: finish the earlier attempt by hand"));
        harness.runWith(_fullConfig(address(relay)), address(harness));
    }

    function testAFoundFeeLibPredatingTheBaselineAborts() public {
        // A build from before the enumeration sets existed can hold priced
        // destinations today's reconciliation cannot see; its missing version
        // getter is what identifies it, and adoption must refuse.
        MockRelay relay = _relayForStack();
        address mock = address(new FeeLibAdoptionEvasionMock(address(harness), true, 0));
        _placeFeeLibProxyWith(address(harness), mock);

        vm.expectRevert(bytes("found fee lib predates the recovery baseline: finish the earlier attempt by hand"));
        harness.runWith(_fullConfig(address(relay)), address(harness));
    }

    function testAFoundFeeLibOfAnotherGenerationAborts() public {
        // A future generation is refused the same way: cross-generation
        // recovery is a reviewed migration, never an accident.
        MockRelay relay = _relayForStack();
        address mock = address(new FeeLibAdoptionEvasionMock(address(harness), true, 42));
        _placeFeeLibProxyWith(address(harness), mock);

        vm.expectRevert(
            bytes("found fee lib is another recovery generation: migrate deliberately or finish by hand")
        );
        harness.runWith(_fullConfig(address(relay)), address(harness));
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
        harness.runWith(json, address(harness));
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
        harness.runWith(json, address(harness));
    }
}
