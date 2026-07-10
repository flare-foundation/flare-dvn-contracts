// SPDX-License-Identifier: MIT
pragma solidity >=0.8.4 <0.9;

/**
 * @title IFtsoV2
 * @notice Minimal view projection of the production `FtsoV2Interface`
 *         (`getFeedByIdInWei`), which Flare declares `payable` because
 *         premium feeds may charge a fee via the FeeCalculator. A `view`
 *         caller cannot reference a payable declaration, so this interface
 *         re-declares the identical signature (same selector) as `view`.
 * @dev Runtime-sound for zero-fee (core) feeds: the production execution path
 *      (`FtsoV2.getFeedByIdInWei` -> `FastUpdater.fetchCurrentFeeds`) performs
 *      no state writes when `msg.value == 0` and the feed's fee is zero — the
 *      only state-affecting operation is the fee transfer, which is guarded
 *      by `msg.value > 0` and unreachable under staticcall (verified against
 *      flare-smart-contracts-v2). If a fee is ever set on a used feed, the
 *      staticcall reverts and quotes fail safe: `getFee`/`assignJob` (new
 *      sends through the DVN) revert on FTSO-priced pathways, while the
 *      receive side (`verifyPacket`, delivery) is unaffected. Recovery is one
 *      owner transaction — switch to updater-pushed pricing or swap the fee
 *      lib via `setFeeLib` — or Flare governance allowlisting this contract
 *      in the FastUpdater's `freeFetchAddresses` (fee-exempt callers).
 */
interface IFtsoV2 {

    /**
     * @notice Returns value in wei and timestamp of a feed.
     * @param _feedId The id of the feed.
     * @return _value The value for the requested feed in wei (i.e. with 18
     *         decimal places).
     * @return _timestamp The timestamp of the last update.
     */
    function getFeedByIdInWei(
        bytes21 _feedId
    )
        external view
        returns (
            uint256 _value,
            uint64 _timestamp
        );
}
