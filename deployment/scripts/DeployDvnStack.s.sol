// SPDX-License-Identifier: MIT
pragma solidity ^0.8.35;

import {Script, console2} from "forge-std/Script.sol";
import {Create2} from "@openzeppelin/contracts/utils/Create2.sol";
import {Create3} from "@openzeppelin/contracts/utils/Create3.sol";
import {IRelay} from "flare-periphery/src/flare/IRelay.sol";
import {UlnBase, UlnConfig} from "@layerzerolabs/lz-evm-messagelib-v2/contracts/uln/UlnBase.sol";
import {FdcVerifierDVN} from "../../contracts/dvn/implementation/FdcVerifierDVN.sol";
import {FdcVerifierDVNProxy} from "../../contracts/dvn/implementation/FdcVerifierDVNProxy.sol";
import {FdcDVNFeeLib} from "../../contracts/dvn/implementation/FdcDVNFeeLib.sol";
import {FdcDVNFeeLibProxy} from "../../contracts/dvn/implementation/FdcDVNFeeLibProxy.sol";
import {IFdcVerifierDVN} from "../../contracts/userInterfaces/IFdcVerifierDVN.sol";
import {IFdcDVNFeeLib} from "../../contracts/userInterfaces/IFdcDVNFeeLib.sol";
import {IIFdcDVNFeeLib} from "../../contracts/dvn/interface/IIFdcDVNFeeLib.sol";
import {OwnableWithTimelock} from "../../contracts/utils/implementation/OwnableWithTimelock.sol";
import {ICreate3Deployer} from "../../contracts/userInterfaces/ICreate3Deployer.sol";
import {ISingletonFactory} from "./ISingletonFactory.sol";
import {Create3DeployerCode} from "./Create3DeployerCode.sol";

// solhint-disable no-console

/**
 * Deploys one chain's stack from `deployment/chain-config/<network>.json`:
 *
 *   0. Governance pre-flight, before anything is deployed: a config that could
 *      never hand ownership over is rejected unless it declares
 *      `keepDeployerAsOwner`.
 *   1. The fee lib, deployed here - or found at its deterministic address
 *      and adopted, when rerunning after an interrupted broadcast. Every
 *      network needs one - step 3 refuses a DVN without it.
 *   2. Destination configs for the managed fee lib, deployed or adopted.
 *   3. DVN wired to the fee and send libraries.
 *   4. Inbound source configs.
 *   5. Pause roles.
 *   6. Timelock and two-step governance handover, for contracts this run
 *      manages - deployed or adopted - and only where the config supplies a
 *      nonzero duration and owner.
 *
 * Helpers keep run() small enough for non-via-IR coverage builds.
 */
