// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Test} from "forge-std/Test.sol";
import {IIPausableWithRoles} from "../contracts/utils/interface/IIPausableWithRoles.sol";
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
 *
 *         A correct root is not enough: every field's position *within* the
 *         struct is also part of the layout, and reads and writes both move when
 *         one is reordered, so no behavioral test can see it. Each namespace is
 *         therefore filled with distinct values and read back raw, slot by slot.
 */
contract StorageNamespacesTest is Test {
    // Distinct, individually identifiable values.
    uint256 private constant DURATION = 3 days;
    address private constant PAUSER_B = address(0xBB01);
    address private constant UNPAUSER_C = address(0xCC02);
    address private constant PAUSER_D = address(0xDD03);

    PausableWithRolesHarness internal ns;

    // The call queued but never executed, so an entry survives in timelockedCalls.
    bytes32 private queuedCallHash;
    uint256 private queuedAllowedAfter;

    function setUp() public {
        ns = new PausableWithRolesHarness();
        ns.initialize();
        _fillBothNamespaces();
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

    /// @dev Swapping `executing` and `timelockDurationSeconds` would make a stale
    ///      duration read as `executing` and bypass the timelock outright.
    function testTimelockNamespaceFieldLayout() public view {
        uint256 root = uint256(_erc7201("utils.OwnableWithTimelock.State"));

        uint256 word = _load(root);
        assertEq(_field(word, 0, 1), 1, "executing: root offset 0");
        // Trips once anything writes a field packed beside the lone bool.
        assertEq(_field(word, 1, 31), 0, "root must have 31 free trailing bytes");

        assertEq(_load(root + 1), DURATION, "timelockDurationSeconds: root + 1");

        assertEq(_load(root + 2), 0, "timelockedCalls mapping root must be root + 2");
        assertEq(
            _load(uint256(keccak256(abi.encode(queuedCallHash, root + 2)))),
            queuedAllowedAfter,
            "timelockedCalls entry: derived from root + 2"
        );
    }

    /// @dev Swapping `pausers` and `unpausers` would trade the halt and resume
    ///      roles on the next upgrade, silently inverting the pause valve.
    function testPauseNamespaceFieldLayout() public view {
        uint256 root = uint256(_erc7201("utils.PausableWithRoles.State"));

        uint256 word = _load(root);
        assertEq(_field(word, 0, 1), 1, "paused: root offset 0");
        assertEq(_field(word, 1, 31), 0, "root must have 31 free trailing bytes");

        // Each AddressSet is two slots: the values array then its position mapping,
        // so unpausers lands at root + 3 rather than root + 2. Set sizes differ so a
        // swap of the two fails on length alone.
        assertEq(_load(root + 1), 2, "pausers values array length: root + 1");
        uint256 pausersValues = uint256(keccak256(abi.encode(root + 1)));
        assertEq(_load(pausersValues), uint256(uint160(address(this))), "pausers[0]: derived from root + 1");
        assertEq(_load(pausersValues + 1), uint256(uint160(PAUSER_B)), "pausers[1]: derived from root + 1");
        assertEq(_load(root + 2), 0, "pausers position mapping must be root + 2");
        assertEq(
            _load(uint256(keccak256(abi.encode(bytes32(uint256(uint160(PAUSER_B))), root + 2)))),
            2,
            "pausers position of PAUSER_B: derived from root + 2"
        );

        assertEq(_load(root + 3), 1, "unpausers values array length: root + 3");
        assertEq(
            _load(uint256(keccak256(abi.encode(root + 3)))),
            uint256(uint160(UNPAUSER_C)),
            "unpausers[0]: derived from root + 3"
        );
        assertEq(_load(root + 4), 0, "unpausers position mapping must be root + 4");
        assertEq(
            _load(uint256(keccak256(abi.encode(bytes32(uint256(uint160(UNPAUSER_C))), root + 4)))),
            1,
            "unpausers position of UNPAUSER_C: derived from root + 4"
        );
    }

    /// @dev ERC-7201: keccak256(abi.encode(uint256(keccak256(id)) - 1)) & ~0xff.
    function _erc7201(string memory _id) internal pure returns (bytes32) {
        return keccak256(abi.encode(uint256(keccak256(bytes(_id))) - 1)) & ~bytes32(uint256(0xff));
    }

    /// @dev ERC-1967: keccak256(id) - 1 (no low-byte masking).
    function _erc1967(string memory _id) internal pure returns (bytes32) {
        return bytes32(uint256(keccak256(bytes(_id))) - 1);
    }

    /// @dev Writes a distinct value into every field of both namespaces, through the
    ///      production setters wherever one exists.
    function _fillBothNamespaces() private {
        address[] memory pausers = new address[](2);
        pausers[0] = address(this);
        pausers[1] = PAUSER_B;
        ns.addPausers(pausers);

        address[] memory unpausers = new address[](1);
        unpausers[0] = UNPAUSER_C;
        ns.addUnpausers(unpausers);

        ns.pause();

        // Immediate while the duration is still zero; every owner call after this queues.
        ns.setTimelockDuration(DURATION);

        address[] memory queued = new address[](1);
        queued[0] = PAUSER_D;
        ns.addPausers(queued);
        queuedCallHash = keccak256(abi.encodeCall(IIPausableWithRoles.addPausers, (queued)));
        queuedAllowedAfter = block.timestamp + DURATION;

        ns.setExecuting(true);
    }

    function _load(uint256 _slot) private view returns (uint256) {
        return uint256(vm.load(address(ns), bytes32(_slot)));
    }

    /// @dev Extracts `_bytes` bytes at byte `_offset` of a packed slot.
    function _field(uint256 _word, uint256 _offset, uint256 _bytes) private pure returns (uint256) {
        return (_word >> (_offset * 8)) & ((1 << (_bytes * 8)) - 1);
    }
}
