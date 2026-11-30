// SPDX-License-Identifier: MIT
pragma solidity ^0.8.35;

import {Script, console2} from "forge-std/Script.sol";
import {Address} from "@openzeppelin/contracts/utils/Address.sol";
import {Create2} from "@openzeppelin/contracts/utils/Create2.sol";
import {ERC1967Utils} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Utils.sol";
import {Create3} from "@openzeppelin/contracts/utils/Create3.sol";
import {IRelay} from "flare-periphery/src/flare/IRelay.sol";
import {UlnBase, UlnConfig} from "@layerzerolabs/lz-evm-messagelib-v2/contracts/uln/UlnBase.sol";
import {ILayerZeroEndpointV2} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/ILayerZeroEndpointV2.sol";
import {IMessageLib, MessageLibType} from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/IMessageLib.sol";
import {FdcVerifierDVN} from "../../contracts/dvn/implementation/FdcVerifierDVN.sol";
import {FdcVerifierDVNProxy} from "../../contracts/dvn/implementation/FdcVerifierDVNProxy.sol";
import {FdcDVNFeeLib} from "../../contracts/dvn/implementation/FdcDVNFeeLib.sol";
import {FdcDVNFeeLibProxy} from "../../contracts/dvn/implementation/FdcDVNFeeLibProxy.sol";
import {IFdcVerifierDVN} from "../../contracts/userInterfaces/IFdcVerifierDVN.sol";
import {IFdcDVNFeeLib} from "../../contracts/userInterfaces/IFdcDVNFeeLib.sol";
import {IIFdcDVNFeeLib} from "../../contracts/dvn/interface/IIFdcDVNFeeLib.sol";
import {OwnableWithTimelock} from "../../contracts/utils/implementation/OwnableWithTimelock.sol";
import {IOwnableWithTimelock} from "../../contracts/userInterfaces/IOwnableWithTimelock.sol";
import {IRelayFeeExemption} from "../interface/IRelayFeeExemption.sol";
import {ICreate3Factory} from "../interface/ICreate3Factory.sol";
import {Create3FactoryCode} from "./Create3FactoryCode.sol";

// solhint-disable no-console

/**
 * Deploys one chain's stack from `deployment/chain-config/<network>.json`,
 * where `<network>` is a chain or `<chain>-staging`, that chain's staging
 * stack:
 *
 *   0. Governance pre-flight, before anything is deployed: a config that could
 *      never hand ownership over is rejected unless it declares
 *      `keepDeployerAsOwner`.
 *   1. The fee lib, an ordinary nonce deployment: a rerun after a confirmed
 *      pre-DVN failure (no unresolved transaction) always deploys a fresh
 *      one, abandoning whatever the earlier attempt left - which may be a
 *      proxy, only an implementation, or nothing. Every network needs one -
 *      step 3
 *      refuses a DVN without it.
 *   2. Destination configs for the fee lib just deployed.
 *   3. DVN wired to the fee and send libraries; only the DVN is CREATE3.
 *   4. Inbound source configs.
 *   5. Pause roles.
 *   6. Timelock arming and per-contract one-step ownership transfers for
 *      the contracts deployed here - independent of each other: the timelock is armed
 *      where the config gives a nonzero duration, ownership transferred
 *      where it names an owner that is neither zero nor the deployer.
 *
 * Two more entry points serve an upgrade of a deployed stack's verifier:
 * `deployImplementation` deploys the new implementation alone, and
 * `prepareUpgrade` writes the owner's calls that queue it and rehearses them
 * on a fork (docs/operations.md, "Upgrades").
 *
 * Helpers keep run() small enough for non-via-IR coverage builds.
 */
