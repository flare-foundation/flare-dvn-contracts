// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Test} from "forge-std/Test.sol";
import {OwnableWithTimelockHarness} from "./utils/OwnableWithTimelockHarness.sol";

/**
 * @title StorageNamespacesTest
 * @notice Guards the ERC-7201 namespaced storage slots this project owns. Each
 *         must equal the derivation from its documented id and differ from the
 *         ERC-1967 proxy slots. Assembly-backed namespaces do not appear in
 *         `forge inspect storage-layout` and the upgrade-safety validator checks
 *         only the annotated struct, not that the accessor uses the derived slot,
 *         so this is the only mechanical check that a hand-written slot constant
 *         is correct. New modules (e.g. a pause namespace) add their case here.
 */
contract StorageNamespacesTest is Test {
    OwnableWithTimelockHarness internal timelock;

    function setUp() public {
        timelock = new OwnableWithTimelockHarness();
    }

    function testTimelockNamespaceMatchesDerivation() public view {
        assertEq(
            timelock.stateSlot(),
            _erc7201("utils.OwnableWithTimelock.State"),
            "timelock accessor slot must equal its ERC-7201 derivation"
        );
    }

    function testProjectNamespacesDifferFromErc1967Slots() public view {
        bytes32 slot = timelock.stateSlot();
        assertTrue(slot != _erc1967("eip1967.proxy.implementation"), "collides with ERC-1967 implementation");
        assertTrue(slot != _erc1967("eip1967.proxy.admin"), "collides with ERC-1967 admin");
        assertTrue(slot != _erc1967("eip1967.proxy.beacon"), "collides with ERC-1967 beacon");
    }

    /// @dev ERC-7201: keccak256(abi.encode(uint256(keccak256(id)) - 1)) & ~0xff.
    function _erc7201(string memory _id) internal pure returns (bytes32) {
        return keccak256(abi.encode(uint256(keccak256(bytes(_id))) - 1)) & ~bytes32(uint256(0xff));
    }

    /// @dev ERC-1967: keccak256(id) - 1 (no low-byte masking).
    function _erc1967(string memory _id) internal pure returns (bytes32) {
        return bytes32(uint256(keccak256(bytes(_id))) - 1);
    }
}
