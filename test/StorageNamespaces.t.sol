// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Test} from "forge-std/Test.sol";
import {PausableWithRolesHarness} from "./utils/PausableWithRolesHarness.sol";

/**
 * @title StorageNamespacesTest
 * @notice Guards the ERC-7201 namespaced storage slots this project owns. Each
 *         accessor must resolve to the derivation from its documented id, the
 *         project namespaces must be pairwise distinct, and none may collide
 *         with the ERC-1967 proxy slots. Assembly-backed namespaces do not
 *         appear in `forge inspect storage-layout`, and the upgrade-safety
 *         validator checks only the annotated struct, not that the accessor uses
 *         the derived slot — so this is the only mechanical check that a
 *         hand-written slot constant is correct. New modules add their case here.
 */
contract StorageNamespacesTest is Test {
    PausableWithRolesHarness internal ns;

    function setUp() public {
        ns = new PausableWithRolesHarness();
    }

    function testNamespacesMatchDerivation() public view {
        assertEq(
            ns.timelockStateSlot(),
            _erc7201("utils.OwnableWithTimelock.State"),
            "timelock accessor slot must equal its ERC-7201 derivation"
        );
        assertEq(
            ns.pauseStateSlot(),
            _erc7201("utils.PausableWithRoles.State"),
            "pause accessor slot must equal its ERC-7201 derivation"
        );
    }

    function testProjectNamespacesArePairwiseDistinct() public view {
        assertTrue(ns.timelockStateSlot() != ns.pauseStateSlot(), "timelock and pause namespaces collide");
    }

    function testProjectNamespacesDifferFromErc1967Slots() public view {
        bytes32 impl = _erc1967("eip1967.proxy.implementation");
        bytes32 admin = _erc1967("eip1967.proxy.admin");
        bytes32 beacon = _erc1967("eip1967.proxy.beacon");
        bytes32[2] memory slots = [ns.timelockStateSlot(), ns.pauseStateSlot()];
        for (uint256 i = 0; i < slots.length; i++) {
            assertTrue(slots[i] != impl, "collides with ERC-1967 implementation");
            assertTrue(slots[i] != admin, "collides with ERC-1967 admin");
            assertTrue(slots[i] != beacon, "collides with ERC-1967 beacon");
        }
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
