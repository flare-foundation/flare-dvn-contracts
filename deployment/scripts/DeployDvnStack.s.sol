// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {Script, console2} from "forge-std/Script.sol";
import {UlnBase, UlnConfig} from "@layerzerolabs/lz-evm-messagelib-v2/contracts/uln/UlnBase.sol";
import {FdcVerifierDVN} from "../../contracts/dvn/implementation/FdcVerifierDVN.sol";
import {FdcVerifierDVNProxy} from "../../contracts/dvn/implementation/FdcVerifierDVNProxy.sol";
import {FdcDVNFeeLib} from "../../contracts/dvn/implementation/FdcDVNFeeLib.sol";
import {FdcDVNFeeLibProxy} from "../../contracts/dvn/implementation/FdcDVNFeeLibProxy.sol";
import {FtsoV2PriceStore} from "../../contracts/ftso/implementation/FtsoV2PriceStore.sol";
import {FtsoV2PriceStoreProxy} from "../../contracts/ftso/implementation/FtsoV2PriceStoreProxy.sol";
import {IFdcVerifierDVN} from "../../contracts/userInterfaces/IFdcVerifierDVN.sol";
import {IFdcDVNFeeLib} from "../../contracts/userInterfaces/IFdcDVNFeeLib.sol";
import {IIFdcDVNFeeLib} from "../../contracts/dvn/interface/IIFdcDVNFeeLib.sol";
import {IFtsoV2PriceStore} from "../../contracts/userInterfaces/IFtsoV2PriceStore.sol";
import {OwnableWithTimelock} from "../../contracts/utils/implementation/OwnableWithTimelock.sol";

// solhint-disable no-console

/**
 * Deploys one chain's stack from `deployment/chain-config/<network>.json`:
 *
 *   1. Optional price store, or `store.address`.
 *   2. Optional fee lib, or `feeLib.address`; its USD source defaults to the
 *      store.
 *   3. Destination configs for a newly deployed fee lib.
 *   4. DVN wired to the fee and send libraries.
 *   5. Inbound source configs.
 *   6. Pause roles.
 *   7. Timelock and two-step governance handover, for contracts deployed here
 *      and only where the config supplies a nonzero duration and owner.
 *
 * Helpers keep run() small enough for non-via-IR coverage builds.
 */