contract DeployDvnStack is Script {
    // Mirrors OwnableWithTimelock's own bound, which is internal to it. The
    // contract remains the real gate; checking here just fails the config
    // before a full simulated deploy instead of after one.
    uint256 internal constant MAX_TIMELOCK_DURATION_SECONDS = 7 days;

    // The keyless CREATE2 deployer (Arachnid's deterministic-deployment
    // proxy), deployed from a pre-signed transaction so it holds the same
    // address on every chain it has been pushed to. Verified present on all
    // 21 USDT0 EVM chains and 42 of 43 top mainnets probed on 2026-08-05,
    // Flare, Songbird, Coston and Coston2 included.
    address internal constant KEYLESS_CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;

    // Its runtime code hash (read from Flare and Ethereum, byte-identical).
    // An address is not code: a chain with the wrong bytes there - a
    // counterfeit chain, corrupt fork state, a wrong RPC - must abort rather
    // than hand the deployment to whatever answers.
    bytes32 internal constant KEYLESS_CREATE2_DEPLOYER_CODE_HASH =
        0x2fa86add0aed31f33a762c9d88e807c475bd51d0f52bd0955754b2608f7e4989;

    // All salts are fixed rather than configured, because their correctness
    // is that every chain uses the same value: a per-chain file is the one
    // place where that cannot be enforced. Changing any of them moves an
    // address permanently, so a redeployment bumps the version deliberately,
    // in code. The factory's salt is flare-smart-contracts-v2's canonical
    // value, adopted with its frozen initcode: one factory address on every
    // chain, present and future.
    bytes32 internal constant CREATE3_FACTORY_SALT = keccak256("flare.create3-factory.v1");
    // Both DVN salts stay live, one per stack: a `-staging` network (and
    // local) deploys at the staging salt, every other network at the
    // production salt, and only once the mesh's pin is set (_dvnSalt). The
    // two stacks run side by side, so neither replaces the other at
    // activation. One production salt covers both meshes: the factory
    // namespaces it by the deploying account, so mainnet and testnet reach
    // different addresses through their different canonical accounts. Only
    // the DVN application proxy is deterministic: its address is what OApps
    // configure and ReceiveUln302 keys votes by. The fee lib is an ordinary
    // nonce deployment - no external integration requires a predetermined or
    // stable fee-lib address, and a single-use address would force an
    // interrupted run into adopting leftovers instead of redeploying.
    bytes32 internal constant PRODUCTION_DVN_SALT = keccak256("flare.dvn.verifier.v1");
    // The string predates the name: changing it moves every staging DVN.
    bytes32 internal constant STAGING_DVN_SALT = keccak256("flare.dvn.verifier.rehearsal.2");
    string internal constant STAGING_SUFFIX = "-staging";

    // Where CREATE3_FACTORY_SALT puts the frozen factory. Recorded rather
    // than only computed, so a change to the salt or the deployer is caught
    // too.
    address internal constant CREATE3_FACTORY = 0x51a24B38b2a5793F65258Fd37EE92706FadeFE96;

    // The runtime the frozen creation code leaves behind, checked on reuse as
    // well as after deployment: the CREATE2 pin only proves where the factory
    // must be, not that this chain's copy of it is genuine.
    bytes32 internal constant CREATE3_FACTORY_CODE_HASH =
        0x0a117137c9c565cf27bc0aa3041fdac794f8dd6590d76119899ae80b8eae52b4;

    // Two meshes, each with its own address: Flare and the mainnets share
    // one, Coston2 and the testnets another. The separation is the deploying
    // account, since the factory namespaces the salt by it - so each mesh
    // names its own account and its own resulting address, and a run signed
    // by the other mesh's key aborts before deploying.
    //
    // The account the DVN address derives from: a run signed by any other key
    // would deploy a parallel DVN at an address no other chain in that mesh
    // agrees with. Zero until the account is chosen, which blocks every
    // non-local run on that mesh.
    address internal constant MAINNET_CANONICAL_DEPLOYER = 0xE5dF05a88d575BB5c86005e1A67C6Af50Ec3a7c1;
    address internal constant TESTNET_CANONICAL_DEPLOYER = 0x0952Db7ea2dF3EFA545326cC33443AFe00419981;

    // The mesh's production DVN address, and its whole production
    // activation: while zero, only staging runs proceed. Setting it admits
    // production runs, whose prediction must then equal the pin, so a pin
    // computed from anything but the production salt and that mesh's
    // canonical account aborts instead of landing elsewhere.
    address internal constant MAINNET_EXPECTED_DVN_PROXY = address(0);
    address internal constant TESTNET_EXPECTED_DVN_PROXY = 0xd4841C8D77CC7565a0A362fCE32fdD3142d2B583;

    // Internal so the test harness can drive `_run` and inspect the result.
    FdcDVNFeeLib internal deployedFeeLib;
    FdcVerifierDVN internal deployedDvn;
    // Address actually wired; equals deployedFeeLib whenever a feeLib block
    // exists.
    address internal feeLibAddr;
    // Implementations behind the proxies, deployed by this run.
    address internal feeLibImplementation;
    address internal dvnImplementation;
    // Set by _resolveCreate3 before anything deploys; the DVN proxy goes
    // through it.
    ICreate3Factory internal create3;
    // Set by _setDeploymentMode for a `-staging` network, and always for
    // local: anvil signers cannot satisfy a pin derived from the canonical
    // account, and nothing local deploys is ever published.
    bool internal stagingRun;

    /// @notice Reverts when a JSON integer exceeds the target width.
    error ConfigValueOutOfRange(uint256 value, uint8 bits);

    function run(string calldata _expectedNetwork) external {
        // Whatever forge signs with: --private-key, --account or --ledger, so
        // the keystore and hardware-wallet paths both work. Forge's unsigned
        // default sender fails the canonical-deployer check on real networks.
        address deployer = msg.sender;

        (string memory network, bool staging) = _requireNetwork(_expectedNetwork);
        _requireCanonicalDeployer(network, deployer);
        string memory config = _readConfig(_expectedNetwork);

        // Explicit, so the broadcast signer is provably the checked account
        // rather than aligning with it by default.
        vm.startBroadcast(deployer);
        _run(config, deployer, staging);
        vm.stopBroadcast();

        _logDeploymentInfo();
    }

    // Any account may sign: an implementation is a nonce deployment, and the
    // proxy OApps configure is not touched until its owner upgrades it.
    function deployImplementation(string calldata _expectedNetwork) external {
        _requireNetwork(_expectedNetwork);
        string memory config = _readConfig(_expectedNetwork);

        vm.startBroadcast(msg.sender);
        _deployImplementation(config);
        vm.stopBroadcast();

        _logImplementation(dvnImplementation, "FdcVerifierDVN");
    }

    // Run without --broadcast: it sends nothing, and impersonates the owner
    // only on the fork it simulates against.
    function prepareUpgrade(string calldata _expectedNetwork) external {
        _requireNetwork(_expectedNetwork);
        // A failed run must not leave an earlier candidate's batch behind. The
        // batch is written unchecked; the wrapper moves it to `<network>.json`
        // only once it carries its checksum.
        string memory signed = string.concat("deployment/upgrades/", _expectedNetwork, ".json");
        string memory batch = string.concat("deployment/upgrades/", _expectedNetwork, ".unchecked.json");
        if (vm.exists(signed)) {
            vm.removeFile(signed);
        }
        if (vm.exists(batch)) {
            vm.removeFile(batch);
        }
        string memory config = _readConfig(_expectedNetwork);
        string memory record = vm.readFile(string.concat("deployment/deploys/", _expectedNetwork, ".json"));
        address proxy = _recordedAddress(record, "FdcVerifierDVN");
        address implementation = _recordedAddress(record, "FdcVerifierDVNImplementation");
        (bytes memory upgradeCall, bytes memory srcConfigsCall) = _prepareUpgrade(config, proxy, implementation);
        // The rehearsal left both as they were.
        address owner = FdcVerifierDVN(proxy).owner();
        bool timelocked = FdcVerifierDVN(proxy).getTimelockDurationSeconds() > 0;

        _logUpgrade(proxy, owner, implementation, upgradeCall, srcConfigsCall, timelocked);
        _writeSafeBatch(_expectedNetwork, batch, owner, proxy, upgradeCall, srcConfigsCall, timelocked);
    }

    // The whole orchestration, broadcast-free, so tests can drive it with
    // synthetic configs.
    function _run(
        string memory _config,
        address _deployer,
        bool _staging
    )
        internal
    {
        _setDeploymentMode(_staging);
        _requireProductionPin();
        _validateGovernanceConfig(_config, _deployer);
        _resolveCreate3();
        _requireDeployerAgreesWithPin(_deployer, _effectiveDvnPin(_configuredDvnPin()));
        // After _resolveCreate3: the check needs the predicted DVN address.
        _checkMirrorFeeExemption(vm.parseJsonAddress(_config, ".relay"), _deployer);
        _deployFeeLib(_config, _deployer);
        _setDstConfigs(_config);
        _deployDvn(_config, _deployer);
        _addSrcConfigs(_config);
        _grantPauseRoles(_config);
        _handOverGovernance(_config, _deployer);
    }

    // 0. Pre-flight on the governance parameters. The handover is the last
    //    step, so checking there would fail only after both proxies are
    //    deployed in simulation. A script revert aborts the broadcast either
    //    way; failing first is simply cheaper and unambiguous.
    function _validateGovernanceConfig(
        string memory _config,
        address _deployer
    )
        internal view
    {
        // `_handOver` skips the transfer for a zero owner and for one equal
        // to the deployer alike, leaving the deployer as owner of every proxy
        // - though still behind the timelock, which arms on its own condition.
        // Legitimate where the deploying key *is* governance, but it has to be
        // declared rather than inferred from an unfilled field.
        address owner = vm.parseJsonAddress(_config, ".owner");
        if (_keepDeployerAsOwner(_config)) {
            // Otherwise the flag lies: _handOver would hand over anyway.
            require(
                owner == address(0) || owner == _deployer,
                "keepDeployerAsOwner set but owner names someone else"
            );
            console2.log("WARNING: keepDeployerAsOwner - the deployer stays owner of every proxy");
        } else {
            require(owner != address(0), "owner missing: set it, or declare keepDeployerAsOwner");
            require(owner != _deployer, "owner is the deployer: declare keepDeployerAsOwner instead");
        }
        uint256 timelockDurationSeconds = vm.parseJsonUint(_config, ".timelockDurationSeconds");
        require(timelockDurationSeconds <= MAX_TIMELOCK_DURATION_SECONDS, "timelockDurationSeconds exceeds 7 days");
        // Warnings, not requires: both are legitimate while bringing a stack
        // up, but neither should reach production unnoticed.
        if (timelockDurationSeconds == 0) {
            console2.log("WARNING: timelockDurationSeconds is 0 - every owner call executes immediately");
        }
        if (_addressArrayEmpty(_config, ".pausers") || _addressArrayEmpty(_config, ".unpausers")) {
            console2.log("WARNING: empty pauser or unpauser set - there is no fast pause valve");
        }
    }

    // 1. The fee lib. Its USD term is priced from the LayerZero PriceFeed's own
    //    native price, so there is no oracle to wire. An absent `feeLib` block
    //    returns early here and is refused by step 3.
    function _deployFeeLib(
        string memory _config,
        address _deployer
    )
        internal
    {
        if (!vm.keyExistsJson(_config, ".feeLib")) {
            return;
        }
        // The exempt chain is a mesh property. Required, not defaulted - an
        // omitted key would charge the home chain for a relay that never
        // happens.
        uint32 fdcHomeEid = _toUint32(vm.parseJsonUint(_config, ".feeLib.fdcHomeEid"));
        _checkFdcHomeEid(_config, fdcHomeEid);
        IIFdcDVNFeeLib.FeeLibConfig memory feeLibConfig = IIFdcDVNFeeLib.FeeLibConfig({
            srcNativeDecimals: _toUint8(vm.parseJsonUint(_config, ".feeLib.srcNativeDecimals")),
            priceFeed: vm.parseJsonAddress(_config, ".feeLib.priceFeed"),
            verifyGasUnits: _toUint64(vm.parseJsonUint(_config, ".feeLib.verifyGasUnits")),
            verifyCallDataSize: _toUint32(vm.parseJsonUint(_config, ".feeLib.verifyCallDataSize")),
            rootRelayGasUnits: _toUint64(vm.parseJsonUint(_config, ".feeLib.rootRelayGasUnits")),
            rootRelayCallDataSize: _toUint32(vm.parseJsonUint(_config, ".feeLib.rootRelayCallDataSize")),
            fdcHomeEid: fdcHomeEid
        });
        console2.log("Deploying FdcDVNFeeLib...");
        // An ordinary nonce deployment, deliberately: no external integration
        // requires a predetermined or stable fee-lib address - the DVN stores
        // and calls whatever it was wired with; the getter is for discovery -
        // and a single-use deterministic address would force a rerun after an
        // interrupted broadcast into adopting whatever was left. Instead a rerun
        // deploys fresh, abandoning whatever the earlier attempt left - a
        // deployer-owned proxy, only an implementation, or nothing at all -
        // unreferenced by the canonical stack either way.
        feeLibImplementation = address(new FdcDVNFeeLib());
        feeLibAddr = address(new FdcDVNFeeLibProxy(feeLibImplementation, _deployer, feeLibConfig));
        deployedFeeLib = FdcDVNFeeLib(feeLibAddr);
    }

    // 2. Per-destination pricing, on the fee lib this run just deployed.
    function _setDstConfigs(
        string memory _config
    )
        internal
    {
        // Absent and empty are the same state, and `_dstConfigExists` reports
        // both.
        if (!_dstConfigExists(_config, 0)) {
            console2.log("WARNING: no dstConfigs - no destination can be quoted");
            return;
        }
        if (address(deployedFeeLib) == address(0)) {
            return;
        }
        // The setter takes the whole batch, so size the arrays first.
        uint256 count = 0;
        while (_dstConfigExists(_config, count)) {
            count++;
        }
        uint32[] memory dstEids = new uint32[](count);
        IFdcDVNFeeLib.DstConfig[] memory dstConfigs = new IFdcDVNFeeLib.DstConfig[](count);
        for (uint256 i = 0; i < count; i++) {
            string memory path = string.concat(".dstConfigs[", vm.toString(i), "]");
            uint32 dstEid = _toUint32(vm.parseJsonUint(_config, string.concat(path, ".dstEid")));
            // setDstConfigs is an upsert, so a duplicated eid would silently
            // overwrite an earlier entry; reject it.
            for (uint256 j = 0; j < i; j++) {
                require(dstEids[j] != dstEid, "duplicate dstEid in dstConfigs");
            }
            console2.log(string.concat("Setting dst config for dstEid ", vm.toString(dstEid), "..."));
            dstEids[i] = dstEid;
            // Required, not defaulted: a floorless destination must say so
            // with an explicit zero, so the omission is a decision rather
            // than an accident the quote path cannot detect.
            dstConfigs[i] = IFdcDVNFeeLib.DstConfig({
                fixedUsd: _toUint128(vm.parseJsonUint(_config, string.concat(path, ".fixedUsd"))),
                minFeeWei: _toUint128(vm.parseJsonUint(_config, string.concat(path, ".minFeeWei")))
            });
        }
        deployedFeeLib.setDstConfigs(dstEids, dstConfigs);
    }

    // 3. Deploy and initialize the DVN proxy with deployer ownership and
    //    the send-side wiring.
    function _deployDvn(
        string memory _config,
        address _deployer
    )
        internal
    {
        // Unconditional: every DVN must be born with a pricing hook configured,
        // so the send side either prices or fails loudly. `local` used to be
        // exempt; it now ships a fee lib like every other config.
        require(feeLibAddr != address(0), "feeLib missing: a DVN cannot be deployed without a pricing hook");
        // Absent and empty both mean receive-only (assignJob then reverts for
        // every caller), and the constructor needs a concrete array either way.
        address[] memory sendLibs = vm.keyExistsJson(_config, ".sendLibs")
            ? vm.parseJsonAddressArray(_config, ".sendLibs")
            : new address[](0);
        if (sendLibs.length == 0) {
            console2.log("WARNING: no send libraries configured - this DVN cannot sell jobs");
        } else {
            // The two fields contradict each other: allowlisting a send library
            // advertises a send side that cannot price anything, so every
            // getFee reverts UnknownDst and no OApp can quote or send.
            // Declare receive-only with "sendLibs": [] instead.
            require(
                _sendSideCanQuote(_config),
                "sendLibs set but no destination is priced: declare receive-only or price one"
            );
        }

        address relay = vm.parseJsonAddress(_config, ".relay");
        address receiveUln302 = vm.parseJsonAddress(_config, ".receiveUln302");
        uint32 localEid = _toUint32(vm.parseJsonUint(_config, ".localEid"));
        address endpointV2 = vm.parseJsonAddress(_config, ".endpointV2");
        _checkEndpoint(endpointV2, localEid, receiveUln302);
        dvnImplementation = address(new FdcVerifierDVN(endpointV2));
        deployedDvn = FdcVerifierDVN(
            create3.deploy(
                _dvnSalt(),
                abi.encodePacked(
                    type(FdcVerifierDVNProxy).creationCode,
                    abi.encode(
                        dvnImplementation,
                        relay,
                        receiveUln302,
                        localEid,
                        _deployer,
                        feeLibAddr,
                        sendLibs
                    )
                )
            )
        );
        _requireLandedOnPin(address(deployedDvn), _effectiveDvnPin(_configuredDvnPin()), "DVN");
    }

    // The implementation holds the endpoint in its code, so a wrong one costs
    // an upgrade. run() pins the address per chain; these catch a wrong
    // contract on any chain, local included.
    function _checkEndpoint(
        address _endpoint,
        uint32 _localEid,
        address _receiveUln302
    )
        internal view
    {
        require(_endpoint.code.length > 0, "endpointV2 has no code");
        require(ILayerZeroEndpointV2(_endpoint).eid() == _localEid, "endpointV2 reports another eid than localEid");
        require(
            ILayerZeroEndpointV2(_endpoint).isRegisteredLibrary(_receiveUln302),
            "receiveUln302 is not registered on endpointV2"
        );
        // A registered send library passes that check too, and no vote could
        // ever be cast through it.
        require(
            IMessageLib(_receiveUln302).messageLibType() == MessageLibType.Receive,
            "receiveUln302 is not a receive library"
        );
        // assignJob reads it on every send.
        try ILayerZeroEndpointV2(_endpoint).getSendContext() returns (uint32, address) {}
        catch {
            revert("endpointV2 does not answer getSendContext");
        }
    }

    // The verifier implementation alone, held to the checks _deployDvn makes.
    function _deployImplementation(
        string memory _config
    )
        internal
    {
        address endpointV2 = vm.parseJsonAddress(_config, ".endpointV2");
        _checkEndpoint(
            endpointV2,
            _toUint32(vm.parseJsonUint(_config, ".localEid")),
            vm.parseJsonAddress(_config, ".receiveUln302")
        );
        dvnImplementation = address(new FdcVerifierDVN(endpointV2));
    }

    // Each chain's EndpointV2, kept apart from the chain configs: nothing on
    // chain names the real one, and the candidate answers the other checks
    // itself. Local is unpinned.
    function _requirePinnedEndpoint(
        string memory _config
    )
        internal view
    {
        uint256 chainId = block.chainid;
        address pinned;
        if (chainId == 114 || chainId == 11155111 || chainId == 421614) {
            pinned = 0x6EDCE65403992e310A62460808c4b910D972f10f;
        } else if (chainId == 14 || chainId == 1) {
            pinned = 0x1a44076050125825900e736c501f859c50fE728c;
        } else if (chainId == 31337) {
            return;
        }
        require(pinned != address(0), "no EndpointV2 pinned for this chain");
        require(
            vm.parseJsonAddress(_config, ".endpointV2") == pinned,
            "endpointV2 is not this chain's pinned EndpointV2"
        );
    }

    // 4. Add inbound source configs.
    function _addSrcConfigs(
        string memory _config
    )
        internal
    {
        (uint32[] memory srcEids, IFdcVerifierDVN.SrcConfig[] memory srcConfigs) = _parseSrcConfigs(_config);
        // A source-less DVN still quotes and accepts send-side jobs but cannot
        // verify any inbound packet; valid only for a send-only chain or a
        // deploy that adds sources later via setSrcConfigs.
        if (srcEids.length == 0) {
            console2.log("WARNING: no sources configured - the DVN cannot verify inbound packets yet");
            return;
        }
        // srcDvn decides whose logs this DVN votes on, and a mesh shares one
        // address, so where the pin is active every source must name it.
        address meshDvn = _effectiveDvnPin(_configuredDvnPin());
        address receiveUln302 = vm.parseJsonAddress(_config, ".receiveUln302");
        for (uint256 i = 0; i < srcEids.length; i++) {
            require(meshDvn == address(0) || srcConfigs[i].srcDvn == meshDvn, "srcDvn is not this mesh's DVN");
            console2.log(string.concat("Setting source config for srcEid ", vm.toString(srcEids[i]), "..."));
            _checkDefaultUlnConfirmations(receiveUln302, srcEids[i], srcConfigs[i].requiredConfirmations);
        }
        deployedDvn.setSrcConfigs(srcEids, srcConfigs);
    }

    // The config's sources, in the shape setSrcConfigs takes.
    function _parseSrcConfigs(
        string memory _config
    )
        internal view
        returns (uint32[] memory _srcEids, IFdcVerifierDVN.SrcConfig[] memory _srcConfigs)
    {
        // The setter takes the whole batch, so size the arrays first.
        uint256 count = 0;
        while (_srcConfigExists(_config, count)) {
            count++;
        }
        _srcEids = new uint32[](count);
        _srcConfigs = new IFdcVerifierDVN.SrcConfig[](count);
        for (uint256 i = 0; i < count; i++) {
            string memory path = string.concat(".srcConfigs[", vm.toString(i), "]");
            _srcConfigs[i] = IFdcVerifierDVN.SrcConfig({
                fdcSourceId: vm.parseJsonBytes32(_config, string.concat(path, ".fdcSourceId")),
                srcDvn: vm.parseJsonAddress(_config, string.concat(path, ".srcDvn")),
                requiredConfirmations: _toUint16(
                    vm.parseJsonUint(_config, string.concat(path, ".requiredConfirmations"))
                )
            });
            uint32 srcEid = _toUint32(vm.parseJsonUint(_config, string.concat(path, ".srcEid")));
            // setSrcConfigs is an upsert, so a duplicated eid would silently
            // overwrite an earlier entry; reject it.
            for (uint256 j = 0; j < i; j++) {
                require(_srcEids[j] != srcEid, "duplicate srcEid in srcConfigs");
            }
            _srcEids[i] = srcEid;
        }
    }

    // 5. Grant pause roles before enabling the timelock or handing over
    //    ownership; absent or empty arrays are allowed.
    function _grantPauseRoles(
        string memory _config
    )
        internal
    {
        if (vm.keyExistsJson(_config, ".pausers")) {
            address[] memory pausers = vm.parseJsonAddressArray(_config, ".pausers");
            if (pausers.length > 0) {
                console2.log("Adding pausers...");
                deployedDvn.addPausers(pausers);
            }
        }
        if (vm.keyExistsJson(_config, ".unpausers")) {
            address[] memory unpausers = vm.parseJsonAddressArray(_config, ".unpausers");
            if (unpausers.length > 0) {
                console2.log("Adding unpausers...");
                deployedDvn.addUnpausers(unpausers);
            }
        }
    }

    // 6. Arm the timelock and hand ownership to governance for the contracts
    //    deployed here. The two are independent: a nonzero duration arms
    //    regardless of the owner, and a transfer needs an owner that is
    //    neither zero nor the deployer. Each transfer is one step and
    //    immediate, so per contract it must come after that contract's
    //    configuration - the fee lib's transfer is still followed by the
    //    DVN's own arming and transfer. This phase is last overall, and because both actions
    //    run per contract an interrupted run can leave them mixed.
    function _handOverGovernance(
        string memory _config,
        address _deployer
    )
        internal
    {
        uint256 timelockDurationSeconds = vm.parseJsonUint(_config, ".timelockDurationSeconds");
        address owner = vm.parseJsonAddress(_config, ".owner");
        _handOver(address(deployedFeeLib), "FdcDVNFeeLib", timelockDurationSeconds, owner, _deployer);
        _handOver(address(deployedDvn), "FdcVerifierDVN", timelockDurationSeconds, owner, _deployer);
    }

    function _handOver(
        address _contract,
        string memory _name,
        uint256 _timelockDurationSeconds,
        address _owner,
        address _deployer
    )
        internal
    {
        if (_contract == address(0)) {
            return;
        }
        if (_timelockDurationSeconds > 0) {
            console2.log(string.concat("Setting timelock duration on ", _name, "..."));
            OwnableWithTimelock(_contract).setTimelockDuration(_timelockDurationSeconds);
        }
        if (_owner != address(0) && _owner != _deployer) {
            console2.log(
                string.concat("Transferring ", _name, " ownership to governance...")
            );
            OwnableWithTimelock(_contract).transferOwnership(_owner);
        }
    }

    // The DVN proxy goes through this: an address that follows the deployer's
    // nonce could not match another chain's, and for the one address OApps
    // configure there is no configuration under which we want that. The
    // factory contract lives in flare-smart-contracts-v2; this places its
    // frozen bytes where absent. A chain holding neither the factory nor the
    // keyless CREATE2 deployer fails here; the remedy is to push the
    // deployer's pre-signed transaction, not to deploy non-uniformly.
    function _resolveCreate3() internal {
        address predicted = Create2.computeAddress(
            CREATE3_FACTORY_SALT,
            keccak256(Create3FactoryCode.CREATION_CODE),
            KEYLESS_CREATE2_DEPLOYER
        );
        require(predicted == CREATE3_FACTORY, "Create3Factory salt or deployer changed: addresses would diverge");
        if (predicted.code.length == 0) {
            // Covers absence too: an empty or missing account hashes to zero
            // or to keccak(""), never to the deployer's code.
            require(
                KEYLESS_CREATE2_DEPLOYER.codehash == KEYLESS_CREATE2_DEPLOYER_CODE_HASH,
                "no genuine keyless CREATE2 deployer on this chain"
            );
            // Raw salt-then-init-code calldata: the deployer has no ABI. It
            // reverts on failure and returns the address as 20 raw bytes.
            // solhint-disable-next-line avoid-low-level-calls
            (bool ok, bytes memory ret) = KEYLESS_CREATE2_DEPLOYER.call(
                abi.encodePacked(CREATE3_FACTORY_SALT, Create3FactoryCode.CREATION_CODE)
            );
            require(ok, "keyless CREATE2 deployer rejected the deployment");
            require(ret.length == 20, "unexpected return from the keyless CREATE2 deployer");
            address deployed = address(bytes20(ret));
            // A mismatch means the deployer or the salt is not what we think.
            require(deployed == predicted, "Create3Factory landed at an unexpected address");
            console2.log(string.concat("Deployed Create3Factory: ", vm.toString(deployed)));
        }
        // Deployed by this run or found already there, the code must be the
        // frozen runtime before anything is deployed through it.
        require(
            predicted.codehash == CREATE3_FACTORY_CODE_HASH,
            "unexpected code at the Create3Factory address"
        );
        create3 = ICreate3Factory(predicted);
    }

    // The FDC home chain is the one destination charged no root relay, so a
    // config naming the wrong one silently drops a real cost. The Relay says
    // which role this chain has: a pure mirror leaves signingPolicySetter zero,
    // while the chain whose voter set signs the roots has one. This cannot
    // confirm a remote home eid is right, only that this chain's own role
    // agrees - and the direction it catches is the one that undercharges.
    function _checkFdcHomeEid(
        string memory _config,
        uint32 _fdcHomeEid
    )
        internal view
    {
        bool isHome = IRelay(vm.parseJsonAddress(_config, ".relay")).signingPolicySetter() != address(0);
        bool claimsHome = _fdcHomeEid == _toUint32(vm.parseJsonUint(_config, ".localEid"));
        if (isHome) {
            require(claimsHome, "fdcHomeEid must be this chain's eid: its Relay signs the roots");
        } else {
            require(!claimsHome, "fdcHomeEid must not be this chain's eid: its Relay is a mirror");
        }
    }

    // verifyPacket sends no value, so every Relay that can serve a round this
    // DVN verifies must charge it zero. Payment safety delivers itself: the
    // DVN sends zero, the supported Relay forwards zero on delegation, home
    // mode cannot hold a fee in either generation, and the Relay's code
    // enforces its immediate predecessor link (home-only; none on mirrors).
    // The chain beyond that link is reviewed deployment history, validated
    // at Relay migration review, not per DVN deploy - and a getter could
    // not prove any of it anyway. The one mutable
    // deployment state left to check is the mirror exemption, which applies
    // before both native- and token-fee handling. A mirror predating
    // feeExemptAddress cannot prove it and is rejected.
    function _checkMirrorFeeExemption(
        address _relay,
        address _deployer
    )
        internal view
    {
        if (IRelay(_relay).signingPolicySetter() == address(0)) {
            address predictedDvn = create3.computeAddress(_deployer, _dvnSalt());
            require(
                IRelayFeeExemption(_relay).feeExemptAddress(predictedDvn),
                "mirror Relay does not fee-exempt this DVN's address: seed the exemption first"
            );
        }
    }

    // Whether the fee lib can quote anything. The JSON is authoritative:
    // every declared config was applied above, or the run reverted.
    function _sendSideCanQuote(
        string memory _config
    )
        internal view
        returns (bool)
    {
        return address(deployedFeeLib) != address(0) && _dstConfigExists(_config, 0);
    }

    // Absent reads false: a config must opt in to keeping the deployer as owner.
    function _keepDeployerAsOwner(
        string memory _config
    )
        internal view
        returns (bool)
    {
        return vm.keyExistsJson(_config, ".keepDeployerAsOwner")
            && vm.parseJsonBool(_config, ".keepDeployerAsOwner");
    }

    // True when the key is absent or holds an empty array; both mean "no roles".
    function _addressArrayEmpty(
        string memory _config,
        string memory _key
    )
        internal view
        returns (bool)
    {
        return !vm.keyExistsJson(_config, _key) || vm.parseJsonAddressArray(_config, _key).length == 0;
    }

    // Guards run(), not _run(): tests drive _run with synthetic accounts, and
    // the property being protected - one namespace across chains - only exists
    // where a broadcast can follow. Local is exempt because nothing derived
    // from a development key is ever published.
    function _requireCanonicalDeployer(
        string memory _networkName,
        address _deployer
    )
        internal view
    {
        if (keccak256(bytes(_networkName)) == keccak256(bytes("local"))) {
            return;
        }
        require(
            _deployer == _canonicalDeployer(),
            "not this mesh's canonical deployer: the DVN address derives from that account, so it must sign"
            " every chain in the mesh"
        );
        // Staging runs too: a pin that disagrees with the account is a broken
        // constant, whichever stack is deploying.
        _requirePinnedAddress(_deployer, _configuredDvnPin());
    }

    // A production run is held to the mesh's pin, so a mesh without one has
    // no production address to deploy at yet; its staging stack has its own
    // name.
    function _requireProductionPin() internal view {
        require(
            stagingRun || _configuredDvnPin() != address(0),
            "no production pin on this mesh: deploy <network>-staging, or set the pin"
        );
    }

    // The pin is checked against a prediction computed from the production
    // salt alone - never the live one - so a pin derived from anything else,
    // the staging salt included, can never activate anything.
    function _requirePinnedAddress(
        address _deployer,
        address _dvnPin
    )
        internal pure
    {
        if (_dvnPin == address(0)) {
            return;
        }
        require(
            _predictProxy(_deployer, PRODUCTION_DVN_SALT) == _dvnPin,
            "DVN would not land at the pinned address: wrong pin value or wrong account"
        );
    }

    // The preflight pin was checked against the restated derivation from
    // the compiled OpenZeppelin library; deployments execute the frozen
    // factory's runtime. In production the two sources of truth must agree,
    // asked of the frozen factory itself, so a derivation drift cannot
    // deploy anywhere the pin does not say.
    function _requireDeployerAgreesWithPin(
        address _deployer,
        address _dvnPin
    )
        internal view
    {
        if (_dvnPin == address(0)) {
            return;
        }
        require(
            create3.computeAddress(_deployer, PRODUCTION_DVN_SALT) == _dvnPin,
            "frozen factory disagrees with the DVN pin"
        );
    }

    // And the landing itself must agree once more: the address deploy()
    // returned is what everything downstream wires, so it is the value the
    // pin has to hold against, not only the predictions.
    function _requireLandedOnPin(
        address _deployed,
        address _pin,
        string memory _what
    )
        internal pure
    {
        if (_pin == address(0)) {
            return;
        }
        require(_deployed == _pin, string.concat(_what, " landed off its production pin"));
    }

    // Which salt is live follows from the run's mode alone; _run has already
    // refused a production run on a mesh without a pin.
    function _dvnSalt() internal view returns (bytes32) {
        return stagingRun ? STAGING_DVN_SALT : PRODUCTION_DVN_SALT;
    }

    // Which mesh this chain belongs to. Mainnet ids are listed rather than
    // inferred, and the list must grow with _network()'s. An unlisted chain
    // reads as testnet, which fails closed: a mainnet run then checks against
    // the testnet mesh's account and pin, neither of which its signer or
    // address can satisfy, so it aborts before deploying. Songbird is absent
    // for that reason - LayerZero has no endpoint there yet.
    function _isMainnetChain() internal view returns (bool) {
        uint256 chainId = block.chainid;
        return chainId == 14 // Flare
            || chainId == 1 // Ethereum
            || chainId == 42161; // Arbitrum
    }

    // Parameterized so the selection is testable while both meshes' constants
    // are still zero: passing the constants in leaves only their order to
    // review, and picking the wrong one is a test failure rather than a
    // deployment measured against the other mesh.
    function _selectForMesh(
        address _mainnet,
        address _testnet
    )
        internal view
        returns (address)
    {
        return _isMainnetChain() ? _mainnet : _testnet;
    }

    // The mesh's account and address. Every check reads them through here, so
    // a chain can only ever be measured against its own mesh.
    function _canonicalDeployer() internal view returns (address) {
        return _selectForMesh(MAINNET_CANONICAL_DEPLOYER, TESTNET_CANONICAL_DEPLOYER);
    }

    function _configuredDvnPin() internal view returns (address) {
        return _selectForMesh(MAINNET_EXPECTED_DVN_PROXY, TESTNET_EXPECTED_DVN_PROXY);
    }

    // The run mode, resolved inside the shared orchestration so run() and
    // the test harness take the same path and run() cannot forget it. Chain
    // id 31337 is _network()'s "local", which is always staging; every other
    // chain id, unknown ones included, follows the network name.
    function _setDeploymentMode(
        bool _staging
    )
        internal
    {
        stagingRun = _staging || block.chainid == 31337;
    }

    // The pin staging runs see: none. The frozen-deployer agreement and the
    // landing check follow this value, so a staging stack keeps deploying
    // after production activation instead of failing checks meant for the
    // production address.
    function _effectiveDvnPin(
        address _configuredPin
    )
        internal view
        returns (address)
    {
        return stagingRun ? address(0) : _configuredPin;
    }

    // Restates the Create3Factory's derivation - the caller-namespaced salt,
    // then CREATE3 - so the pins hold before the factory exists on a chain,
    // and independently of the contract they are checking.
    function _predictProxy(
        address _deployer,
        bytes32 _salt
    )
        internal pure
        returns (address)
    {
        return Create3.computeAddress(keccak256(abi.encode(_deployer, _salt)), CREATE3_FACTORY);
    }

    // `_expectedNetwork` is the operator's intent and names the config; its
    // chain must be the one behind --rpc-url. A mismatch means the wrong RPC
    // URL.
    function _requireNetwork(
        string calldata _expectedNetwork
    )
        internal view
        returns (string memory _chain, bool _staging)
    {
        string memory asked;
        (asked, _staging) = _splitNetworkName(_expectedNetwork);
        _chain = _network();
        require(
            keccak256(bytes(asked)) == keccak256(bytes(_chain)),
            string.concat("network mismatch: asked for ", _expectedNetwork, ", the RPC is ", _chain)
        );
    }

    function _readConfig(
        string calldata _expectedNetwork
    )
        internal view
        returns (string memory _config)
    {
        console2.log(string.concat("NETWORK: ", _expectedNetwork));
        _config = vm.readFile(string.concat("deployment/chain-config/", _expectedNetwork, ".json"));
        _requirePinnedEndpoint(_config);
    }

    function _network() internal view returns (string memory) {
        uint256 chainId = block.chainid;
        if (chainId == 114) {
            return "coston2";
        } else if (chainId == 11155111) {
            return "sepolia";
        } else if (chainId == 421614) {
            return "arbitrum-sepolia";
        } else if (chainId == 14) {
            return "flare";
        } else if (chainId == 1) {
            return "ethereum";
        } else if (chainId == 31337) {
            return "local";
        }
        revert(string.concat("Unsupported chain id: ", vm.toString(chainId)));
    }

    // `<chain>-staging` names the staging stack on `<chain>`; any other name
    // is the chain itself.
    function _splitNetworkName(
        string memory _name
    )
        internal pure
        returns (string memory, bool)
    {
        bytes memory name = bytes(_name);
        bytes memory suffix = bytes(STAGING_SUFFIX);
        if (name.length <= suffix.length) {
            return (_name, false);
        }
        uint256 chainLength = name.length - suffix.length;
        for (uint256 i = 0; i < suffix.length; i++) {
            if (name[chainLength + i] != suffix[i]) {
                return (_name, false);
            }
        }
        bytes memory chain = new bytes(chainLength);
        for (uint256 i = 0; i < chainLength; i++) {
            chain[i] = name[i];
        }
        return (string(chain), true);
    }

    function _srcConfigExists(
        string memory _config,
        uint256 _index
    )
        internal view
        returns (bool)
    {
        // Element existence, not a field: a malformed element then fails its
        // own parse loudly instead of silently truncating the loop.
        return vm.keyExistsJson(_config, string.concat(".srcConfigs[", vm.toString(_index), "]"));
    }

    function _dstConfigExists(
        string memory _config,
        uint256 _index
    )
        internal view
        returns (bool)
    {
        // Element existence, not a field (see _srcConfigExists).
        return vm.keyExistsJson(_config, string.concat(".dstConfigs[", vm.toString(_index), "]"));
    }

    // Warn when the source floor is below the default receive-ULN
    // requirement: commits need the OApp's configured confirmations, though
    // the worker may request stronger proofs. Custom OApp configs require
    // onboarding checks.
    function _checkDefaultUlnConfirmations(
        address _receiveUln302,
        uint32 _srcEid,
        uint16 _requiredConfirmations
    )
        internal view
    {
        if (_receiveUln302.code.length == 0) {
            console2.log(
                string.concat(
                    "NOTE: no code at receiveUln302; skipping the default ULN confirmations check for srcEid ",
                    vm.toString(_srcEid)
                )
            );
            return;
        }
        try UlnBase(_receiveUln302).getUlnConfig(address(0), _srcEid) returns (UlnConfig memory defaultConfig) {
            if (_requiredConfirmations < defaultConfig.confirmations) {
                console2.log(
                    string.concat(
                        "WARNING: srcEid ",
                        vm.toString(_srcEid),
                        ": requiredConfirmations ",
                        vm.toString(_requiredConfirmations),
                        " is below the default ULN config confirmations ",
                        vm.toString(defaultConfig.confirmations),
                        " - the worker must request at least that many for default-config OApps to commit"
                    )
                );
            }
        } catch {
            console2.log(
                string.concat(
                    "NOTE: no default ULN config for srcEid ",
                    vm.toString(_srcEid),
                    " on this chain; skipping the confirmations check"
                )
            );
        }
    }

    // The owner's calls: the upgrade, and the config's rows for the sources
    // whose srcDvn on chain is another address, as v1 stored the source's
    // Endpoint there; empty when none is. Otherwise the sources must be the
    // chain's, so that call changes nothing else.
    function _prepareUpgrade(
        string memory _config,
        address _proxy,
        address _implementation
    )
        internal
        returns (bytes memory _upgradeCall, bytes memory _srcConfigsCall)
    {
        require(_proxy.code.length > 0, "the recorded DVN proxy has no code");
        require(_implementation.code.length > 0, "the recorded implementation has no code");
        require(_implementationOf(_proxy) != _implementation, "the proxy already runs the recorded implementation");
        require(
            FdcVerifierDVN(_implementation).endpoint() == vm.parseJsonAddress(_config, ".endpointV2"),
            "the recorded implementation holds another endpoint"
        );
        (uint32[] memory srcEids, IFdcVerifierDVN.SrcConfig[] memory srcConfigs) = _parseSrcConfigs(_config);
        bool[] memory rewrite = _requireTheChainsSources(FdcVerifierDVN(_proxy), srcEids, srcConfigs);

        _upgradeCall = abi.encodeCall(FdcVerifierDVN.upgradeToAndCall, (_implementation, ""));
        _srcConfigsCall = _rewriteCall(srcEids, srcConfigs, rewrite);
        _rehearseUpgrade(FdcVerifierDVN(_proxy), _upgradeCall, _srcConfigsCall);
        for (uint256 i = 0; i < srcEids.length; i++) {
            (bytes32 fdcSourceId, address srcDvn, uint16 requiredConfirmations) =
                FdcVerifierDVN(_proxy).srcConfigs(srcEids[i]);
            require(
                fdcSourceId == srcConfigs[i].fdcSourceId && srcDvn == srcConfigs[i].srcDvn
                    && requiredConfirmations == srcConfigs[i].requiredConfirmations,
                "rehearsal: a source does not hold its config"
            );
        }
    }

    // setSrcConfigs with the marked rows only, so the batch writes back nothing
    // it did not have to.
    function _rewriteCall(
        uint32[] memory _srcEids,
        IFdcVerifierDVN.SrcConfig[] memory _srcConfigs,
        bool[] memory _rewrite
    )
        internal pure
        returns (bytes memory)
    {
        uint256 count = 0;
        for (uint256 i = 0; i < _rewrite.length; i++) {
            if (_rewrite[i]) {
                count++;
            }
        }
        if (count == 0) {
            return "";
        }
        uint32[] memory srcEids = new uint32[](count);
        IFdcVerifierDVN.SrcConfig[] memory srcConfigs = new IFdcVerifierDVN.SrcConfig[](count);
        uint256 next = 0;
        for (uint256 i = 0; i < _rewrite.length; i++) {
            if (_rewrite[i]) {
                srcEids[next] = _srcEids[i];
                srcConfigs[next] = _srcConfigs[i];
                next++;
            }
        }
        return abi.encodeCall(FdcVerifierDVN.setSrcConfigs, (srcEids, srcConfigs));
    }

    // Marks the sources whose srcDvn has to be rewritten.
    function _requireTheChainsSources(
        FdcVerifierDVN _dvn,
        uint32[] memory _srcEids,
        IFdcVerifierDVN.SrcConfig[] memory _srcConfigs
    )
        internal view
        returns (bool[] memory _rewrite)
    {
        // Together with the per-source match and the config's own duplicate
        // check, the two sets are equal.
        require(
            _dvn.getConfiguredSrcEids().length == _srcEids.length, "the config names other sources than the chain"
        );
        _rewrite = new bool[](_srcEids.length);
        for (uint256 i = 0; i < _srcEids.length; i++) {
            (bytes32 fdcSourceId, address srcDvn, uint16 requiredConfirmations) = _dvn.srcConfigs(_srcEids[i]);
            require(
                fdcSourceId == _srcConfigs[i].fdcSourceId
                    && requiredConfirmations == _srcConfigs[i].requiredConfirmations,
                "a source's FDC id or floor is not the chain's"
            );
            // A mesh shares one address. Local lands wherever its key does.
            require(block.chainid == 31337 || _srcConfigs[i].srcDvn == address(_dvn), "srcDvn is not this DVN");
            _rewrite[i] = srcDvn != _srcConfigs[i].srcDvn;
        }
    }

    // As on chain: queued by the owner, executed after the timelock by
    // anyone, the upgrade first. A revert surfaces as it would on chain.
    function _rehearseUpgrade(
        FdcVerifierDVN _dvn,
        bytes memory _upgradeCall,
        bytes memory _srcConfigsCall
    )
        internal
    {
        bytes32 unchangedBefore = _upgradeKeeps(_dvn);
        address owner = _dvn.owner();
        uint256 delay = _dvn.getTimelockDurationSeconds();
        bool rewriteSources = _srcConfigsCall.length > 0;
        _callAs(owner, address(_dvn), _upgradeCall);
        if (rewriteSources) {
            _callAs(owner, address(_dvn), _srcConfigsCall);
        }
        if (delay > 0) {
            vm.warp(block.timestamp + delay);
            _dvn.executeTimelockedCall(_upgradeCall);
            if (rewriteSources) {
                _dvn.executeTimelockedCall(_srcConfigsCall);
            }
        }
        require(_upgradeKeeps(_dvn) == unchangedBefore, "rehearsal: the upgrade changed other state");
    }

    // What the upgrade must leave alone, as the new code reads it.
    function _upgradeKeeps(
        FdcVerifierDVN _dvn
    )
        internal view
        returns (bytes32)
    {
        return keccak256(
            abi.encode(
                _dvn.owner(),
                _dvn.getTimelockDurationSeconds(),
                _dvn.isPaused(),
                _dvn.getPausers(),
                _dvn.getUnpausers(),
                _dvn.localEid(),
                _dvn.relay(),
                _dvn.receiveUln302(),
                _dvn.feeLib(),
                _dvn.getMessageLibs(),
                _dvn.getConfiguredSrcEids()
            )
        );
    }

    function _callAs(
        address _from,
        address _to,
        bytes memory _data
    )
        internal
    {
        vm.prank(_from);
        // Bubbles the revert, as the Safe would see it.
        Address.functionCall(_to, _data);
    }

    function _implementationOf(
        address _proxy
    )
        internal view
        returns (address)
    {
        return address(uint160(uint256(vm.load(_proxy, ERC1967Utils.IMPLEMENTATION_SLOT))));
    }

    // The address save-deployed-addresses.ts recorded under `_name`.
    function _recordedAddress(
        string memory _record,
        string memory _name
    )
        internal view
        returns (address)
    {
        for (uint256 i = 0; vm.keyExistsJson(_record, string.concat("$[", vm.toString(i), "]")); i++) {
            string memory entry = string.concat("$[", vm.toString(i), "]");
            string memory name = vm.parseJsonString(_record, string.concat(entry, ".name"));
            if (keccak256(bytes(name)) == keccak256(bytes(_name))) {
                return vm.parseJsonAddress(_record, string.concat(entry, ".address"));
            }
        }
        revert(string.concat("no ", _name, " in the deploy record"));
    }

    function _logUpgrade(
        address _proxy,
        address _owner,
        address _implementation,
        bytes memory _upgradeCall,
        bytes memory _srcConfigsCall,
        bool _timelocked
    )
        internal pure
    {
        console2.log("Rehearsed on a fork, through the timelock where there is one, and read back.");
        console2.log("DVN proxy:     ", _proxy);
        console2.log("Owner:         ", _owner);
        console2.log("Upgrades to:   ", _implementation);
        bool rewriteSources = _srcConfigsCall.length > 0;
        console2.log("The owner queues, to the proxy, the upgrade:");
        console2.logBytes(_upgradeCall);
        if (rewriteSources) {
            console2.log("and the source configs:");
            console2.logBytes(_srcConfigsCall);
        } else {
            console2.log("Every source already names this DVN, so there are no source configs to queue.");
        }
        if (!_timelocked) {
            console2.log("No timelock: these execute at once, and there is nothing to execute later.");
            return;
        }
        console2.log("After the timelock, any account executes, to the proxy and in this order:");
        console2.logBytes(abi.encodeCall(IOwnableWithTimelock.executeTimelockedCall, (_upgradeCall)));
        if (rewriteSources) {
            console2.logBytes(abi.encodeCall(IOwnableWithTimelock.executeTimelockedCall, (_srcConfigsCall)));
        }
    }

    // The owner's calls as one batch for the Safe Transaction Builder.
    function _writeSafeBatch(
        string calldata _expectedNetwork,
        string memory _path,
        address _owner,
        address _proxy,
        bytes memory _upgradeCall,
        bytes memory _srcConfigsCall,
        bool _timelocked
    )
        internal
    {
        vm.createDir("deployment/upgrades", true);
        vm.writeFile(
            _path,
            string.concat(
                "{\"version\":\"1.0\",\"chainId\":\"",
                vm.toString(block.chainid),
                "\",\"createdAt\":",
                vm.toString(vm.unixTime()),
                _timelocked
                    ? ",\"meta\":{\"name\":\"Queue the FdcVerifierDVN upgrade on "
                    : ",\"meta\":{\"name\":\"Upgrade the FdcVerifierDVN on ",
                _expectedNetwork,
                _timelocked
                    ? "\",\"description\":\"Then, after the timelock, executeTimelockedCall each, in this order.\","
                    : "\",\"description\":\"No timelock: these execute at once.\",",
                "\"createdFromSafeAddress\":\"",
                vm.toString(_owner),
                "\"},\"transactions\":[",
                _safeTransaction(_proxy, _upgradeCall),
                _srcConfigsCall.length > 0 ? string.concat(",", _safeTransaction(_proxy, _srcConfigsCall)) : "",
                "]}\n"
            )
        );
        console2.log(string.concat("Safe batch of the owner's calls, before its checksum: ", _path));
    }

    function _safeTransaction(
        address _to,
        bytes memory _data
    )
        internal pure
        returns (string memory)
    {
        return string.concat(
            "{\"to\":\"",
            vm.toString(_to),
            "\",\"value\":\"0\",\"data\":\"",
            vm.toString(_data),
            "\",\"contractMethod\":null,\"contractInputsValues\":null}"
        );
    }

    function _logDeploymentInfo() internal view {
        // Lines formatted for save-deployed-addresses.ts; the record keeps
        // the latest known address per component (it is not an authoritative
        // current-stack manifest).
        _logImplementation(feeLibImplementation, "FdcDVNFeeLib");
        _logContract(feeLibAddr, "FdcDVNFeeLib");
        _logImplementation(dvnImplementation, "FdcVerifierDVN");
        _logContract(address(deployedDvn), "FdcVerifierDVN");
    }

    // Implementations are needed for source verification and as upgrade
    // baselines, so record them under their own name.
    function _logImplementation(
        address _addr,
        string memory _name
    )
        internal view
    {
        if (_addr == address(0)) {
            return;
        }
        console2.log(
            string.concat("DEPLOYED: ", _name, "Implementation, ", _name, ".sol: ", vm.toString(_addr))
        );
    }

    function _logContract(
        address _addr,
        string memory _name
    )
        internal view
    {
        if (_addr == address(0)) {
            return;
        }
        // The recorded source file is the proxy's, not the implementation's:
        // this address is a proxy, and the record exists for verification.
        console2.log(
            string.concat("DEPLOYED: ", _name, ", ", _name, "Proxy.sol: ", vm.toString(_addr))
        );
    }

    function _toUint8(
        uint256 _value
    )
        internal pure
        returns (uint8)
    {
        require(_value <= type(uint8).max, ConfigValueOutOfRange(_value, 8));
        return uint8(_value);
    }

    function _toUint16(
        uint256 _value
    )
        internal pure
        returns (uint16)
    {
        require(_value <= type(uint16).max, ConfigValueOutOfRange(_value, 16));
        return uint16(_value);
    }

    function _toUint32(
        uint256 _value
    )
        internal pure
        returns (uint32)
    {
        require(_value <= type(uint32).max, ConfigValueOutOfRange(_value, 32));
        return uint32(_value);
    }

    function _toUint64(
        uint256 _value
    )
        internal pure
        returns (uint64)
    {
        require(_value <= type(uint64).max, ConfigValueOutOfRange(_value, 64));
        return uint64(_value);
    }

    function _toUint128(
        uint256 _value
    )
        internal pure
        returns (uint128)
    {
        require(_value <= type(uint128).max, ConfigValueOutOfRange(_value, 128));
        return uint128(_value);
    }

}
