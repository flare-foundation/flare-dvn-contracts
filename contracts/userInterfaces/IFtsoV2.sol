// SPDX-License-Identifier: MIT
pragma solidity >=0.8.4 <0.9;

/**
 * @title IFtsoV2
 * @notice Minimal view projection of the production `FtsoV2Interface`
 *         (`getFeedByIdInWei`), which Flare declares `payable` because
 *         premium feeds may charge a fee via the FeeCalculator. A `view`
 *         caller cannot reference a payable declaration, so this interface
 *         re-declares the identical signature (same selector) as `view`.
 * @dev Runtime-sound for zero-fee core (fast-update) feeds: the production
 *      execution path (`FtsoV2.getFeedByIdInWei` ->
 *      `FastUpdater.fetchCurrentFeeds`) performs no state writes when
 *      `msg.value == 0` and no fee is due — the only state-affecting operation
 *      is the fee transfer, which is guarded by `msg.value > 0` and
 *      unreachable under staticcall (verified against
 *      flare-smart-contracts-v2). If a positive fee ever becomes due on a used
 *      feed (i.e. the feed is charged and FtsoV2 itself is not fee-exempt via
 *      `FastUpdater.freeFetchAddresses`), the staticcall reverts and quotes
 *      fail safe: `getFee`/`assignJob` (new sends through the DVN) revert on
 *      FTSO-priced pathways, while the receive side (`verifyPacket`, delivery)
 *      is unaffected. The zero-fee guarantee covers core fast-update feeds
 *      only; a custom-feed implementation may write state and thus revert in
 *      static context even at zero fee.
 * @dev This is an availability dependency on the current, upgradeable FtsoV2
 *      runtime, not a permanent ABI guarantee: the ContractRegistry target,
 *      the FtsoV2 implementation, and per-feed fees are all governance
 *      changeable. Operator recovery from a fee/behaviour change is to switch
 *      the affected token to updater-pushed pricing — `setSrcNativeFeedId(0)`
 *      for the source native, or a destination `DstConfig` with a zero
 *      `dstNativeFeedId` — which only helps if a fresh pushed price for that
 *      token is already being maintained. (Note: Flare's own
 *      `FastUpdater.freeFetchAddresses` fee exemption is keyed on the caller
 *      it sees, which is the FtsoV2 contract, not this fee lib, so it is not
 *      an exemption this project can arrange for itself.)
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
