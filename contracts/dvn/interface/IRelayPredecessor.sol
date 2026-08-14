// SPDX-License-Identifier: MIT
pragma solidity >=0.8.4 <0.9;

/**
 * @title IRelayPredecessor
 * @notice Supplemental interface for the Relay predecessor getter that is
 *         not yet present in the pinned `flare-periphery` `IRelay` interface.
 *         A foreign contract's ABI, so a single `I`: the `II` prefix marks
 *         this repo's own governance-facing interfaces.
 */
interface IRelayPredecessor {

    /**
     * @notice The predecessor `Relay` serving voting rounds below this one's
     *         cutover boundary, or zero when every round is served locally.
     *         Older Relay versions lack this getter entirely and answer with
     *         a revert.
     */
    function oldRelay()
        external view
        returns (address);
}
