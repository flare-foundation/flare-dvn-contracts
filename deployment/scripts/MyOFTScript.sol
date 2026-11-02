// SPDX-License-Identifier: MIT
pragma solidity ^0.8.35;

import {Script} from "forge-std/Script.sol";

/**
 * @title MyOFTScript
 * @notice The chains `DeployMyOFT` and `WireMyOFT` run on: each one's network
 *         name, and where LayerZero put EndpointV2 on it.
 * @dev Not shared with `DeployDvnStack`, which keeps its own table: a test
 *      token's scripts must not be able to change the DVN deploy's.
 */
abstract contract MyOFTScript is Script {
    /// @dev `_expectedNetwork` is a chain, or `<chain>-staging` for that
    ///      chain's staging stack. Its chain must be the one behind --rpc-url.
    function _requireNetwork(string memory _expectedNetwork) internal view {
        string memory network = _network();
        bytes32 expected = keccak256(bytes(_expectedNetwork));
        require(
            expected == keccak256(bytes(network)) || expected == keccak256(bytes(string.concat(network, "-staging"))),
            string.concat("network mismatch: asked for ", _expectedNetwork, ", the RPC is ", network)
        );
    }

    /// @dev Kept here rather than in the chain config: nothing the DVN deploys
    ///      reads this, and that config is the DVN's manifest. LayerZero puts
    ///      EndpointV2 at one address across most testnets and another across
    ///      most mainnets, which is why these agree - not a rule, so each is
    ///      stated and `DeployMyOFT` checks for code there.
    function _endpointV2() internal view returns (address) {
        uint256 chainId = block.chainid;
        if (chainId == 114 || chainId == 11155111 || chainId == 421614) {
            return 0x6EDCE65403992e310A62460808c4b910D972f10f;
        }
        if (chainId == 14 || chainId == 1) {
            return 0x1a44076050125825900e736c501f859c50fE728c;
        }
        revert("no EndpointV2 recorded for this chain");
    }

    function _network() internal view returns (string memory) {
        uint256 chainId = block.chainid;
        if (chainId == 114) {
            return "coston2";
        }
        if (chainId == 11155111) {
            return "sepolia";
        }
        if (chainId == 421614) {
            return "arbitrum-sepolia";
        }
        if (chainId == 14) {
            return "flare";
        }
        if (chainId == 1) {
            return "ethereum";
        }
        revert("unsupported chain id");
    }
}
