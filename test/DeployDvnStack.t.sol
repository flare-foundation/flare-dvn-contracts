// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Test} from "forge-std/Test.sol";
import {DeployDvnStack} from "../deployment/scripts/DeployDvnStack.s.sol";
import {FdcVerifierDVN} from "../contracts/dvn/implementation/FdcVerifierDVN.sol";
import {IFdcVerifierDVN} from "../contracts/userInterfaces/IFdcVerifierDVN.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {FdcDVNFeeLib} from "../contracts/dvn/implementation/FdcDVNFeeLib.sol";
import {IFdcDVNFeeLib} from "../contracts/userInterfaces/IFdcDVNFeeLib.sol";
import {MockRelay} from "./utils/MockRelay.sol";
import {MockReceiveUln302} from "./utils/MockReceiveUln302.sol";
import {KeylessCreate2DeployerCode} from "./utils/KeylessCreate2DeployerCode.sol";
import {Create2} from "@openzeppelin/contracts/utils/Create2.sol";
import {Create3FactoryCode} from "../deployment/scripts/Create3FactoryCode.sol";
import {ICreate3Factory} from "../deployment/interface/ICreate3Factory.sol";
import {MessageLibType} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/IMessageLib.sol";

/// @dev A home Relay exposing only its role: the pre-flight must need
///      nothing else from it.
contract HomeRoleOnlyRelay {
    address public signingPolicySetter = address(0x5165);
}

/// @dev A Relay predating the fee-exemption getter: everything the deploy
///      pre-flight needs except `feeExemptAddress`.
contract LegacyRelay {
    address public signingPolicySetter;

    function setSigningPolicySetter(
        address _setter
    )
        external
    {
        signingPolicySetter = _setter;
    }
}

/// @dev Answers the reads the deploy pre-flight makes of an EndpointV2.
contract StandInEndpoint {
    uint32 public eid;
    bool private registered = true;
    bool private answersSendContext = true;

    constructor(
        uint32 _eid
    ) {
        eid = _eid;
    }

    function setEid(
        uint32 _eid
    )
        external
    {
        eid = _eid;
    }

    function setRegistered(
        bool _registered
    )
        external
    {
        registered = _registered;
    }

    function setAnswersSendContext(
        bool _answers
    )
        external
    {
        answersSendContext = _answers;
    }

    function isRegisteredLibrary(address) external view returns (bool) {
        return registered;
    }

    function getSendContext() external view returns (uint32, address) {
        require(answersSendContext);
        return (0, address(0));
    }
}

/// @dev A registered message library of either kind, as `receiveUln302`.
contract StandInMessageLib {
    MessageLibType public messageLibType = MessageLibType.Receive;

    function setMessageLibType(
        MessageLibType _type
    )
        external
    {
        messageLibType = _type;
    }
}

/// @dev Calls run() as the account placed at its address: the script reads its
///      signer from msg.sender, and forge refuses to broadcast under a prank.
contract RunCaller {
    function run(
        DeployDvnStack _script,
        string calldata _network
    )
        external
    {
        _script.run(_network);
    }

    function deployImplementation(
        DeployDvnStack _script,
        string calldata _network
    )
        external
    {
        _script.deployImplementation(_network);
    }
}

/// @dev A version that reads the owner from somewhere else, as one with a
///      broken storage layout would.
contract OwnerElsewhereVerifier is FdcVerifierDVN {
    constructor(
        address _endpoint
    )
        FdcVerifierDVN(_endpoint)
    {}

    function owner() public pure override returns (address) {
        return address(0xE15E);
    }
}

/// @dev A version whose timelock executes nothing, so a call queued for it
///      is never carried out.
contract InertTimelockVerifier is FdcVerifierDVN {
    constructor(
        address _endpoint
    )
        FdcVerifierDVN(_endpoint)
    {}

    function executeTimelockedCall(bytes calldata) external pure override {}
}

