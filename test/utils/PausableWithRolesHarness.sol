// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {PausableWithRoles} from "contracts/utils/implementation/PausableWithRoles.sol";

/**
 * @title PausableWithRolesHarness
 * @notice Test-only concrete subclass that surfaces the slots the storage
 *         accessors actually resolve to for both project-owned ERC-7201
 *         namespaces (the inherited timelock and the pause state), so the
 *         namespace test verifies the assembly accessors, not just the derived
 *         constants. Both are invisible to `forge inspect storage-layout`.
 */
contract PausableWithRolesHarness is PausableWithRoles {
    function timelockStateSlot() external pure returns (bytes32 slot) {
        State storage state = getState();
        // solhint-disable-next-line no-inline-assembly
        assembly {
            slot := state.slot
        }
    }

    function pauseStateSlot() external pure returns (bytes32 slot) {
        PauseState storage state = _pauseState();
        // solhint-disable-next-line no-inline-assembly
        assembly {
            slot := state.slot
        }
    }
}
