// SPDX-License-Identifier: MIT
pragma solidity ^0.8.35;

// Deployment output is the point of a deploy script, and the address recorder
// parses it. Same waiver as DeployDvnStack.
// solhint-disable no-console

import {console2} from "forge-std/console2.sol";
import {MyOFT} from "../../contracts/mock/MyOFT.sol";
import {MyOFTScript} from "./MyOFTScript.sol";

/**
 * @title DeployMyOFT
 * @notice Deploys the `MyOFT` test token, one instance per chain, for
 *         exercising the DVN end to end.
 * @dev Separate from `DeployDvnStack` on purpose: this touches nothing the DVN
 *      depends on, so a mistake here cannot reach the stack. It is
 *      deliberately plainer, too - no CREATE3, no pins, no handover. The
 *      address is whatever the deployer's nonce gives, because nothing
 *      configures this token by a predetermined address the way OApps
 *      configure the DVN.
 *
 *      Peering the two instances and pointing their ULN config at the DVN is
 *      not done here: both need the other chain's address, so they follow once
 *      the second deployment exists.
 */
contract DeployMyOFT is MyOFTScript {
    string internal constant TOKEN_NAME = "MyOFT";
    string internal constant TOKEN_SYMBOL = "MOFT";

    /**
     * @param _expectedNetwork The network this run is meant for: a chain, or
     *        `<chain>-staging` to record the token beside that chain's staging
     *        stack. Its chain is checked against the one the RPC answers.
     * @param _owner Owner of the token and its endpoint delegate - one address
     *        takes both roles. Stated rather than defaulted to the deployer:
     *        it is the only account that can call `setPeer` on the token and
     *        `setConfig` on the endpoint, so whoever wires the mesh needs it,
     *        and that is not always whoever deploys.
     */
    function run(
        string calldata _expectedNetwork,
        address _owner
    )
        external
    {
        require(_owner != address(0), "owner is required: name the account that will wire this token");

        // Whatever forge signs with, matching the DVN wrapper's signer paths.
        address deployer = msg.sender;

        _requireNetwork(_expectedNetwork);
        // The full name, so a staging token is recorded with its staging DVN.
        console2.log(string.concat("NETWORK: ", _expectedNetwork));

        address endpoint = _endpointV2();
        require(endpoint.code.length > 0, "no EndpointV2 at the expected address on this chain");

        // Governance is deliberately not the Safe that owns the DVN: every new
        // chain needs setPeer and setConfig on this token, and putting a test
        // token's wiring behind a 3-of-9 multisig with an hour's timelock
        // would cost more than the token is worth.
        console2.log(string.concat("OWNER: ", vm.toString(_owner)));
        vm.startBroadcast(deployer);
        MyOFT token = new MyOFT(TOKEN_NAME, TOKEN_SYMBOL, endpoint, _owner);
        vm.stopBroadcast();

        // The form save-deployed-addresses.ts parses.
        console2.log(string.concat("DEPLOYED: MyOFT, MyOFT.sol: ", vm.toString(address(token))));
    }
}