// Exposes the script's internals (casts, sentinels, and the broadcast-free
// `_run`) so the orchestration can be tested with synthetic configs.
contract DeployHarness is DeployDvnStack {
    function runWith(string calldata _config, address _deployer) external {
        _run(_config, _deployer, false);
    }

    function runStagingWith(string calldata _config, address _deployer) external {
        _run(_config, _deployer, true);
    }

    function splitNetworkName(string calldata _name) external pure returns (string memory, bool) {
        return _splitNetworkName(_name);
    }

    function requirePinnedEndpoint(string calldata _config) external view {
        _requirePinnedEndpoint(_config);
    }

    function srcConfigExists(string calldata _config, uint256 _index) external view returns (bool) {
        return _srcConfigExists(_config, _index);
    }

    function dstConfigExists(string calldata _config, uint256 _index) external view returns (bool) {
        return _dstConfigExists(_config, _index);
    }

    function predictedDvn(address _deployer) external returns (address) {
        _setDeploymentMode(false);
        _resolveCreate3();
        return create3.computeAddress(_deployer, _dvnSalt());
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

    function requireCanonicalDeployer(string calldata _networkName, address _deployer) external view {
        _requireCanonicalDeployer(_networkName, _deployer);
    }

    function canonicalDeployer() external view returns (address) {
        return _canonicalDeployer();
    }

    function configuredDvnPin() external view returns (address) {
        return _configuredDvnPin();
    }

    function isMainnetChain() external view returns (bool) {
        return _isMainnetChain();
    }

    function selectForMesh(address _mainnet, address _testnet) external view returns (address) {
        return _selectForMesh(_mainnet, _testnet);
    }

    function dvnSalt() external view returns (bytes32) {
        return _dvnSalt();
    }

    function requirePinnedAddress(address _deployer, address _dvnPin) external pure {
        _requirePinnedAddress(_deployer, _dvnPin);
    }

    function predictProxy(address _deployer, bytes32 _salt) external pure returns (address) {
        return _predictProxy(_deployer, _salt);
    }

    function deployFeeLibOnly(string calldata _config, address _deployer) external {
        _deployFeeLib(_config, _deployer);
        _setDstConfigs(_config);
    }

    function effectiveDvnPin(address _configuredPin) external view returns (address) {
        return _effectiveDvnPin(_configuredPin);
    }

    function requireDeployerAgreesWithPin(address _deployer, address _dvnPin) external view {
        _requireDeployerAgreesWithPin(_deployer, _dvnPin);
    }

    function requireLandedOnPin(address _deployed, address _pin, string calldata _what) external pure {
        _requireLandedOnPin(_deployed, _pin, _what);
    }

    function checkDefaultUlnConfirmations(address _receiveUln302, uint32 _srcEid, uint16 _required)
        external view
    {
        _checkDefaultUlnConfirmations(_receiveUln302, _srcEid, _required);
    }

    function deployImplementationWith(string calldata _config) external {
        _deployImplementation(_config);
    }

    function prepareUpgradeWith(
        string calldata _config,
        address _proxy,
        address _implementation
    )
        external
        returns (bytes memory, bytes memory)
    {
        return _prepareUpgrade(_config, _proxy, _implementation);
    }

    function recordedAddress(string calldata _record, string calldata _name) external view returns (address) {
        return _recordedAddress(_record, _name);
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
        string memory json = "{\"srcConfigs\":[{\"srcEid\":1},{\"bad\":2}]}";
        assertTrue(harness.srcConfigExists(json, 0));
        assertTrue(harness.srcConfigExists(json, 1), "malformed element must still enter the loop");
        assertFalse(harness.srcConfigExists(json, 2));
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
    address private constant ENDPOINT_V2 = address(0xE7D2);
    address private constant RECEIVE_ULN_302 = address(0x0123);
    string private constant DST_ONE =
        "[{\"dstEid\":40161,\"fixedUsd\":\"300000000000000000\",\"minFeeWei\":\"0\"}]";

    function _fullConfig(address _relay) internal pure returns (string memory) {
        return string.concat(
            "{",
            "\"relay\":\"", vm.toString(_relay), "\",",
            "\"receiveUln302\":\"", vm.toString(RECEIVE_ULN_302), "\",",
            "\"endpointV2\":\"", vm.toString(ENDPOINT_V2), "\",",
            "\"localEid\":40294,",
            "\"owner\":\"", vm.toString(GOV), "\",",
            "\"timelockDurationSeconds\":", vm.toString(TIMELOCK_SECONDS), ",",
            "\"pausers\":[\"", vm.toString(PAUSER), "\"],",
            "\"unpausers\":[\"", vm.toString(UNPAUSER), "\"],",
            "\"sendLibs\":[\"", vm.toString(SEND_LIB), "\"],",
            "\"srcConfigs\":[{\"srcEid\":40161,",
            "\"fdcSourceId\":\"0x7465737445544800000000000000000000000000000000000000000000000000\",",
            "\"srcDvn\":\"", vm.toString(TESTNET_EXPECTED_DVN_PROXY), "\",",
            "\"requiredConfirmations\":2}],",
            "\"feeLib\":{\"priceFeed\":\"", vm.toString(PRICE_FEED), "\",",
            "\"srcNativeDecimals\":18,",
            "\"verifyGasUnits\":450000,\"verifyCallDataSize\":8000,",
            "\"rootRelayGasUnits\":500000,\"rootRelayCallDataSize\":5000,",
            "\"fdcHomeEid\":40294},",
            "\"dstConfigs\":[{\"dstEid\":40161,\"fixedUsd\":\"300000000000000000\",\"minFeeWei\":\"0\"}]",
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
            "\"receiveUln302\":\"", vm.toString(RECEIVE_ULN_302), "\",",
            "\"endpointV2\":\"", vm.toString(ENDPOINT_V2), "\",",
            "\"localEid\":40294,",
            "\"owner\":\"", vm.toString(GOV), "\",",
            "\"timelockDurationSeconds\":0,",
            "\"sendLibs\":[\"", vm.toString(SEND_LIB), "\"],",
            "\"srcConfigs\":[{\"srcEid\":40161,",
            "\"fdcSourceId\":\"0x7465737445544800000000000000000000000000000000000000000000000000\",",
            "\"srcDvn\":\"", vm.toString(TESTNET_EXPECTED_DVN_PROXY), "\",",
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

    function _relayForStack() internal returns (MockRelay relay) {
        _placeKeylessCreate2Deployer();
        vm.warp(1_000_000);
        relay = new MockRelay();
        // The fixtures model the FDC home chain - localEid and fdcHomeEid are
        // both 40294 - so its Relay must be the one that signs the roots.
        relay.setSigningPolicySetter(address(0x5165));
        deployCodeTo("DeployDvnStack.t.sol:StandInEndpoint", abi.encode(uint32(40294)), ENDPOINT_V2);
        deployCodeTo("DeployDvnStack.t.sol:StandInMessageLib", RECEIVE_ULN_302);
    }

    // A harness at the mesh's canonical account: the deployer is what calls
    // the factory, and an activated pin derives from that account, so only
    // from here does a run on an activated mesh reach the pin.
    function _canonicalHarness() internal returns (DeployHarness) {
        deployCodeTo("DeployDvnStack.t.sol:DeployHarness", TESTNET_CANONICAL_DEPLOYER);
        return DeployHarness(TESTNET_CANONICAL_DEPLOYER);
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
        (uint128 wiredFixedUsd, ) = feeLib.dstConfigs(40161);
        assertEq(wiredFixedUsd, 0.3e18, "dst fixedUsd");

        // DVN wired to the fee lib, send lib, source, and pause roles.
        assertEq(address(dvn.feeLib()), address(feeLib), "DVN fee lib");
        assertTrue(dvn.isMessageLib(SEND_LIB), "send lib not allowlisted");
        (bytes32 fdcSourceId, address srcDvn, uint16 confirmations) = dvn.srcConfigs(40161);
        assertEq(fdcSourceId, bytes32("testETH"), "source id");
        assertEq(srcDvn, TESTNET_EXPECTED_DVN_PROXY, "source DVN");
        assertEq(confirmations, 2, "source confirmations");
        assertTrue(dvn.isPauser(PAUSER), "pauser not granted");
        assertTrue(dvn.isUnpauser(UNPAUSER), "unpauser not granted");

        // Timelock armed and ownership handed to governance on both
        // contracts - each transfer one step and immediate, the whole
        // finalization the run's final phase.
        assertEq(feeLib.getTimelockDurationSeconds(), TIMELOCK_SECONDS, "fee lib timelock");
        assertEq(dvn.getTimelockDurationSeconds(), TIMELOCK_SECONDS, "DVN timelock");
        assertEq(feeLib.owner(), GOV, "fee lib governance not handed over");
        assertEq(dvn.owner(), GOV, "DVN governance not handed over");
    }

    function testAbsentDstConfigsBehavesLikeEmpty() public {
        // Every tracked config omits the key rather than setting [], and the
        // absent path used to return before the warning. Both must reach the
        // same state: the stack comes up with nothing priced.
        MockRelay relay = _relayForStack();
        string memory json = vm.replace(
            _fullConfig(address(relay)),
            ",\"dstConfigs\":[{\"dstEid\":40161,\"fixedUsd\":\"300000000000000000\",\"minFeeWei\":\"0\"}]",
            ""
        );
        harness.runWith(_receiveOnly(json), address(harness));

        FdcDVNFeeLib feeLib = harness.getDeployedFeeLib();
        assertTrue(address(feeLib) != address(0), "fee lib should still deploy");
        (uint128 unpricedA, ) = feeLib.dstConfigs(40161);
        assertEq(unpricedA, 0, "no destination should be priced");
        vm.expectRevert(
            abi.encodeWithSelector(IFdcDVNFeeLib.UnknownDst.selector, uint32(40161))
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
        // reverts UnknownDst and no OApp can quote or send.
        // Contradictory, not merely incomplete.
        MockRelay relay = _relayForStack();
        string memory json = vm.replace(
            _fullConfig(address(relay)),
            ",\"dstConfigs\":[{\"dstEid\":40161,\"fixedUsd\":\"300000000000000000\",\"minFeeWei\":\"0\"}]",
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
        (uint128 unpricedB, ) = feeLib.dstConfigs(40161);
        assertEq(unpricedB, 0, "no destination should be priced");
    }

    // ── CREATE3 deterministic addresses ───────────────────────────────────────

    address private constant KEYLESS_CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    bytes32 private constant CREATE3_FACTORY_SALT = keccak256("flare.create3-factory.v1");
    // Restated staging salt: what every staging and local run deploys at, the
    // harness's default chain included.
    bytes32 private constant STAGING_DVN_SALT = keccak256("flare.dvn.verifier.rehearsal.2");
    // Restated production salt, which the pin check predicts against. One
    // salt for both meshes: the factory namespaces it by the deploying
    // account, so the two canonical accounts reach two addresses.
    bytes32 private constant PRODUCTION_DVN_SALT = keccak256("flare.dvn.verifier.v1");

    // Restated activation constants, per mesh.
    address private constant MAINNET_CANONICAL_DEPLOYER = 0xE5dF05a88d575BB5c86005e1A67C6Af50Ec3a7c1;
    address private constant MAINNET_EXPECTED_DVN_PROXY = address(0);
    address private constant TESTNET_CANONICAL_DEPLOYER = 0x0952Db7ea2dF3EFA545326cC33443AFe00419981;
    address private constant TESTNET_EXPECTED_DVN_PROXY = 0xd4841C8D77CC7565a0A362fCE32fdD3142d2B583;

    function testTheDvnLandsWhereThePredictionSays() public {
        MockRelay relay = _relayForStack();

        harness.runWith(_fullConfig(address(relay)), address(harness));

        ICreate3Factory factory = ICreate3Factory(harness.getCreate3());
        assertEq(
            address(factory),
            Create2.computeAddress(
                CREATE3_FACTORY_SALT,
                keccak256(Create3FactoryCode.CREATION_CODE),
                KEYLESS_CREATE2_DEPLOYER
            ),
            "factory not at its own predicted address"
        );
        // The harness is the caller here; under `forge script` broadcast it is
        // the signing account instead, which is why the salt is namespaced.
        assertEq(
            address(harness.getDeployedDvn()),
            factory.computeAddress(address(harness), STAGING_DVN_SALT),
            "DVN not at the predicted address"
        );
    }

    function testFrozenCreationCodeHashIsPinned() public pure {
        // The factory's source lives in flare-smart-contracts-v2, so there is
        // no source here to compare against; the hash restated from the blob's
        // own provenance note pins the bytes against accidental edits. A
        // deliberate re-freeze updates both together.
        assertEq(
            keccak256(Create3FactoryCode.CREATION_CODE),
            bytes32(0x527b93054ed37ffa9db40d5b403b0c72aa7b5c50cd28a0e344a25684fbe0f567),
            "frozen creation code changed: re-freeze deliberately, and only before deploying"
        );
    }

    function testTheDeployerAddressIsPinned() public {
        // Restated rather than read from the script: the whole point is that a
        // build change fails here rather than silently moving the DVN address
        // on every chain.
        MockRelay relay = _relayForStack();
        harness.runWith(_fullConfig(address(relay)), address(harness));

        assertEq(
            harness.getCreate3(),
            0x51a24B38b2a5793F65258Fd37EE92706FadeFE96,
            "Create3Factory moved: bump CREATE3_FACTORY, and only before deploying"
        );
        assertEq(
            harness.getCreate3().codehash,
            bytes32(0x0a117137c9c565cf27bc0aa3041fdac794f8dd6590d76119899ae80b8eae52b4),
            "Create3Factory runtime changed: update CREATE3_FACTORY_CODE_HASH with it"
        );
    }

    function testPredictionIgnoresChainIdAndNonce() public {
        MockRelay relay = _relayForStack();
        harness.runWith(_fullConfig(address(relay)), address(harness));

        ICreate3Factory factory = ICreate3Factory(harness.getCreate3());
        address dvn = address(harness.getDeployedDvn());

        // What a second chain would compute for the same account and salt.
        vm.chainId(30295);
        vm.setNonce(address(harness), 99);
        assertEq(factory.computeAddress(address(harness), STAGING_DVN_SALT), dvn, "DVN address moved");
    }

    function testARerunAfterAnInterruptedBroadcastDeploysFresh() public {
        // The state a run that died before the DVN leaves behind, produced by
        // the production path itself so both attempts are CREATEd by the same
        // deployer. The rerun - valid only after a confirmed failure with no
        // in-flight DVN transaction - must deploy fresh at the advanced
        // nonce, never reuse, and leave the orphan exactly as the failed
        // attempt did.
        MockRelay relay = _relayForStack();
        string memory config = _fullConfig(address(relay));
        harness.deployFeeLibOnly(config, address(harness));
        FdcDVNFeeLib orphan = harness.getDeployedFeeLib();
        (uint128 orphanPriced, ) = orphan.dstConfigs(40161);
        assertEq(orphanPriced, 0.3e18, "the interrupted attempt should have priced 40161");

        harness.runWith(config, address(harness));

        FdcDVNFeeLib fresh = harness.getDeployedFeeLib();
        assertTrue(address(fresh) != address(orphan), "the rerun reused the orphan");
        assertEq(address(harness.getDeployedDvn().feeLib()), address(fresh), "DVN not wired to the fresh lib");
        (uint128 freshPriced, ) = fresh.dstConfigs(40161);
        assertEq(freshPriced, 0.3e18, "the fresh lib was not configured");
        assertEq(fresh.owner(), GOV, "the handover missed the fresh lib");
        assertEq(orphan.owner(), address(harness), "the orphan's governance was disturbed");
        (uint128 orphanKept, ) = orphan.dstConfigs(40161);
        assertEq(orphanKept, 0.3e18, "the orphan's config was disturbed");
    }

    function testTwoChainsAgreeOnTheDvnAddress() public {
        // Two chains, modeled as two histories from one snapshot: different
        // chain ids, account nonces, implementations and constructor
        // arguments. The same (account, salt) pair must land the DVN at the
        // same address - it is what OApps configure - while the fee lib is
        // an ordinary nonce deployment that lands wherever it lands.
        MockRelay firstRelay = _relayForStack();
        MockRelay secondRelay = new MockRelay();
        secondRelay.setSigningPolicySetter(address(0x5165));
        DeployHarness canonical = _canonicalHarness();
        uint256 snapshot = vm.snapshotState();

        vm.chainId(114);
        canonical.runWith(_fullConfig(address(firstRelay)), address(canonical));
        address dvn = address(canonical.getDeployedDvn());
        address feeLib = canonical.getWiredFeeLibAddr();
        (, address dvnImplementation) = canonical.getImplementations();

        assertTrue(vm.revertToState(snapshot), "snapshot revert failed");
        vm.chainId(4242);
        vm.setNonce(address(canonical), 77);
        canonical.runWith(_fullConfig(address(secondRelay)), address(canonical));

        assertEq(address(canonical.getDeployedDvn()), dvn, "DVN address differs between chains");
        // Deploying from the canonical account, so the agreed address is the
        // mesh's pin - checked here rather than only where the run aborts.
        assertEq(dvn, TESTNET_EXPECTED_DVN_PROXY, "the agreed address is not the mesh's pin");
        // Nonce-derived on purpose: the bumped nonce moves it, like the
        // implementations, and nothing external cares.
        assertTrue(canonical.getWiredFeeLibAddr() != feeLib, "the fee lib followed a salt, not the nonce");
        (, address secondDvnImplementation) = canonical.getImplementations();
        assertTrue(secondDvnImplementation != dvnImplementation, "the nonce bump did not move the implementation");
        assertEq(
            address(canonical.getDeployedDvn().relay()),
            address(secondRelay),
            "second chain lost its own wiring"
        );
    }

    function testAHomeRelayNeedsOnlyItsRoleGetter() public {
        // The pre-flight asks a home Relay for nothing but its role: a
        // contract exposing only signingPolicySetter deploys, proving no
        // fee or predecessor getter is queried.
        _placeKeylessCreate2Deployer();
        vm.warp(1_000_000);
        HomeRoleOnlyRelay relay = new HomeRoleOnlyRelay();
        deployCodeTo("DeployDvnStack.t.sol:StandInEndpoint", abi.encode(uint32(40294)), ENDPOINT_V2);
        deployCodeTo("DeployDvnStack.t.sol:StandInMessageLib", RECEIVE_ULN_302);

        harness.runWith(_fullConfig(address(relay)), address(harness));

        assertTrue(address(harness.getDeployedDvn()) != address(0), "stack did not deploy");
    }

    function testAMirrorWithoutTheFeeExemptionGetterAbortsTheRun() public {
        // A legacy mirror cannot express the exemption at all, so the
        // pre-flight cannot prove the zero-charge invariant: the exemption
        // read reverts on the empty response and the run must not reach a
        // deployment.
        _placeKeylessCreate2Deployer();
        vm.warp(1_000_000);
        LegacyRelay relay = new LegacyRelay();
        string memory json = vm.replace(
            _fullConfig(address(relay)),
            "\"localEid\":40294",
            "\"localEid\":40161"
        );

        vm.expectRevert();
        harness.runWith(json, address(harness));
        assertEq(address(harness.getDeployedDvn()), address(0), "the DVN was deployed anyway");
    }

    function testAnExemptMirrorWithANonzeroPostedFeeDeploys() public {
        // The exemption is the mirror mechanism: the posted fee may be
        // nonzero for other callers while the DVN's effective charge is zero.
        MockRelay relay = _relayForStack();
        relay.setSigningPolicySetter(address(0));
        relay.setFee(200, 1 ether);
        relay.setFeeExempt(harness.predictedDvn(address(harness)), true);
        string memory json = vm.replace(
            _fullConfig(address(relay)),
            "\"localEid\":40294",
            "\"localEid\":40161"
        );

        StandInEndpoint(ENDPOINT_V2).setEid(40161);
        harness.runWith(json, address(harness));

        assertTrue(address(harness.getDeployedDvn()) != address(0), "stack did not deploy");
    }

    function testWithoutTheKeylessDeployerTheRunAborts() public {
        // Deploying with nonce-derived addresses instead would silently break
        // the property; the remedy is to push the deployer's pre-signed
        // transaction. Forge's test EVM ships the deployer built in, so its
        // absence has to be manufactured.
        vm.warp(1_000_000);
        MockRelay relay = new MockRelay();
        relay.setSigningPolicySetter(address(0xBEEF));
        vm.etch(KEYLESS_CREATE2_DEPLOYER, hex"");

        vm.expectRevert(bytes("no genuine keyless CREATE2 deployer on this chain"));
        harness.runWith(_fullConfig(address(relay)), address(harness));
    }

    function testAKeylessDeployerWithTheWrongCodeAbortsTheRun() public {
        // The deployer is trusted by hash, not by address: on a counterfeit
        // chain, corrupt fork state or a wrong RPC, whatever answers at the
        // canonical address must not be handed the deployment.
        MockRelay relay = _relayForStack();
        vm.etch(KEYLESS_CREATE2_DEPLOYER, hex"60006000fd");

        vm.expectRevert(bytes("no genuine keyless CREATE2 deployer on this chain"));
        harness.runWith(_fullConfig(address(relay)), address(harness));
    }

    function testAFactoryWithTheWrongCodeAbortsTheRun() public {
        // Reuse is also by hash: CREATE2 fixes where the factory must be,
        // not that this chain's copy of it is the frozen runtime.
        MockRelay relay = _relayForStack();
        vm.etch(0x51a24B38b2a5793F65258Fd37EE92706FadeFE96, hex"60006000fd");

        vm.expectRevert(bytes("unexpected code at the Create3Factory address"));
        harness.runWith(_fullConfig(address(relay)), address(harness));
    }

    function testTheFactoryIsReusedOnASecondRun() public {
        MockRelay relay = _relayForStack();
        harness.runWith(_fullConfig(address(relay)), address(harness));
        address factory = harness.getCreate3();

        // A second stack on the same chain finds the factory already there.
        DeployHarness second = new DeployHarness();
        second.runWith(_fullConfig(address(relay)), address(second));
        assertEq(second.getCreate3(), factory, "factory redeployed");
        assertTrue(
            address(second.getDeployedDvn()) != address(harness.getDeployedDvn()),
            "two callers reached one address"
        );
    }

    function testARealNetworkRefusesAnyOtherSigner() public {
        // The addresses only match across a mesh if one account signs them
        // all; a run signed by anything else must die before deploying a
        // parallel stack nothing else agrees with.
        vm.expectRevert(
            bytes(
                "not this mesh's canonical deployer: the DVN address derives from that account, so it must sign"
                " every chain in the mesh"
            )
        );
        harness.requireCanonicalDeployer("coston2", address(0xBAD));

        // The pinned account itself passes.
        harness.requireCanonicalDeployer("coston2", harness.canonicalDeployer());
    }

    function testTheMeshFollowsTheChainId() public {
        // The two meshes are separated by their deploying accounts, so which
        // account a run is measured against follows from the chain id alone.
        // An unlisted chain reads as testnet, which fails closed.
        uint256[3] memory mainnets = [uint256(14), 1, 42161];
        for (uint256 i = 0; i < mainnets.length; i++) {
            vm.chainId(mainnets[i]);
            assertTrue(harness.isMainnetChain(), "mainnet chain id read as testnet");
        }

        // Songbird (19) sits with the testnets deliberately: LayerZero has no
        // endpoint there yet, so it is not in the mainnet mesh.
        uint256[5] memory testnets = [uint256(114), 11155111, 421614, 31337, 19];
        for (uint256 i = 0; i < testnets.length; i++) {
            vm.chainId(testnets[i]);
            assertFalse(harness.isMainnetChain(), "testnet chain id read as mainnet");
        }

        vm.chainId(999_999);
        assertFalse(harness.isMainnetChain(), "an unlisted chain must not read as mainnet");
    }

    function testTheMeshSelectionPicksTheMatchingValue() public {
        // Driven with distinct values, since both meshes' real constants are
        // still zero and would make either branch look right.
        address mainnetValue = address(0xAAAA);
        address testnetValue = address(0xBBBB);

        vm.chainId(14);
        assertEq(harness.selectForMesh(mainnetValue, testnetValue), mainnetValue, "mainnet took the testnet value");

        vm.chainId(114);
        assertEq(harness.selectForMesh(mainnetValue, testnetValue), testnetValue, "testnet took the mainnet value");
    }

    function testEachMeshIsMeasuredAgainstItsOwnAccountAndPin() public {
        // Restated, so filling either mesh's constants without updating the
        // other's checks fails here rather than at a deployment.
        vm.chainId(14);
        assertEq(harness.canonicalDeployer(), MAINNET_CANONICAL_DEPLOYER, "mainnet took the wrong account");
        assertEq(harness.configuredDvnPin(), MAINNET_EXPECTED_DVN_PROXY, "mainnet took the wrong pin");

        vm.chainId(114);
        assertEq(harness.canonicalDeployer(), TESTNET_CANONICAL_DEPLOYER, "testnet took the wrong account");
        assertEq(harness.configuredDvnPin(), TESTNET_EXPECTED_DVN_PROXY, "testnet took the wrong pin");
    }

    function testLocalTakesAnySigner() public view {
        // Anvil keys are throwaways; nothing derived from them is published.
        harness.requireCanonicalDeployer("local", address(0xBAD));
    }

    function testLocalTreatsThePinAsInactive() public {
        // The mode is resolved inside _run - the one path run() and this
        // harness share, so run() cannot forget it. Local must see no pin at
        // all (an activated pin derives from the canonical account, which no
        // anvil signer can satisfy); a production run on any other chain id
        // keeps it.
        MockRelay relay = _relayForStack();
        vm.chainId(114);
        DeployHarness canonical = _canonicalHarness();
        canonical.runWith(_fullConfig(address(relay)), address(canonical));
        assertEq(canonical.effectiveDvnPin(address(0xD00D)), address(0xD00D), "non-local must keep the pin");

        vm.chainId(31337);
        DeployHarness second = new DeployHarness();
        second.runWith(_fullConfig(address(relay)), address(second));
        assertEq(second.effectiveDvnPin(address(0xD00D)), address(0), "local must see no pin");
    }

    function testAStagingRunIgnoresAnActivatedPin() public {
        // Staging runs beside production for good, so an activated mesh must
        // still deploy it: at the staging salt, held to no pin.
        MockRelay relay = _relayForStack();
        vm.chainId(114);
        DeployHarness canonical = _canonicalHarness();
        canonical.runStagingWith(_fullConfig(address(relay)), address(canonical));

        address dvn = address(canonical.getDeployedDvn());
        assertEq(dvn, canonical.predictProxy(address(canonical), STAGING_DVN_SALT), "staging left its salt");
        assertTrue(dvn != TESTNET_EXPECTED_DVN_PROXY, "staging reached the production address");
        assertEq(canonical.effectiveDvnPin(address(0xD00D)), address(0), "staging must see no pin");
    }

    function testAProductionRunNeedsTheMeshPin() public {
        // The mainnet mesh has no pin yet, so there is no production address
        // to hold a run to: a plain network name must stop before deploying.
        MockRelay relay = _relayForStack();
        vm.chainId(14);
        vm.expectRevert(bytes("no production pin on this mesh: deploy <network>-staging, or set the pin"));
        harness.runWith(_fullConfig(address(relay)), address(harness));
    }

    function testAStagingRunNeedsNoMeshPin() public {
        MockRelay relay = _relayForStack();
        vm.chainId(14);
        harness.runStagingWith(_fullConfig(address(relay)), address(harness));

        assertEq(
            address(harness.getDeployedDvn()),
            harness.predictProxy(address(harness), STAGING_DVN_SALT),
            "staging left its salt"
        );
    }

    function testTheStagingSuffixNamesItsChain() public view {
        (string memory chain, bool staging) = harness.splitNetworkName("flare-staging");
        assertEq(chain, "flare");
        assertTrue(staging, "flare-staging read as production");

        (chain, staging) = harness.splitNetworkName("arbitrum-sepolia-staging");
        assertEq(chain, "arbitrum-sepolia");
        assertTrue(staging, "arbitrum-sepolia-staging read as production");

        (chain, staging) = harness.splitNetworkName("arbitrum-sepolia");
        assertEq(chain, "arbitrum-sepolia");
        assertFalse(staging, "a dashed chain read as staging");

        // A suffix with no chain in front, or a near miss, is no staging
        // name: it stays whole and fails the chain check.
        (chain, staging) = harness.splitNetworkName("-staging");
        assertEq(chain, "-staging");
        assertFalse(staging, "a bare suffix read as staging");

        (chain, staging) = harness.splitNetworkName("flare-staged");
        assertEq(chain, "flare-staged");
        assertFalse(staging, "a near-miss suffix read as staging");
    }

    function testAPinFromTheStagingSaltAborts() public {
        // The trap the pin exists for: computing it from whatever salt is
        // live. The check predicts against the production salt alone, so a
        // pin derived from the staging salt can never activate anything.
        address deployer = address(0xACC);
        address stagingPin = harness.predictProxy(deployer, STAGING_DVN_SALT);

        vm.expectRevert(bytes("DVN would not land at the pinned address: wrong pin value or wrong account"));
        harness.requirePinnedAddress(deployer, stagingPin);
    }

    function testAMismatchedPinAborts() public {
        address deployer = address(0xACC);
        address dvnPin = harness.predictProxy(deployer, PRODUCTION_DVN_SALT);

        // The correct pin passes (the activated state); zero checks nothing.
        harness.requirePinnedAddress(deployer, dvnPin);
        harness.requirePinnedAddress(deployer, address(0));

        // A wrong value or another account moves the prediction, never the
        // pin.
        vm.expectRevert(bytes("DVN would not land at the pinned address: wrong pin value or wrong account"));
        harness.requirePinnedAddress(deployer, address(0xD00D));

        vm.expectRevert(bytes("DVN would not land at the pinned address: wrong pin value or wrong account"));
        harness.requirePinnedAddress(address(0xBAD), dvnPin);
    }

    function testTheFrozenFactoryMustAgreeWithThePins() public {
        // The preflight predicts with the compiled OZ derivation; deployments
        // execute the frozen runtime. Production asks the frozen factory
        // itself, so a derivation drift cannot pass the pins yet land
        // elsewhere.
        MockRelay relay = _relayForStack();
        harness.runWith(_fullConfig(address(relay)), address(harness));

        address deployer = address(0xACC);
        address dvnPin = harness.predictProxy(deployer, PRODUCTION_DVN_SALT);

        // Agreement passes; a zero pin, which staging runs see, skips.
        harness.requireDeployerAgreesWithPin(deployer, dvnPin);
        harness.requireDeployerAgreesWithPin(deployer, address(0));

        vm.expectRevert(bytes("frozen factory disagrees with the DVN pin"));
        harness.requireDeployerAgreesWithPin(deployer, address(0xD00D));
    }

    function testDeploymentsMustLandOnActivePins() public {
        // The value deploy() returned is what everything downstream wires, so
        // it is checked against the pin directly, not only the predictions.
        harness.requireLandedOnPin(address(0xAB), address(0), "DVN");
        harness.requireLandedOnPin(address(0xAB), address(0xAB), "DVN");

        vm.expectRevert(bytes("DVN landed off its production pin"));
        harness.requireLandedOnPin(address(0xAB), address(0xCD), "DVN");
    }

    function testThePredictionMatchesTheDeployer() public {
        // The pin check restates the derivation rather than asking the
        // deployer; the two must agree or the pins would guard a fiction.
        MockRelay relay = _relayForStack();
        harness.runWith(_fullConfig(address(relay)), address(harness));

        assertEq(
            harness.predictProxy(address(harness), STAGING_DVN_SALT),
            ICreate3Factory(harness.getCreate3()).computeAddress(address(harness), STAGING_DVN_SALT),
            "restated derivation disagrees with the deployer"
        );
        assertEq(
            harness.predictProxy(address(harness), STAGING_DVN_SALT),
            address(harness.getDeployedDvn()),
            "prediction disagrees with where the DVN landed"
        );
    }

    function testAKeylessDeployerThatRevertsAbortsTheRun() public {
        // The deployer reverts when its inner CREATE2 fails (a taken salt, a
        // reverting constructor); the run must stop there, not carry on to
        // an address with no code. Empty match data mocks every call.
        MockRelay relay = _relayForStack();
        vm.mockCallRevert(KEYLESS_CREATE2_DEPLOYER, bytes(""), bytes(""));

        vm.expectRevert(bytes("keyless CREATE2 deployer rejected the deployment"));
        harness.runWith(_fullConfig(address(relay)), address(harness));
    }

    function testAKeylessDeployerReturningGarbageAbortsTheRun() public {
        // The deployer returns the deployed address as 20 raw bytes; anything
        // else means whatever answered is not the genuine deployer mid-call.
        // An ABI-encoded word is the plausible wrong shape.
        MockRelay relay = _relayForStack();
        vm.mockCall(KEYLESS_CREATE2_DEPLOYER, bytes(""), abi.encode(address(0)));

        vm.expectRevert(bytes("unexpected return from the keyless CREATE2 deployer"));
        harness.runWith(_fullConfig(address(relay)), address(harness));
    }

    function testAKeylessDeployerAnsweringOffPredictionAbortsTheRun() public {
        // A well-shaped 20-byte answer that is not the predicted address:
        // the run must abort before wiring anything to it.
        MockRelay relay = _relayForStack();
        vm.mockCall(KEYLESS_CREATE2_DEPLOYER, bytes(""), abi.encodePacked(address(0xBAD)));

        vm.expectRevert(bytes("Create3Factory landed at an unexpected address"));
        harness.runWith(_fullConfig(address(relay)), address(harness));
    }

    /// @dev The real deployer's runtime, not a mock: the script pins its code
    ///      hash, and the deployer is stateless, so the bytes are all there is.
    function _placeKeylessCreate2Deployer() private {
        if (KEYLESS_CREATE2_DEPLOYER.code.length == 0) {
            vm.etch(KEYLESS_CREATE2_DEPLOYER, KeylessCreate2DeployerCode.RUNTIME);
        }
    }

    function testDstConfigMinFeeWeiIsApplied() public {
        MockRelay relay = _relayForStack();
        string memory json = vm.replace(
            _fullConfig(address(relay)),
            "\"minFeeWei\":\"0\"",
            "\"minFeeWei\":\"5000000000000000000\""
        );
        harness.runWith(json, address(harness));

        (uint128 fixedUsd, uint128 minFeeWei) = harness.getDeployedFeeLib().dstConfigs(40161);
        assertEq(fixedUsd, 0.3e18, "fixedUsd lost beside the floor");
        assertEq(minFeeWei, 5e18, "the declared floor was not applied");
    }

    function testDstConfigWithoutMinFeeWeiAborts() public {
        // Required, not defaulted: a floorless destination must say zero out
        // loud, so a forgotten floor is a parse revert rather than a silently
        // unguarded route.
        MockRelay relay = _relayForStack();
        string memory json = vm.replace(_fullConfig(address(relay)), ",\"minFeeWei\":\"0\"", "");
        vm.expectRevert();
        harness.runWith(json, address(harness));
    }

    function testDuplicateDstEidReverts() public {
        MockRelay relay = _relayForStack();
        // Both entries carry a nonzero fixedUsd so the first setDstConfigs
        // succeeds and the duplicate eid is what trips the guard.
        string memory dup = string.concat(
            "[{\"dstEid\":40161,\"fixedUsd\":\"1\",\"minFeeWei\":\"0\"},",
            "{\"dstEid\":40161,\"fixedUsd\":\"2\",\"minFeeWei\":\"0\"}]"
        );
        vm.expectRevert(bytes("duplicate dstEid in dstConfigs"));
        harness.runWith(_stackConfig(address(relay), dup), address(harness));
    }

    function testDuplicateSrcEidReverts() public {
        MockRelay relay = _relayForStack();
        // setSrcConfigs is an upsert, so nothing on-chain rejects a repeated
        // srcEid; the script is the only place a duplicated source is caught.
        string memory srcConfig = string.concat(
            "{\"srcEid\":40161,",
            "\"fdcSourceId\":\"0x7465737445544800000000000000000000000000000000000000000000000000\",",
            "\"srcDvn\":\"", vm.toString(TESTNET_EXPECTED_DVN_PROXY), "\",",
            "\"requiredConfirmations\":2}"
        );
        string memory json = vm.replace(
            _fullConfig(address(relay)),
            string.concat("\"srcConfigs\":[", srcConfig, "]"),
            string.concat("\"srcConfigs\":[", srcConfig, ",", srcConfig, "]")
        );
        vm.expectRevert(bytes("duplicate srcEid in srcConfigs"));
        harness.runWith(json, address(harness));
    }

    function testZeroOwnerRevertsBeforeAnythingIsDeployed() public {
        // A zero owner makes _handOver skip transferOwnership, so the handover
        // never happens and the deployer stays owner. The pre-flight must
        // catch it before the first deployment, not after three.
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
        // A mirror must fee-exempt the DVN's address before it verifies, and
        // the pre-flight enforces that against the predicted address.
        relay.setFeeExempt(harness.predictedDvn(address(harness)), true);
        string memory json = vm.replace(
            _fullConfig(address(relay)),
            "\"localEid\":40294",
            "\"localEid\":40161"
        );

        StandInEndpoint(ENDPOINT_V2).setEid(40161);
        harness.runWith(json, address(harness));

        assertEq(harness.getDeployedFeeLib().fdcHomeEid(), 40294, "home eid should survive the deploy");
        assertEq(harness.getDeployedDvn().localEid(), 40161, "this chain is the mirror, not the home");
    }

    function testFdcHomeEidClaimedOnAMirrorChainReverts() public {
        // The dangerous direction: claiming this chain is home when its Relay is
        // a mirror exempts a destination that really does need a root relayed,
        // so every quote for it silently drops that cost.
        MockRelay relay = _relayForStack();
        relay.setSigningPolicySetter(address(0));
        // Exempt the predicted DVN so the earlier fee pre-flight passes and
        // the check under test is the one that fires.
        relay.setFeeExempt(harness.predictedDvn(address(harness)), true);

        vm.expectRevert(bytes("fdcHomeEid must not be this chain's eid: its Relay is a mirror"));
        harness.runWith(_fullConfig(address(relay)), address(harness));

        assertEq(address(harness.getDeployedDvn()), address(0), "nothing should deploy");
    }

    function testMirrorWithoutDvnExemptionReverts() public {
        // verifyPacket sends no value, so a mirror that has not exempted the
        // DVN's (predicted) address cannot serve it; the run must stop before
        // anything deploys.
        MockRelay relay = _relayForStack();
        relay.setSigningPolicySetter(address(0));
        string memory json = vm.replace(
            _fullConfig(address(relay)),
            "\"localEid\":40294",
            "\"localEid\":40161"
        );

        vm.expectRevert(bytes("mirror Relay does not fee-exempt this DVN's address: seed the exemption first"));
        harness.runWith(json, address(harness));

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
    }

    function testKeepDeployerAsOwnerAllowsOwnerEqualToDeployer() public {
        // The same intent spelled the other way: `owner` names the deploying
        // key rather than being left unfilled.
        MockRelay relay = _relayForStack();
        string memory json = _keepDeployerAsOwner(_fullConfig(address(relay)), address(harness));

        harness.runWith(json, address(harness));

        assertEq(harness.getDeployedDvn().owner(), address(harness), "deployer should stay owner");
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
        // What a chain FDC cannot attest ships: no source id exists for it, so
        // it may only receive. The DVN must still come up, with assignJob shut.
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
        vm.expectRevert(bytes("feeLib missing: a DVN cannot be deployed without a pricing hook"));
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
        vm.chainId(421614);
        assertEq(harness.network(), "arbitrum-sepolia");
        vm.chainId(14);
        assertEq(harness.network(), "flare");
        vm.chainId(1);
        assertEq(harness.network(), "ethereum");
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

    function testAStagingNameIsCheckedAgainstItsChain() public {
        // The suffix only selects the stack; the chain in front of it must
        // still be the one behind the RPC.
        vm.chainId(11155111);
        vm.expectRevert(bytes("network mismatch: asked for coston2-staging, the RPC is sepolia"));
        harness.run("coston2-staging");
    }

    function testAStagingNameOnItsOwnChainPassesTheNetworkCheck() public {
        // Compared whole, the name would never match a chain. The run gets as
        // far as the signer check, which this harness fails.
        vm.chainId(11155111);
        vm.expectRevert(
            bytes(
                "not this mesh's canonical deployer: the DVN address derives from that account, so it must sign"
                " every chain in the mesh"
            )
        );
        harness.run("sepolia-staging");
    }

    function testFlareStagingLandsAtThePublishedStagingAddress() public {
        // The whole of run() against the tracked config. The mainnet pin is
        // zero, so only a name that reaches _run as staging deploys at all.
        // Flare's Relay is the home one, so its stand-in needs only that role.
        _placeKeylessCreate2Deployer();
        deployCodeTo("DeployDvnStack.t.sol:HomeRoleOnlyRelay", 0x5A2Eb0cdB4Aa8253924a488A77EdfD24Bb64407f);
        deployCodeTo(
            "DeployDvnStack.t.sol:StandInEndpoint",
            abi.encode(uint32(30295)),
            0x1a44076050125825900e736c501f859c50fE728c
        );
        deployCodeTo("DeployDvnStack.t.sol:StandInMessageLib", 0x2367325334447C5E1E0f1b3a6fB947b262F58312);
        vm.chainId(14);

        deployCodeTo("DeployDvnStack.t.sol:RunCaller", MAINNET_CANONICAL_DEPLOYER);
        RunCaller(MAINNET_CANONICAL_DEPLOYER).run(harness, "flare-staging");

        FdcVerifierDVN dvn = harness.getDeployedDvn();
        assertEq(address(dvn), 0x6C15C9444fAcBEC835A55131bC68373d88a37e61, "staging left its published address");
        assertEq(dvn.owner(), 0x11d8748Aac5cb5cdBc3774CB28A92F62a0391551, "staging was not handed to its Safe");
    }

    // ── _checkEndpoint() ─────────────────────────────────────────────────────

    function testEndpointWithoutCodeReverts() public {
        MockRelay relay = _relayForStack();
        vm.etch(ENDPOINT_V2, "");
        vm.expectRevert(bytes("endpointV2 has no code"));
        harness.runWith(_fullConfig(address(relay)), address(harness));
    }

    function testEndpointOfAnotherChainReverts() public {
        MockRelay relay = _relayForStack();
        StandInEndpoint(ENDPOINT_V2).setEid(40161);
        vm.expectRevert(bytes("endpointV2 reports another eid than localEid"));
        harness.runWith(_fullConfig(address(relay)), address(harness));
    }

    function testEndpointWithoutTheReceiveLibraryReverts() public {
        MockRelay relay = _relayForStack();
        StandInEndpoint(ENDPOINT_V2).setRegistered(false);
        vm.expectRevert(bytes("receiveUln302 is not registered on endpointV2"));
        harness.runWith(_fullConfig(address(relay)), address(harness));
    }

    function testARegisteredSendLibraryAsReceiveUln302Reverts() public {
        // Registered, so only the library-type check can refuse it.
        MockRelay relay = _relayForStack();
        StandInMessageLib(RECEIVE_ULN_302).setMessageLibType(MessageLibType.Send);
        vm.expectRevert(bytes("receiveUln302 is not a receive library"));
        harness.runWith(_fullConfig(address(relay)), address(harness));
    }

    function testEndpointWithoutSendContextReverts() public {
        MockRelay relay = _relayForStack();
        StandInEndpoint(ENDPOINT_V2).setAnswersSendContext(false);
        vm.expectRevert(bytes("endpointV2 does not answer getSendContext"));
        harness.runWith(_fullConfig(address(relay)), address(harness));
    }

    function testAnEndpointOffThePinReverts() public {
        vm.chainId(114);
        vm.expectRevert(bytes("endpointV2 is not this chain's pinned EndpointV2"));
        harness.requirePinnedEndpoint(_fullConfig(address(0x5E1A)));
    }

    function testAChainWithoutAPinReverts() public {
        vm.chainId(8453);
        vm.expectRevert(bytes("no EndpointV2 pinned for this chain"));
        harness.requirePinnedEndpoint(_fullConfig(address(0x5E1A)));
    }

    function testLocalHasNoEndpointPin() public view {
        harness.requirePinnedEndpoint(_fullConfig(address(0x5E1A)));
    }

    function testEveryTrackedConfigNamesThePinnedEndpoint() public {
        string[5] memory networks = ["coston2", "sepolia", "arbitrum-sepolia", "flare-staging", "ethereum-staging"];
        uint256[5] memory chainIds = [uint256(114), 11155111, 421614, 14, 1];
        for (uint256 i = 0; i < networks.length; i++) {
            vm.chainId(chainIds[i]);
            harness.requirePinnedEndpoint(
                vm.readFile(string.concat("deployment/chain-config/", networks[i], ".json"))
            );
        }
    }

    function testASourceOffTheMeshAbortsAPinnedRun() public {
        // Another stack's address, staging's say: same chain and FDC source,
        // so only the mesh check tells the two apart.
        MockRelay relay = _relayForStack();
        DeployHarness canonical = _canonicalHarness();
        vm.chainId(114);
        string memory json = vm.replace(
            _fullConfig(address(relay)),
            vm.toString(TESTNET_EXPECTED_DVN_PROXY),
            vm.toString(address(0x6C15C9444fAcBEC835A55131bC68373d88a37e61))
        );
        vm.expectRevert(bytes("srcDvn is not this mesh's DVN"));
        canonical.runWith(json, address(canonical));
    }

    function testTheImplementationHoldsTheConfiguredEndpoint() public {
        MockRelay relay = _relayForStack();
        harness.runWith(_fullConfig(address(relay)), address(harness));
        assertEq(harness.getDeployedDvn().endpoint(), ENDPOINT_V2, "proxy reads another endpoint");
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

    function testMalformedDstConfigElementRevertsLoudly() public {
        // The destination sentinel's mirror of the source one: a typo'd
        // element must abort the whole run rather than silently truncating
        // the loop and leaving that destination unpriced. Exercised through a
        // complete deployment, since `_dstConfigExists` alone is unit tested.
        MockRelay relay = _relayForStack();
        string memory json = vm.replace(
            _fullConfig(address(relay)),
            ",\"minFeeWei\":\"0\"}]",
            ",\"minFeeWei\":\"0\"},{\"dstEidTypo\":40245}]"
        );
        // Proves the abort is the element being parsed, not the loop stopping
        // short of it: the sentinel keys on element existence, so a typo'd
        // element still enters the loop and dies on its own field parse.
        assertTrue(harness.dstConfigExists(json, 1), "malformed element must still enter the loop");

        // No selector, for the reason given on the source-side test: the abort
        // is Foundry's own parse failure.
        vm.expectRevert();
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

    // ── deployImplementation() ───────────────────────────────────────────────

    function testAnImplementationRunDeploysOnlyTheVerifier() public {
        // Coston2's tracked config against stand-ins at its addresses, signed
        // by an account that is not the mesh's.
        deployCodeTo(
            "DeployDvnStack.t.sol:StandInEndpoint",
            abi.encode(uint32(40294)),
            0x6EDCE65403992e310A62460808c4b910D972f10f
        );
        deployCodeTo("DeployDvnStack.t.sol:StandInMessageLib", 0x1d186C560281B8F1AF831957ED5047fD3AB902F9);
        vm.chainId(114);
        address signer = address(0xA11CE);
        deployCodeTo("DeployDvnStack.t.sol:RunCaller", signer);

        RunCaller(signer).deployImplementation(harness, "coston2");

        (address feeLibImplementation, address dvnImplementation) = harness.getImplementations();
        assertEq(
            FdcVerifierDVN(dvnImplementation).endpoint(),
            0x6EDCE65403992e310A62460808c4b910D972f10f,
            "implementation holds another endpoint"
        );
        assertEq(feeLibImplementation, address(0), "a fee lib was deployed");
        assertEq(address(harness.getDeployedDvn()), address(0), "a proxy was deployed");
    }

    function testAnImplementationRunChecksTheNetwork() public {
        vm.chainId(11155111);
        vm.expectRevert(bytes("network mismatch: asked for coston2, the RPC is sepolia"));
        harness.deployImplementation("coston2");
    }

    function testAnImplementationRunChecksTheEndpoint() public {
        MockRelay relay = _relayForStack();
        vm.etch(ENDPOINT_V2, "");
        vm.expectRevert(bytes("endpointV2 has no code"));
        harness.deployImplementationWith(_fullConfig(address(relay)));
    }

    // ── prepareUpgrade() ─────────────────────────────────────────────────────

    function testAnUpgradeRehearsalRewritesSourcesNamingAnotherAddress() public {
        // The chain's source names the fixture's pin, as a v1 source names its
        // Endpoint; the config names this proxy.
        (string memory config, FdcVerifierDVN dvn) = _deployedStack();
        string memory namingTheProxy =
            vm.replace(config, vm.toString(TESTNET_EXPECTED_DVN_PROXY), vm.toString(address(dvn)));
        address next = address(new FdcVerifierDVN(ENDPOINT_V2));

        (bytes memory upgradeCall, bytes memory srcConfigsCall) =
            harness.prepareUpgradeWith(namingTheProxy, address(dvn), next);

        assertEq(upgradeCall, abi.encodeCall(FdcVerifierDVN.upgradeToAndCall, (next, "")), "upgrade call");
        uint32[] memory srcEids = new uint32[](1);
        srcEids[0] = 40161;
        IFdcVerifierDVN.SrcConfig[] memory srcConfigs = new IFdcVerifierDVN.SrcConfig[](1);
        srcConfigs[0] = IFdcVerifierDVN.SrcConfig(bytes32("testETH"), address(dvn), 2);
        assertEq(
            srcConfigsCall, abi.encodeCall(FdcVerifierDVN.setSrcConfigs, (srcEids, srcConfigs)), "source configs call"
        );
        assertEq(_implementationOf(address(dvn)), next, "the rehearsal did not upgrade");
        (, address srcDvn,) = dvn.srcConfigs(40161);
        assertEq(srcDvn, address(dvn), "the rehearsal did not rewrite the source");
    }

    function testAnUpgradeRehearsalRewritesOnlyTheSourcesThatNeedIt() public {
        // On chain both sources name the fixture's pin; the config moves only
        // the first to this proxy.
        MockRelay relay = _relayForStack();
        string memory config = _fullConfig(address(relay));
        harness.runWith(_twoSources(config, TESTNET_EXPECTED_DVN_PROXY), address(harness));
        FdcVerifierDVN dvn = harness.getDeployedDvn();
        address next = address(new FdcVerifierDVN(ENDPOINT_V2));

        (, bytes memory srcConfigsCall) =
            harness.prepareUpgradeWith(_twoSources(config, address(dvn)), address(dvn), next);

        uint32[] memory srcEids = new uint32[](1);
        srcEids[0] = 40161;
        IFdcVerifierDVN.SrcConfig[] memory srcConfigs = new IFdcVerifierDVN.SrcConfig[](1);
        srcConfigs[0] = IFdcVerifierDVN.SrcConfig(bytes32("testETH"), address(dvn), 2);
        assertEq(
            srcConfigsCall,
            abi.encodeCall(FdcVerifierDVN.setSrcConfigs, (srcEids, srcConfigs)),
            "rewrites a source that needs no change"
        );
    }

    function testAnUpgradeRehearsalCatchesASourceLeftUnwritten() public {
        (string memory config, FdcVerifierDVN dvn) = _deployedStack();
        string memory namingTheProxy =
            vm.replace(config, vm.toString(TESTNET_EXPECTED_DVN_PROXY), vm.toString(address(dvn)));
        address next = address(new InertTimelockVerifier(ENDPOINT_V2));
        vm.expectRevert(bytes("rehearsal: a source does not hold its config"));
        harness.prepareUpgradeWith(namingTheProxy, address(dvn), next);
    }

    function testAnUpgradeRehearsalLeavesMatchingSourcesAlone() public {
        (string memory config, FdcVerifierDVN dvn) = _deployedStack();
        address next = address(new FdcVerifierDVN(ENDPOINT_V2));

        (, bytes memory srcConfigsCall) = harness.prepareUpgradeWith(config, address(dvn), next);

        assertEq(srcConfigsCall.length, 0, "queues source configs the chain already holds");
        assertEq(_implementationOf(address(dvn)), next, "the rehearsal did not upgrade");
    }

    function testAnUpgradeRehearsalNeedsTheProxy() public {
        (string memory config,) = _deployedStack();
        address next = address(new FdcVerifierDVN(ENDPOINT_V2));
        vm.expectRevert(bytes("the recorded DVN proxy has no code"));
        harness.prepareUpgradeWith(config, address(0xDEAD), next);
    }

    function testAnUpgradeRehearsalNeedsTheImplementation() public {
        (string memory config, FdcVerifierDVN dvn) = _deployedStack();
        vm.expectRevert(bytes("the recorded implementation has no code"));
        harness.prepareUpgradeWith(config, address(dvn), address(0xDEAD));
    }

    function testAnUpgradeRehearsalRefusesTheRunningImplementation() public {
        (string memory config, FdcVerifierDVN dvn) = _deployedStack();
        (, address running) = harness.getImplementations();
        vm.expectRevert(bytes("the proxy already runs the recorded implementation"));
        harness.prepareUpgradeWith(config, address(dvn), running);
    }

    function testAnUpgradeRehearsalRefusesAnotherEndpoint() public {
        (string memory config, FdcVerifierDVN dvn) = _deployedStack();
        address next = address(new FdcVerifierDVN(address(0xE7D3)));
        vm.expectRevert(bytes("the recorded implementation holds another endpoint"));
        harness.prepareUpgradeWith(config, address(dvn), next);
    }

    function testAnUpgradeRehearsalRefusesAnotherSourceSet() public {
        (string memory config, FdcVerifierDVN dvn) = _deployedStack();
        string memory twoSources = vm.replace(
            config,
            "\"requiredConfirmations\":2}]",
            string.concat(
                "\"requiredConfirmations\":2},{\"srcEid\":40231,",
                "\"fdcSourceId\":\"0x7465737441524200000000000000000000000000000000000000000000000000\",",
                "\"srcDvn\":\"", vm.toString(TESTNET_EXPECTED_DVN_PROXY), "\",\"requiredConfirmations\":2}]"
            )
        );
        address next = address(new FdcVerifierDVN(ENDPOINT_V2));
        vm.expectRevert(bytes("the config names other sources than the chain"));
        harness.prepareUpgradeWith(twoSources, address(dvn), next);
    }

    function testAnUpgradeRehearsalRefusesAnotherFloor() public {
        (string memory config, FdcVerifierDVN dvn) = _deployedStack();
        string memory deeper = vm.replace(config, "\"requiredConfirmations\":2}]", "\"requiredConfirmations\":3}]");
        address next = address(new FdcVerifierDVN(ENDPOINT_V2));
        vm.expectRevert(bytes("a source's FDC id or floor is not the chain's"));
        harness.prepareUpgradeWith(deeper, address(dvn), next);
    }

    function testAnUpgradeRehearsalRefusesAnotherFdcSource() public {
        (string memory config, FdcVerifierDVN dvn) = _deployedStack();
        string memory renamed = vm.replace(
            config,
            "0x7465737445544800000000000000000000000000000000000000000000000000",
            "0x7465737441524200000000000000000000000000000000000000000000000000"
        );
        address next = address(new FdcVerifierDVN(ENDPOINT_V2));
        vm.expectRevert(bytes("a source's FDC id or floor is not the chain's"));
        harness.prepareUpgradeWith(renamed, address(dvn), next);
    }

    function testAnUpgradeRehearsalRefusesAnotherMeshesDvn() public {
        // The fixture's sources name the testnet pin, not this proxy.
        (string memory config, FdcVerifierDVN dvn) = _deployedStack();
        address next = address(new FdcVerifierDVN(ENDPOINT_V2));
        vm.chainId(114);
        vm.expectRevert(bytes("srcDvn is not this DVN"));
        harness.prepareUpgradeWith(config, address(dvn), next);
    }

    function testAnUpgradeRehearsalCatchesAVersionThatReadsOtherState() public {
        (string memory config, FdcVerifierDVN dvn) = _deployedStack();
        address next = address(new OwnerElsewhereVerifier(ENDPOINT_V2));
        vm.expectRevert(bytes("rehearsal: the upgrade changed other state"));
        harness.prepareUpgradeWith(config, address(dvn), next);
    }

    function testTheRecordNamesEachAddress() public view {
        string memory record = string.concat(
            "[{\"name\":\"FdcVerifierDVNImplementation\",\"contractName\":\"FdcVerifierDVN.sol\",",
            "\"address\":\"0x0000000000000000000000000000000000000001\"},",
            "{\"name\":\"FdcVerifierDVN\",\"contractName\":\"FdcVerifierDVNProxy.sol\",",
            "\"address\":\"0x0000000000000000000000000000000000000002\"}]"
        );
        assertEq(harness.recordedAddress(record, "FdcVerifierDVN"), address(2), "proxy");
        assertEq(harness.recordedAddress(record, "FdcVerifierDVNImplementation"), address(1), "implementation");
    }

    function testARecordWithoutTheNameReverts() public {
        vm.expectRevert(bytes("no FdcVerifierDVN in the deploy record"));
        harness.recordedAddress("[]", "FdcVerifierDVN");
    }

    // The config's source, naming `_firstDvn`, followed by a second one that
    // names the fixture's pin.
    function _twoSources(string memory _config, address _firstDvn) private pure returns (string memory) {
        return vm.replace(
            _config,
            string.concat(
                "\"srcDvn\":\"", vm.toString(TESTNET_EXPECTED_DVN_PROXY), "\",\"requiredConfirmations\":2}]"
            ),
            string.concat(
                "\"srcDvn\":\"", vm.toString(_firstDvn), "\",\"requiredConfirmations\":2},{\"srcEid\":40231,",
                "\"fdcSourceId\":\"0x7465737441524200000000000000000000000000000000000000000000000000\",",
                "\"srcDvn\":\"", vm.toString(TESTNET_EXPECTED_DVN_PROXY), "\",\"requiredConfirmations\":2}]"
            )
        );
    }

    function _implementationOf(address _proxy) private view returns (address) {
        return address(uint160(uint256(vm.load(_proxy, ERC1967Utils.IMPLEMENTATION_SLOT))));
    }

    // A stack as _fullConfig deploys it: owned by GOV behind a one-hour
    // timelock, with one source.
    function _deployedStack() private returns (string memory config, FdcVerifierDVN dvn) {
        MockRelay relay = _relayForStack();
        config = _fullConfig(address(relay));
        harness.runWith(config, address(harness));
        dvn = harness.getDeployedDvn();
    }
}
