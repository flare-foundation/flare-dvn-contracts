// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {Script, console2} from "forge-std/Script.sol";
import {UlnBase, UlnConfig} from "@layerzerolabs/lz-evm-messagelib-v2/contracts/uln/UlnBase.sol";
import {FdcVerifierDVN} from "../../contracts/FdcVerifierDVN.sol";
import {FdcVerifierDVNProxy} from "../../contracts/FdcVerifierDVNProxy.sol";
import {IFdcVerifierDVN} from "../../contracts/userInterfaces/IFdcVerifierDVN.sol";

// solhint-disable no-console
contract DeployFdcVerifierDVN is Script {
    FdcVerifierDVN private dvn;

    /// @notice Reverts when a parsed JSON value exceeds the target integer
    ///         width, which would otherwise silently truncate (e.g. a
    ///         `requiredConfirmations` of 65537 wrapping to 1).
    error ConfigValueOutOfRange(uint256 value, uint8 bits);

    function run() external {
        uint256 deployerPrivateKey = vm.envUint("DEPLOYER_PRIVATE_KEY");
        address deployer = vm.addr(deployerPrivateKey);

        string memory network = _network();
        console2.log(string.concat("NETWORK: ", network));
        string memory config = vm.readFile(
            string.concat("deployment/chain-config/", network, ".json")
        );

        address relay = vm.parseJsonAddress(config, ".relay");
        address receiveUln302 = vm.parseJsonAddress(config, ".receiveUln302");
        uint32 localEid = _toUint32(vm.parseJsonUint(config, ".localEid"));
        address owner = vm.parseJsonAddress(config, ".owner");
        uint256 timelockDurationSeconds = vm.parseJsonUint(config, ".timelockDurationSeconds");

        vm.startBroadcast();

        // 1. Deploy the implementation and a UUPS proxy that initializes it with
        //    the deployer as owner to allow setup. The proxy is the DVN address.
        address implementation = address(new FdcVerifierDVN());
        dvn = FdcVerifierDVN(
            address(
                new FdcVerifierDVNProxy(
                    implementation,
                    relay,
                    receiveUln302,
                    localEid,
                    deployer
                )
            )
        );

        // 2. Add the source configs (inbound pathways).
        for (uint256 i = 0; _sourceExists(config, i); i++) {
            string memory path = string.concat(".sources[", vm.toString(i), "]");
            uint16 requiredConfirmations = _toUint16(
                vm.parseJsonUint(config, string.concat(path, ".requiredConfirmations"))
            );
            IFdcVerifierDVN.SourceConfig memory sourceConfig = IFdcVerifierDVN.SourceConfig({
                fdcSourceId: vm.parseJsonBytes32(config, string.concat(path, ".fdcSourceId")),
                sourceEndpointV2: vm.parseJsonAddress(config, string.concat(path, ".sourceEndpointV2")),
                requiredConfirmations: requiredConfirmations
            });
            uint32 srcEid = _toUint32(vm.parseJsonUint(config, string.concat(path, ".srcEid")));
            console2.log(string.concat("Adding source config for srcEid ", vm.toString(srcEid), "..."));
            dvn.addSourceConfig(srcEid, sourceConfig);
            _checkDefaultUlnConfirmations(receiveUln302, srcEid, sourceConfig.requiredConfirmations);
        }

        // 3. Allowlist the message libraries (send side).
        address[] memory sendLibs = vm.parseJsonAddressArray(config, ".sendLibs");
        for (uint256 i = 0; i < sendLibs.length; i++) {
            console2.log(string.concat("Allowlisting message lib ", vm.toString(sendLibs[i]), "..."));
            dvn.setMessageLib(sendLibs[i], true);
        }

        // 4. Grant the pause roles while the timelock is still off and the
        //    deployer still owns the DVN, so the grants apply immediately rather
        //    than queueing. Absent or empty arrays are fine.
        if (vm.keyExistsJson(config, ".pausers")) {
            address[] memory pausers = vm.parseJsonAddressArray(config, ".pausers");
            if (pausers.length > 0) {
                console2.log("Adding pausers...");
                dvn.addPausers(pausers);
            }
        }
        if (vm.keyExistsJson(config, ".unpausers")) {
            address[] memory unpausers = vm.parseJsonAddressArray(config, ".unpausers");
            if (unpausers.length > 0) {
                console2.log("Adding unpausers...");
                dvn.addUnpausers(unpausers);
            }
        }

        // 5. Add the timelock (0 keeps it off; testnet default).
        if (timelockDurationSeconds > 0) {
            console2.log("Setting timelock duration...");
            dvn.setTimelockDuration(timelockDurationSeconds);
        }

        // 6. Hand ownership to governance. Ownable2Step: this only nominates;
        //    governance must call acceptOwnership() to take over.
        if (owner != address(0) && owner != deployer) {
            console2.log("Transferring ownership to governance (pending acceptOwnership)...");
            dvn.transferOwnership(owner);
        }

        vm.stopBroadcast();

        _logDeploymentInfo();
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
        return vm.keyExistsJson(_config, string.concat(".sources[", vm.toString(_index), "].srcEid"));
    }

    // Best-effort sanity check: an OApp only commits our verification when the
    // recorded confirmations are >= its receive-ULN config's confirmations.
    // The config value is a floor (the worker may request stronger proofs),
    // but a floor below the chain's DEFAULT ULN config likely signals a
    // misconfiguration, so warn. Per-OApp custom configs cannot be enumerated
    // here and must be checked when onboarding.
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
        // Logs formatted for save-deployed-addresses.ts
        console2.log(
            string.concat(
                "DEPLOYED: FdcVerifierDVN, ",
                "FdcVerifierDVN.sol: ",
                vm.toString(address(dvn))
            )
        );
    }

    // Validate-then-cast: a JSON value wider than the target reverts loudly
    // instead of silently wrapping into a valid-looking (but wrong) config.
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
}