contract DeployDvnStack is Script {
    // Mirrors OwnableWithTimelock's own bound, which is internal to it. The
    // contract remains the real gate; checking here just fails the config
    // before a full simulated deploy instead of after one.
    uint256 internal constant MAX_TIMELOCK_DURATION_SECONDS = 7 days;

    // Internal so the test harness can drive `_run` and inspect the result.
    FtsoV2PriceStore internal deployedStore;
    FdcDVNFeeLib internal deployedFeeLib;
    FdcVerifierDVN internal deployedDvn;
    // Addresses actually wired (deployed by this run or supplied via
    // "store.address" / "feeLib.address").
    address internal storeAddr;
    address internal feeLibAddr;
    // Implementations behind the proxies, zero unless deployed by this run.
    address internal storeImplementation;
    address internal feeLibImplementation;
    address internal dvnImplementation;

    /// @notice Reverts when a JSON integer exceeds the target width.
    error ConfigValueOutOfRange(uint256 value, uint8 bits);

    /// @notice Reverts unless a bytes32 JSON feed id is a zero-padded bytes21.
    error InvalidFeedIdPadding(bytes32 value);

    // `_expectedNetwork` is the deployer's intent; the chain id behind
    // --rpc-url picks the config. A mismatch means the wrong RPC URL.
    function run(string calldata _expectedNetwork) external {
        // Whatever forge signs with: --private-key, --account, --ledger or
        // the default sender. Deriving it from a raw environment key instead
        // would rule out the keystore and hardware-wallet paths.
        address deployer = msg.sender;

        string memory network = _network();
        require(
            keccak256(bytes(_expectedNetwork)) == keccak256(bytes(network)),
            string.concat("network mismatch: asked for ", _expectedNetwork, ", the RPC is ", network)
        );
        console2.log(string.concat("NETWORK: ", network));
        string memory config = vm.readFile(
            string.concat("deployment/chain-config/", network, ".json")
        );

        vm.startBroadcast();
        _run(config, network, deployer);
        vm.stopBroadcast();

        _logDeploymentInfo();
    }

    // The whole orchestration, broadcast-free, so tests can drive it with
    // synthetic configs.
    function _run(
        string memory _config,
        string memory _networkName,
        address _deployer
    )
        internal
    {
        _validateGovernanceConfig(_config, _networkName);
        _deployStore(_config, _deployer);
        _deployFeeLib(_config, _networkName, _deployer);
        _setDstConfigs(_config);
        _deployDvn(_config, _networkName, _deployer);
        _addSourceConfigs(_config);
        _grantPauseRoles(_config);
        _handOverGovernance(_config, _deployer);
    }

    // 0. Pre-flight on the governance parameters. Runs before anything is
    //    deployed: the handover is the last step, so checking there would fail
    //    only after three proxies are already on chain.
    function _validateGovernanceConfig(
        string memory _config,
        string memory _networkName
    )
        internal
    {
        // Without an owner `_handOver` silently skips the transfer, so the
        // handover never happens and the deployer keeps immediate control of
        // every proxy. Recoverable by calling transferOwnership later — the
        // hazard is that nothing says it was missed.
        require(
            vm.parseJsonAddress(_config, ".owner") != address(0) ||
            keccak256(bytes(_networkName)) == keccak256(bytes("local")),
            "owner missing: ownership would never be handed over"
        );
        // Warnings, not requires: both are legitimate while bringing a stack
        // up, but neither should reach production unnoticed.
        uint256 timelockDurationSeconds = vm.parseJsonUint(_config, ".timelockDurationSeconds");
        require(timelockDurationSeconds <= MAX_TIMELOCK_DURATION_SECONDS, "timelockDurationSeconds exceeds 7 days");
        if (timelockDurationSeconds == 0) {
            console2.log("WARNING: timelockDurationSeconds is 0 - every owner call executes immediately");
        }
        if (_addressArrayEmpty(_config, ".pausers") || _addressArrayEmpty(_config, ".unpausers")) {
            console2.log("WARNING: empty pauser or unpauser set - there is no fast pause valve");
        }
    }

    // 1. Optional proof-backed store (omit on Flare; `store.address` wires
    //    an existing one).
    function _deployStore(
        string memory _config,
        address _deployer
    )
        internal
    {
        if (!vm.keyExistsJson(_config, ".store")) {
            return;
        }
        if (vm.keyExistsJson(_config, ".store.address")) {
            storeAddr = vm.parseJsonAddress(_config, ".store.address");
            _validateStore(storeAddr, vm.parseJsonAddress(_config, ".relay"));
            return;
        }
        console2.log("Deploying FtsoV2PriceStore...");
        IFtsoV2PriceStore.StoreConfig memory storeConfig = IFtsoV2PriceStore.StoreConfig({
            relay: vm.parseJsonAddress(_config, ".relay"),
            feedId: _toBytes21(vm.parseJsonBytes32(_config, ".store.feedId")),
            minTurnoutBIPS: _toUint16(vm.parseJsonUint(_config, ".store.minTurnoutBIPS"))
        });
        storeImplementation = address(new FtsoV2PriceStore());
        FtsoV2PriceStoreProxy storeProxy = new FtsoV2PriceStoreProxy(
            storeImplementation,
            _deployer,
            storeConfig
        );
        deployedStore = FtsoV2PriceStore(address(storeProxy));
        storeAddr = address(deployedStore);
    }

    // 2. Optional fee lib; its USD source defaults to the store (zero means
    //    registry FtsoV2, which exists only on a Flare-family chain).
    function _deployFeeLib(
        string memory _config,
        string memory _networkName,
        address _deployer
    )
        internal
    {
        if (!vm.keyExistsJson(_config, ".feeLib")) {
            return;
        }
        if (vm.keyExistsJson(_config, ".feeLib.address")) {
            feeLibAddr = vm.parseJsonAddress(_config, ".feeLib.address");
            _validateFeeLib(feeLibAddr);
            return;
        }
        address ftsoV2Source = vm.keyExistsJson(_config, ".feeLib.ftsoV2Source")
            ? vm.parseJsonAddress(_config, ".feeLib.ftsoV2Source")
            : storeAddr;
        // A zero source sends the fee lib to Flare's ContractRegistry, which
        // has code only on a Flare-family chain. Anywhere else the call
        // returns nothing and the decode reverts empty, surfacing inside
        // LayerZero's quote() as a bare revert nothing can attribute.
        require(
            ftsoV2Source != address(0) || _isFlareChain(_networkName),
            "feeLib has no USD source: add a store or feeLib.ftsoV2Source"
        );
        console2.log("Deploying FdcDVNFeeLib...");
        bytes21 srcNativeFeedId = _toBytes21(vm.parseJsonBytes32(_config, ".feeLib.srcNativeFeedId"));
        // When the USD source is this run's store (deployed or reused), its
        // feed id must equal the fee lib's, or every nonzero-fixedUsd quote
        // reverts WrongFeedId. Read via storeAddr, which is set on both paths.
        if (ftsoV2Source == storeAddr && storeAddr != address(0)) {
            require(
                FtsoV2PriceStore(storeAddr).feedId() == srcNativeFeedId,
                "feeLib.srcNativeFeedId does not match the store feedId"
            );
        }
        IIFdcDVNFeeLib.FeeLibConfig memory feeLibConfig = IIFdcDVNFeeLib.FeeLibConfig({
            srcNativeDecimals: _toUint8(vm.parseJsonUint(_config, ".feeLib.srcNativeDecimals")),
            priceFeed: vm.parseJsonAddress(_config, ".feeLib.priceFeed"),
            ftsoV2Source: ftsoV2Source,
            srcNativeFeedId: srcNativeFeedId,
            maxSrcUsdAgeSeconds: _toUint64(vm.parseJsonUint(_config, ".feeLib.maxSrcUsdAgeSeconds"))
        });
        feeLibImplementation = address(new FdcDVNFeeLib());
        FdcDVNFeeLibProxy feeLibProxy = new FdcDVNFeeLibProxy(feeLibImplementation, _deployer, feeLibConfig);
        deployedFeeLib = FdcDVNFeeLib(address(feeLibProxy));
        feeLibAddr = address(deployedFeeLib);
    }

    // 3. Per-destination pricing; only on a fee lib deployed by this run
    //    (setting config on an existing one requires its owner).
    function _setDstConfigs(
        string memory _config
    )
        internal
    {
        if (!vm.keyExistsJson(_config, ".dstConfigs")) {
            return;
        }
        // Before the reuse branch, whose message would otherwise mask this.
        if (!_dstConfigExists(_config, 0)) {
            console2.log("WARNING: dstConfigs is empty - no destination can be quoted");
            return;
        }
        // Only a fee lib deployed this run can be configured here (setDstConfig
        // is owner-only); for a reused or absent one the present configs are
        // not applied.
        if (address(deployedFeeLib) == address(0)) {
            if (feeLibAddr != address(0)) {
                console2.log("WARNING: dstConfigs present but fee lib was reused - set them via its owner; skipping");
            }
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
                    fixedUsd: _toUint128(vm.parseJsonUint(_config, string.concat(path, ".fixedUsd"))),
                    gasUnits: _toUint64(vm.parseJsonUint(_config, string.concat(path, ".gasUnits"))),
                    callDataSize: _toUint32(vm.parseJsonUint(_config, string.concat(path, ".callDataSize"))),
                    gasPremiumBps: _toUint16(vm.parseJsonUint(_config, string.concat(path, ".gasPremiumBps")))
                })
            );
        }
    }

    // 4. Deploy and initialize the DVN proxy with deployer ownership and
    //    the send-side wiring.
    function _deployDvn(
        string memory _config,
        string memory _networkName,
        address _deployer
    )
        internal
    {
        // A DVN without a fee lib accepts jobs quoted at ZERO; allow that
        // only on the local dev chain.
        if (feeLibAddr == address(0)) {
            require(
                keccak256(bytes(_networkName)) == keccak256(bytes("local")),
                "feeLib missing: a DVN without a fee lib quotes jobs at zero"
            );
            console2.log("WARNING: no feeLib configured - jobs are quoted at ZERO until setFeeLib is called");
        }
        // Empty means receive-only: assignJob reverts for every caller.
        if (_addressArrayEmpty(_config, ".sendLibs")) {
            console2.log("WARNING: no send libraries configured - this DVN cannot sell jobs");
        }

        dvnImplementation = address(new FdcVerifierDVN());
        FdcVerifierDVNProxy dvnProxy = new FdcVerifierDVNProxy(
            dvnImplementation,
            vm.parseJsonAddress(_config, ".relay"),
            vm.parseJsonAddress(_config, ".receiveUln302"),
            _toUint32(vm.parseJsonUint(_config, ".localEid")),
            _deployer,
            feeLibAddr,
            vm.parseJsonAddressArray(_config, ".sendLibs")
        );
        deployedDvn = FdcVerifierDVN(address(dvnProxy));
    }

    // 5. Add inbound source configs.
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

    // 6. Grant pause roles before enabling the timelock or handing over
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

    // 7. Enable the timelock, then nominate governance for contracts
    //    deployed here; existing contracts are untouched, and governance
    //    must accept ownership.
    function _handOverGovernance(
        string memory _config,
        address _deployer
    )
        internal
    {
        uint256 timelockDurationSeconds = vm.parseJsonUint(_config, ".timelockDurationSeconds");
        address owner = vm.parseJsonAddress(_config, ".owner");
        _handOver(address(deployedStore), "FtsoV2PriceStore", timelockDurationSeconds, owner, _deployer);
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

    // A reused store must exist, be wired to this relay, and be initialized —
    // a non-contract, wrong-relay, or uninitialized address fails here, not at
    // first publish or read. A coincidentally-initialized wrong address is not
    // caught; the address is a reviewed governance parameter.
    function _validateStore(
        address _store,
        address _relay
    )
        internal view
    {
        require(_store.code.length > 0, "store.address has no code");
        require(FtsoV2PriceStore(_store).relay() == _relay, "store.address relay mismatch");
        require(FtsoV2PriceStore(_store).feedId() != bytes21(0), "store.address not initialized");
    }

    // A reused fee lib must exist and be initialized — a non-contract or
    // uninitialized address fails here, not at first quote. A
    // coincidentally-initialized wrong address is not caught; the address is a
    // reviewed governance parameter.
    function _validateFeeLib(
        address _feeLib
    )
        internal view
    {
        require(_feeLib.code.length > 0, "feeLib.address has no code");
        // decimals and feed id are set at init and never zeroed, so they are
        // reliable "initialized" proxies. priceFeed is intentionally NOT
        // checked: zero is the valid fail-closed incident state
        // (setPriceFeed(0)), not an uninitialized fee lib.
        require(FdcDVNFeeLib(_feeLib).srcNativeDecimals() != 0, "feeLib.address not initialized");
        require(FdcDVNFeeLib(_feeLib).srcNativeFeedId() != bytes21(0), "feeLib.address not initialized");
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
        // Lines formatted for save-deployed-addresses.ts. Reused addresses
        // log as WIRED; the record keeps the latest known address per
        // component (it is not an authoritative current-stack manifest).
        _logImplementation(storeImplementation, "FtsoV2PriceStore");
        _logContract(address(deployedStore) != address(0), storeAddr, "FtsoV2PriceStore");
        _logImplementation(feeLibImplementation, "FdcDVNFeeLib");
        _logContract(address(deployedFeeLib) != address(0), feeLibAddr, "FdcDVNFeeLib");
        _logImplementation(dvnImplementation, "FdcVerifierDVN");
        _logContract(true, address(deployedDvn), "FdcVerifierDVN");
    }

    // Implementations are needed for source verification and as upgrade
    // baselines, so record them under their own name. Zero for a reused proxy,
    // whose implementation this run did not deploy.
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
        console2.log(
            string.concat(
                _deployedHere ? "DEPLOYED: " : "WIRED: ", _name, ", ", _name, ".sol: ", vm.toString(_addr)
            )
        );
    }

    // Chains whose ContractRegistry resolves the canonical FtsoV2, so a fee
    // lib may leave its USD source zero. Listed by name rather than chain id
    // because the harness drives _run with synthetic network names.
    function _isFlareChain(
        string memory _networkName
    )
        internal pure
        returns (bool)
    {
        bytes32 name = keccak256(bytes(_networkName));
        return name == keccak256(bytes("flare")) ||
            name == keccak256(bytes("songbird")) ||
            name == keccak256(bytes("coston2")) ||
            name == keccak256(bytes("coston"));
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

    function _toBytes21(
        bytes32 _value
    )
        internal pure
        returns (bytes21)
    {
        require(uint256(_value) % (1 << 88) == 0, InvalidFeedIdPadding(_value));
        return bytes21(_value);
    }
}
