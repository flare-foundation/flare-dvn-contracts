// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {OwnableWithTimelock} from "contracts/utils/OwnableWithTimelock.sol";

/**
 * @title OwnableWithTimelockHarness
 * @notice Test-only concrete subclass that surfaces the slot the `getState()`
 *         accessor actually resolves to (not merely the `STATE_POSITION`
 *         constant), so the namespace test verifies the assembly accessor, not
 *         just the derivation. The slot is assembly-backed, so it is invisible
 *         to `forge inspect storage-layout`.
 */
contract OwnableWithTimelockHarness is OwnableWithTimelock {
    function stateSlot() external pure returns (bytes32 slot) {
        State storage state = getState();
        // solhint-disable-next-line no-inline-assembly
        assembly {
            slot := state.slot
        }
    }
}
