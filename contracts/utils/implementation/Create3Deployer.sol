// SPDX-License-Identifier: MIT
pragma solidity ^0.8.35;

import {Create3} from "@openzeppelin/contracts/utils/Create3.sol";
import {ICreate3Deployer} from "../../userInterfaces/ICreate3Deployer.sol";

/**
 * @title Create3Deployer
 * @notice Deploys a contract to an address that depends only on the deploying
 *         account and a salt - not on the contract's creation code. Two chains
 *         therefore agree on the address even where constructor arguments
 *         differ, which plain CREATE2 cannot do because arguments enter its
 *         init-code hash.
 * @dev The CREATE3 mechanism itself is OpenZeppelin's `Create3`. This adds the
 *      two things a shared deployer needs and a library cannot provide: a stable
 *      address across chains, and salts that only their claimant can use.
 *
 *      It must sit at the same address on every chain for the addresses it hands
 *      out to match, which is why it takes no constructor arguments - its
 *      creation code is then identical everywhere. Deploy it through the
 *      EIP-2470 Singleton Factory (`0xce0042B868300000d44A59004Da54A005ffdcf9f`,
 *      at that address on every chain its pre-signed transaction has been
 *      pushed to) with a fixed salt.
 */
contract Create3Deployer is ICreate3Deployer {
    /// @inheritdoc ICreate3Deployer
    function deploy(
        bytes32 _salt,
        bytes calldata _creationCode
    )
        external
        returns (address _deployed)
    {
        bytes32 salt = _effectiveSalt(msg.sender, _salt);
        // Named here rather than left to the CREATE2 collision inside Create3,
        // which reports the intermediate proxy rather than the salt at fault.
        require(Create3.computeAddress(salt).code.length == 0, SaltAlreadyUsed(_salt));
        // Not payable: no proxy here takes a payable constructor, and value it
        // could not forward would have to be refunded or trapped.
        _deployed = Create3.deploy(0, salt, _creationCode);
        // Init code may legally return nothing; that would spend the child on
        // an empty account. Reverting rolls it back, keeping the salt usable.
        require(_deployed.code.length > 0, EmptyRuntimeCode());
    }

    /// @inheritdoc ICreate3Deployer
    function addressOf(
        address _deployer,
        bytes32 _salt
    )
        external view
        returns (address)
    {
        return Create3.computeAddress(_effectiveSalt(_deployer, _salt));
    }

    /**
     * @dev The caller is mixed into the salt, so an address is reachable only by
     *      the account that claimed it. The salt itself is public in the calldata
     *      of the first chain's deployment, so without this anyone could then
     *      occupy the address we intend to use on a chain not yet reached.
     */
    function _effectiveSalt(
        address _deployer,
        bytes32 _salt
    )
        internal pure
        returns (bytes32)
    {
        return keccak256(abi.encode(_deployer, _salt));
    }
}