contract DeployDvnStack is Script {
    // Mirrors OwnableWithTimelock's own bound, which is internal to it. The
    // contract remains the real gate; checking here just fails the config
    // before a full simulated deploy instead of after one.
    uint256 internal constant MAX_TIMELOCK_DURATION_SECONDS = 7 days;

    // EIP-2470, deployed from a pre-signed transaction so it holds the same
    // address on every chain it has been pushed to. Verified present on Flare,
    // Songbird, Coston2, Ethereum, Sepolia, Base Sepolia and Arbitrum.
    address internal constant SINGLETON_FACTORY = 0xce0042B868300000d44A59004Da54A005ffdcf9f;

    // Its runtime code hash (read from Flare; the pre-signed transaction makes
    // it identical everywhere). An address is not code: a chain with the wrong
    // bytes there - a counterfeit chain, corrupt fork state, a wrong RPC - must
    // abort rather than hand the deployment to whatever answers.
    bytes32 internal constant SINGLETON_FACTORY_CODE_HASH =
        0xc4d5542b53a8b779595a20a8ddd60e58a6c49d3c3decc2df83ced1c69c8ca807;

    // All salts are fixed rather than configured, because their correctness
    // is that every chain uses the same value: a per-chain file is the one
    // place where that cannot be enforced. Changing any of them moves an
    // address permanently, so a redeployment bumps the version deliberately,
    // in code. The deployer has one salt only: it holds ownerless shared
    // infrastructure, so a rehearsal placing the frozen bytes at the
    // production address is the deployment production then reuses.
    bytes32 internal constant CREATE3_DEPLOYER_SALT = keccak256("flare.dvn.Create3Deployer.v1");
    // Both proxy salt pairs stay defined; which pair is live follows from the
    // address pins alone (_dvnSalt/_feeLibSalt), so there is no separate salt
    // swap to make - or forget - at production activation.
    bytes32 internal constant PRODUCTION_DVN_SALT = keccak256("flare.dvn.verifier.v1");
    bytes32 internal constant PRODUCTION_FEE_LIB_SALT = keccak256("flare.dvn.feeLib.v1");
    bytes32 internal constant REHEARSAL_DVN_SALT = keccak256("flare.dvn.verifier.rehearsal");
    bytes32 internal constant REHEARSAL_FEE_LIB_SALT = keccak256("flare.dvn.feeLib.rehearsal");

    // Where CREATE3_DEPLOYER_SALT puts the frozen deployer. Recorded rather than
    // only computed, so a change to the salt or the factory is caught too.
    address internal constant CREATE3_DEPLOYER = 0x4FAE96038011841666FCE9F1AB9A651aB324fC97;

    // The runtime the frozen creation code leaves behind, checked on reuse as
    // well as after deployment: the CREATE2 pin only proves where the deployer
    // must be, not that this chain's copy of it is genuine.
    bytes32 internal constant CREATE3_DEPLOYER_CODE_HASH =
        0x1e7149aa56cbfb78f5559312c8a648569ebf95caa9d9380bb301ac6e1a9d4667;

    // The account every proxy address derives from: CREATE3 salts are
    // namespaced by the deploying account, so a run signed by any other key
    // would deploy a parallel stack at addresses no other chain agrees with.
    // Zero until the account is chosen, which blocks every non-local run.
    address internal constant CANONICAL_DEPLOYER = address(0);

    // The production proxy addresses, and the whole production activation:
    // while both are zero, every run rehearses - deploying at rehearsal-salt
    // addresses that claim nothing production-shaped. Setting them moves
    // every run to the production salts, whose predictions must then equal
    // the pins, so a pin computed from anything but the production salts and
    // the canonical account aborts instead of landing elsewhere.
    address internal constant EXPECTED_DVN_PROXY = address(0);
    address internal constant EXPECTED_FEE_LIB_PROXY = address(0);

    // ERC-1967 implementation slot, to record a found proxy's implementation.
    bytes32 internal constant IMPLEMENTATION_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    // Internal so the test harness can drive `_run` and inspect the result.
    // deployedFeeLib is the lib this run manages - deployed here, or found
    // at the deterministic address by a rerun and adopted; feeLibFound says
    // which.
    FdcDVNFeeLib internal deployedFeeLib;
    FdcVerifierDVN internal deployedDvn;
    bool internal feeLibFound;
    // Address actually wired; equals deployedFeeLib whenever a feeLib block
    // exists.
    address internal feeLibAddr;
    // Implementations behind the proxies, always deployed by this run:
    // adoption upgrades a found proxy to its own implementation.
    address internal feeLibImplementation;
    address internal dvnImplementation;
    // Set by _resolveCreate3 before anything deploys; every proxy this run
    // deploys goes through it (a found fee lib is wired, not deployed).
    ICreate3Deployer internal create3;

    /// @notice Reverts when a JSON integer exceeds the target width.
    error ConfigValueOutOfRange(uint256 value, uint8 bits);

    // `_expectedNetwork` is the deployer's intent; the chain id behind
    // --rpc-url picks the config. A mismatch means the wrong RPC URL.
    function run(string calldata _expectedNetwork) external {
        // Whatever forge signs with: --private-key, --account or --ledger, so
        // the keystore and hardware-wallet paths both work. Forge's unsigned
        // default sender fails the canonical-deployer check on real networks.
        address deployer = msg.sender;

        string memory network = _network();
        require(
            keccak256(bytes(_expectedNetwork)) == keccak256(bytes(network)),
            string.concat("network mismatch: asked for ", _expectedNetwork, ", the RPC is ", network)
        );
        _requireCanonicalDeployer(network, deployer);
        console2.log(string.concat("NETWORK: ", network));
        string memory config = vm.readFile(
            string.concat("deployment/chain-config/", network, ".json")
        );

        // Explicit, so the broadcast signer is provably the checked account
        // rather than aligning with it by default.
        vm.startBroadcast(deployer);
        _run(config, deployer);
        vm.stopBroadcast();

        _logDeploymentInfo();
    }

    // The whole orchestration, broadcast-free, so tests can drive it with
    // synthetic configs.
    function _run(
        string memory _config,
        address _deployer
    )
        internal
    {
        _validateGovernanceConfig(_config, _deployer);
        _resolveCreate3();
        _requireDeployerAgreesWithPins(_deployer, EXPECTED_DVN_PROXY, EXPECTED_FEE_LIB_PROXY);
        _deployFeeLib(_config, _deployer);
        _setDstConfigs(_config);
        _deployDvn(_config, _deployer);
        _addSourceConfigs(_config);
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
        // `_handOver` skips the transfer for a zero owner and for one equal to
        // the deployer alike, leaving the deployer holding immediate control of
        // every proxy. Legitimate where the deploying key *is* governance, but
        // it has to be declared rather than inferred from an unfilled field.
        address owner = vm.parseJsonAddress(_config, ".owner");
        if (_keepDeployerAsOwner(_config)) {
            // Otherwise the flag lies: _handOver would hand over anyway.
            require(
                owner == address(0) || owner == _deployer,
                "keepDeployerAsOwner set but owner names someone else"
            );
            console2.log("WARNING: keepDeployerAsOwner - the deployer keeps immediate control of every proxy");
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
        // Read and check before branching: the exempt chain is a mesh property,
        // so a found lib has to agree with the manifest rather than silently
        // keeping whatever it was initialized with. Required, not defaulted - an
        // omitted key would charge the home chain for a relay that never happens.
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
        // Recovery is by detection, not configuration: the deterministic address
        // can only hold what this account deployed under this salt, so code
        // there is a prior run that died before the DVN. A config cannot name
        // a fee lib address at all - nothing can wire one from elsewhere. The
        // found lib is adopted whole: configured, reconciled - destinations
        // today's manifest does not name are removed, the configured set
        // being enumerable - and handed over below like a fresh deploy.
        address predicted = create3.addressOf(_deployer, _feeLibSalt());
        if (predicted.code.length > 0) {
            // Checked before calling through the proxy: an empty slot would
            // make every getter below die with a bare delegatecall failure.
            require(
                vm.load(predicted, IMPLEMENTATION_SLOT) != bytes32(0),
                "found fee lib has an empty implementation slot"
            );
            FdcDVNFeeLib found = FdcDVNFeeLib(predicted);
            // Deployed before the gate below only so the gate can compare
            // against this build's own value rather than a restated one.
            feeLibImplementation = address(new FdcDVNFeeLib());
            // Only this build's recovery generation is adopted automatically:
            // an older implementation may hold state today's code cannot see
            // (an upgrade cannot backfill the enumeration sets), and on a
            // pre-baseline build the getter does not exist at all.
            try found.FEE_LIB_VERSION() returns (uint256 foundVersion) {
                require(
                    foundVersion == FdcDVNFeeLib(feeLibImplementation).FEE_LIB_VERSION(),
                    "found fee lib is another recovery generation: migrate deliberately or finish by hand"
                );
            } catch {
                revert("found fee lib predates the recovery baseline: finish the earlier attempt by hand");
            }
            _requireRecoveryPosture(found, _deployer);
            // The old implementation's exact release still is not proven -
            // only its generation - so it is not trusted: adoption upgrades
            // the proxy to the implementation this build deployed, and the
            // manifest check below then reads the earlier attempt's storage
            // through today's code.
            found.upgradeToAndCall(feeLibImplementation, "");
            // The old implementation performed that upgrade; prove it landed
            // rather than trust it.
            require(
                vm.load(predicted, IMPLEMENTATION_SLOT) == bytes32(uint256(uint160(feeLibImplementation))),
                "the adoption upgrade did not land: recover by hand"
            );
            // Posture again, now read through this build's code: the
            // pre-upgrade answers came from the old implementation.
            _requireRecoveryPosture(found, _deployer);
            _validateFoundFeeLib(predicted, feeLibConfig);
            feeLibAddr = predicted;
            deployedFeeLib = found;
            feeLibFound = true;
            console2.log(string.concat("Found FdcDVNFeeLib already deployed: ", vm.toString(predicted)));
            return;
        }
        console2.log("Deploying FdcDVNFeeLib...");
        feeLibImplementation = address(new FdcDVNFeeLib());
        // The implementation address differs per chain and does not matter:
        // CREATE3 ignores creation code, so only the salt fixes the proxy.
        feeLibAddr = create3.deploy(
            _feeLibSalt(),
            abi.encodePacked(
                type(FdcDVNFeeLibProxy).creationCode,
                abi.encode(
                    feeLibImplementation,
                    _deployer,
                    feeLibConfig
                )
            )
        );
        deployedFeeLib = FdcDVNFeeLib(feeLibAddr);
        _requireLandedOnPin(feeLibAddr, EXPECTED_FEE_LIB_PROXY, "fee lib");
    }

    // 2. Per-destination pricing, on the managed fee lib - deployed or
    //    adopted, the deployer owns it (adoption requires that posture), and
    //    setDstConfig is an upsert, so reapplying the manifest is idempotent.
    function _setDstConfigs(
        string memory _config
    )
        internal
    {
        // Adoption reconciles before anything is applied: the manifest is the
        // whole truth, so destinations the earlier attempt priced but today's
        // manifest does not name are removed, not retained.
        if (feeLibFound) {
            uint32[] memory configured = deployedFeeLib.getConfiguredDstEids();
            for (uint256 i = 0; i < configured.length; i++) {
                if (_manifestDeclaresDst(_config, configured[i])) {
                    continue;
                }
                console2.log(
                    string.concat("Removing undeclared dst config for dstEid ", vm.toString(configured[i]), "...")
                );
                deployedFeeLib.removeDstConfig(configured[i]);
            }
        }
        // Absent and empty are the same state, and `_dstConfigExists` reports
        // both.
        if (!_dstConfigExists(_config, 0)) {
            console2.log("WARNING: no dstConfigs - no destination can be quoted");
            return;
        }
        if (address(deployedFeeLib) == address(0)) {
            return;
        }
        for (uint256 i = 0; _dstConfigExists(_config, i); i++) {
            string memory path = string.concat(".dstConfigs[", vm.toString(i), "]");
            uint32 dstEid = _toUint32(vm.parseJsonUint(_config, string.concat(path, ".dstEid")));
            // setDstConfig is an upsert, so a duplicated eid would silently
            // overwrite an earlier entry; reject it.
            for (uint256 j = 0; j < i; j++) {
                uint32 prior = _toUint32(
                    vm.parseJsonUint(_config, string.concat(".dstConfigs[", vm.toString(j), "].dstEid"))
                );
                require(prior != dstEid, "duplicate dstEid in dstConfigs");
            }
            console2.log(string.concat("Setting dst config for dstEid ", vm.toString(dstEid), "..."));
            deployedFeeLib.setDstConfig(
                dstEid,
                IFdcDVNFeeLib.DstConfig({
                    fixedUsd: _toUint128(vm.parseJsonUint(_config, string.concat(path, ".fixedUsd")))
                })
            );
        }
    }

    // 3. Deploy and initialize the DVN proxy with deployer ownership and
    //    the send-side wiring.
    function _deployDvn(
        string memory _config,
        address _deployer
    )
        internal
    {
        // Unconditional: a DVN without a fee lib accepts jobs quoted at ZERO, and
        // no network wants that. `local` used to be exempt; it now ships a fee
        // lib like every other config.
        require(feeLibAddr != address(0), "feeLib missing: a DVN without a fee lib quotes jobs at zero");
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
            // getFee reverts UnknownDestination and no OApp can quote or send.
            // Declare receive-only with "sendLibs": [] instead.
            require(
                _sendSideCanQuote(_config),
                "sendLibs set but no destination is priced: declare receive-only or price one"
            );
        }

        dvnImplementation = address(new FdcVerifierDVN());
        address relay = vm.parseJsonAddress(_config, ".relay");
        address receiveUln302 = vm.parseJsonAddress(_config, ".receiveUln302");
        uint32 localEid = _toUint32(vm.parseJsonUint(_config, ".localEid"));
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
        _requireLandedOnPin(address(deployedDvn), EXPECTED_DVN_PROXY, "DVN");
    }

    // 4. Add inbound source configs.
    function _addSourceConfigs(
        string memory _config
    )
        internal
    {
        address receiveUln302 = vm.parseJsonAddress(_config, ".receiveUln302");
        uint256 sourceCount = 0;
        for (uint256 i = 0; _sourceExists(_config, i); i++) {
            string memory path = string.concat(".sources[", vm.toString(i), "]");
            uint16 requiredConfirmations = _toUint16(
                vm.parseJsonUint(_config, string.concat(path, ".requiredConfirmations"))
            );
            IFdcVerifierDVN.SourceConfig memory sourceConfig = IFdcVerifierDVN.SourceConfig({
                fdcSourceId: vm.parseJsonBytes32(_config, string.concat(path, ".fdcSourceId")),
                sourceEndpointV2: vm.parseJsonAddress(_config, string.concat(path, ".sourceEndpointV2")),
                requiredConfirmations: requiredConfirmations
            });
            uint32 srcEid = _toUint32(vm.parseJsonUint(_config, string.concat(path, ".srcEid")));
            console2.log(string.concat("Adding source config for srcEid ", vm.toString(srcEid), "..."));
            deployedDvn.addSourceConfig(srcEid, sourceConfig);
            _checkDefaultUlnConfirmations(receiveUln302, srcEid, sourceConfig.requiredConfirmations);
            sourceCount++;
        }
        // A source-less DVN still quotes and accepts send-side jobs but cannot
        // verify any inbound packet; valid only for a send-only chain or a
        // deploy that adds sources later via addSourceConfig.
        if (sourceCount == 0) {
            console2.log("WARNING: no sources configured - the DVN cannot verify inbound packets yet");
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

    // 6. Enable the timelock, then nominate governance for the contracts
    //    this run manages, an adopted fee lib included; governance must
    //    accept ownership.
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
                string.concat("Transferring ", _name, " ownership to governance (pending acceptOwnership)...")
            );
            OwnableWithTimelock(_contract).transferOwnership(_owner);
        }
    }

    // Every proxy this run deploys goes through this: an address that follows
    // the deployer's nonce could not match another chain's, and there is no
    // configuration under which we want that. A chain holding neither the
    // deployer nor the EIP-2470 factory fails here; the remedy is to push the
    // factory's pre-signed transaction, not to deploy non-uniformly.
    function _resolveCreate3() internal {
        address predicted = Create2.computeAddress(
            CREATE3_DEPLOYER_SALT,
            keccak256(Create3DeployerCode.CREATION_CODE),
            SINGLETON_FACTORY
        );
        require(predicted == CREATE3_DEPLOYER, "Create3Deployer salt or factory changed: addresses would diverge");
        if (predicted.code.length == 0) {
            // Covers absence too: an empty or missing account hashes to zero
            // or to keccak(""), never to the factory's code.
            require(
                SINGLETON_FACTORY.codehash == SINGLETON_FACTORY_CODE_HASH,
                "no genuine EIP-2470 factory on this chain"
            );
            address deployed = ISingletonFactory(SINGLETON_FACTORY).deploy(
                Create3DeployerCode.CREATION_CODE,
                CREATE3_DEPLOYER_SALT
            );
            // A mismatch means the factory or the salt is not what we think.
            require(deployed == predicted, "Create3Deployer landed at an unexpected address");
            console2.log(string.concat("Deployed Create3Deployer: ", vm.toString(deployed)));
        }
        // Deployed by this run or found already there, the code must be the
        // frozen runtime before anything is deployed through it.
        require(
            predicted.codehash == CREATE3_DEPLOYER_CODE_HASH,
            "unexpected code at the Create3Deployer address"
        );
        create3 = ICreate3Deployer(predicted);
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

    // A found fee lib is only adopted from the one state an interrupted run
    // leaves behind: deployer-owned, nothing pending, timelock unarmed.
    // Anything else means a human already intervened - abort and let them
    // finish by hand. Checked twice: before the adoption upgrade, whose own
    // guards this posture is exactly what satisfies, and after it, when the
    // answers come from this build's code instead of the old one's.
    function _requireRecoveryPosture(
        FdcDVNFeeLib _lib,
        address _deployer
    )
        internal view
    {
        require(
            _lib.owner() == _deployer,
            "found fee lib is not deployer-owned: finish the earlier attempt by hand"
        );
        require(
            _lib.pendingOwner() == address(0),
            "found fee lib has a pending owner: finish the earlier handover by hand"
        );
        require(
            _lib.getTimelockDurationSeconds() == 0,
            "found fee lib has a timelock armed: finish the earlier attempt by hand"
        );
    }

    // A found fee lib must match today's manifest exactly; a disagreement
    // means the manifest changed between the attempts - abort rather than
    // reconcile silently. Runs after the adoption upgrade, so these getters
    // prove today's code reads the earlier attempt's storage correctly.
    function _validateFoundFeeLib(
        address _feeLib,
        IIFdcDVNFeeLib.FeeLibConfig memory _manifest
    )
        internal view
    {
        FdcDVNFeeLib lib = FdcDVNFeeLib(_feeLib);
        // The exempt chain has no setter, so a lib from an older run - or one
        // predating the field, whose missing getter makes this revert - would
        // keep exempting a destination that needs relaying. Only an upgrade
        // with a migration could correct it; this script must not adopt it.
        require(
            lib.fdcHomeEid() == _manifest.fdcHomeEid,
            "existing fee lib exempts a different chain from root relaying"
        );
        require(
            lib.srcNativeDecimals() == _manifest.srcNativeDecimals
                && lib.priceFeed() == _manifest.priceFeed
                && lib.verifyGasUnits() == _manifest.verifyGasUnits
                && lib.verifyCallDataSize() == _manifest.verifyCallDataSize
                && lib.rootRelayGasUnits() == _manifest.rootRelayGasUnits
                && lib.rootRelayCallDataSize() == _manifest.rootRelayCallDataSize,
            "found fee lib disagrees with today's manifest: fix the config or redeploy deliberately"
        );
    }

    // Whether the wired fee lib can quote anything. The JSON is authoritative
    // for deployed and adopted libs alike: every declared config was applied
    // above, or the run reverted.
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
        internal pure
    {
        if (keccak256(bytes(_networkName)) == keccak256(bytes("local"))) {
            return;
        }
        require(
            _deployer == CANONICAL_DEPLOYER,
            "not the canonical deployer: proxy addresses derive from that account, so it must sign every chain"
        );
        _requirePinnedAddresses(_deployer, EXPECTED_DVN_PROXY, EXPECTED_FEE_LIB_PROXY);
    }

    // Pins are checked as a pair so a partial activation cannot slip through
    // half-armed, and against predictions computed from the production salts
    // alone - never the live ones - so pins derived from anything else, the
    // rehearsal salts included, can never activate anything.
    function _requirePinnedAddresses(
        address _deployer,
        address _dvnPin,
        address _feeLibPin
    )
        internal pure
    {
        require(
            (_dvnPin == address(0)) == (_feeLibPin == address(0)),
            "one proxy pin set without the other: production activation is partial"
        );
        if (_dvnPin == address(0)) {
            return;
        }
        require(
            _predictProxy(_deployer, PRODUCTION_DVN_SALT) == _dvnPin,
            "DVN would not land at the pinned address: wrong pin value or wrong account"
        );
        require(
            _predictProxy(_deployer, PRODUCTION_FEE_LIB_SALT) == _feeLibPin,
            "fee lib would not land at the pinned address: wrong pin value or wrong account"
        );
    }

    // The preflight pins were checked against the restated derivation from
    // the compiled OpenZeppelin library; deployments execute the frozen
    // deployer's runtime. In production the two sources of truth must agree,
    // asked of the frozen deployer itself, so a derivation drift cannot
    // deploy anywhere the pins do not say.
    function _requireDeployerAgreesWithPins(
        address _deployer,
        address _dvnPin,
        address _feeLibPin
    )
        internal view
    {
        if (_dvnPin == address(0)) {
            return;
        }
        require(
            create3.addressOf(_deployer, PRODUCTION_DVN_SALT) == _dvnPin,
            "frozen deployer disagrees with the DVN pin"
        );
        require(
            create3.addressOf(_deployer, PRODUCTION_FEE_LIB_SALT) == _feeLibPin,
            "frozen deployer disagrees with the fee lib pin"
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

    // Which salt pair is live follows from the pins alone: zero pins
    // rehearse, set pins deploy production. There is no third state - the
    // pair rule above rejects one pin without the other before any broadcast.
    function _dvnSalt() internal pure returns (bytes32) {
        return EXPECTED_DVN_PROXY == address(0) ? REHEARSAL_DVN_SALT : PRODUCTION_DVN_SALT;
    }

    function _feeLibSalt() internal pure returns (bytes32) {
        return EXPECTED_FEE_LIB_PROXY == address(0) ? REHEARSAL_FEE_LIB_SALT : PRODUCTION_FEE_LIB_SALT;
    }

    // Restates the Create3Deployer's derivation - the caller-namespaced salt,
    // then CREATE3 - so the pins hold before the deployer exists on a chain,
    // and independently of the contract they are checking.
    function _predictProxy(
        address _deployer,
        bytes32 _salt
    )
        internal pure
        returns (address)
    {
        return Create3.computeAddress(keccak256(abi.encode(_deployer, _salt)), CREATE3_DEPLOYER);
    }

    function _network() internal view returns (string memory) {
        uint256 chainId = block.chainid;
        if (chainId == 114) {
            return "coston2";
        } else if (chainId == 11155111) {
            return "sepolia";
        } else if (chainId == 84532) {
            return "base-sepolia";
        } else if (chainId == 31337) {
            return "local";
        }
        revert(string.concat("Unsupported chain id: ", vm.toString(chainId)));
    }

    function _sourceExists(
        string memory _config,
        uint256 _index
    )
        internal view
        returns (bool)
    {
        // Element existence, not a field: a malformed element then fails its
        // own parse loudly instead of silently truncating the loop.
        return vm.keyExistsJson(_config, string.concat(".sources[", vm.toString(_index), "]"));
    }

    function _dstConfigExists(
        string memory _config,
        uint256 _index
    )
        internal view
        returns (bool)
    {
        // Element existence, not a field (see _sourceExists).
        return vm.keyExistsJson(_config, string.concat(".dstConfigs[", vm.toString(_index), "]"));
    }

    // Whether the manifest prices `_dstEid`; linear, like the apply loop.
    function _manifestDeclaresDst(
        string memory _config,
        uint32 _dstEid
    )
        internal view
        returns (bool)
    {
        for (uint256 i = 0; _dstConfigExists(_config, i); i++) {
            uint32 declared = _toUint32(
                vm.parseJsonUint(_config, string.concat(".dstConfigs[", vm.toString(i), "].dstEid"))
            );
            if (declared == _dstEid) {
                return true;
            }
        }
        return false;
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

    function _logDeploymentInfo() internal view {
        // Lines formatted for save-deployed-addresses.ts. Found addresses
        // log as WIRED; the record keeps the latest known address per
        // component (it is not an authoritative current-stack manifest).
        _logImplementation(feeLibImplementation, "FdcDVNFeeLib");
        _logContract(!feeLibFound, feeLibAddr, "FdcDVNFeeLib");
        _logImplementation(dvnImplementation, "FdcVerifierDVN");
        _logContract(true, address(deployedDvn), "FdcVerifierDVN");
    }

    // Implementations are needed for source verification and as upgrade
    // baselines, so record them under their own name. Always deployed by
    // this run: adoption upgrades a found proxy to its own implementation.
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
        bool _deployedHere,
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
            string.concat(
                _deployedHere ? "DEPLOYED: " : "WIRED: ", _name, ", ", _name, "Proxy.sol: ", vm.toString(_addr)
            )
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
