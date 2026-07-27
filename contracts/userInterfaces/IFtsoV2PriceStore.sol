// SPDX-License-Identifier: MIT
pragma solidity >=0.8.4 <0.9;

import {IFtsoFeedPublisher} from "flare-periphery/src/flare/IFtsoFeedPublisher.sol";

/**
 * @title IFtsoV2PriceStore
 * @notice Single-feed proof-backed FTSO store for chains without FTSO.
 * Anyone may publish a newer finished anchor round proven against the
 * configured Relay, paying its fee; publishers add no trust (trust follows
 * the configured Relay: Flare consensus on Flare chains; a mirror elsewhere
 * adds liveness, initialization and proxy-admin trust). `getFeedByIdInWei`
 * matches FtsoV2's selector and return shape — declared `view` here where the
 * real one is `payable`, which is why consumers read it through a
 * STATICCALL-compatible projection — so one consumer source address works
 * against the real FtsoV2
 * on Flare chains or this store elsewhere; it returns the 1e18 value and
 * the canonical round-end timestamp — anchor-feed semantics, so consumers
 * must size their staleness tolerance to the publish cadence.
 */
interface IFtsoV2PriceStore {

    /**
     * @notice Initial store parameters (`feedId` and `minTurnoutBIPS` have
     *         setters afterwards). The round schedule is not part of the
     *         config: it is read from the `Relay`'s `stateData()` at
     *         initialization, since it mints the timestamps consumers'
     *         staleness bounds trust.
     * @param relay The `Relay` (mirror) holding the FTSO Merkle roots on this
     *        chain.
     * @param feedId The single accepted FTSO feed id (e.g. FLR/USD).
     * @param minTurnoutBIPS Minimum accepted feed turnout in basis points;
     *        nonzero, at most 10000.
     */
    // Initialization calldata only, never stored; field order follows the
    // storage variables it initializes rather than struct packing.
    // solhint-disable-next-line gas-struct-packing
    struct StoreConfig {
        address relay;
        bytes21 feedId;
        uint16 minTurnoutBIPS;
    }

    /**
     * @notice The stored, proof-verified price; one storage slot.
     * @param value The price, normalized to 1e18.
     * @param votingRoundId The accepted round — a strictly increasing
     *        watermark.
     * @param roundEndTs The canonical end timestamp of that round; consumer
     *        freshness is measured from it.
     */
    struct StorePrice {
        uint128 value;
        uint32 votingRoundId;
        uint64 roundEndTs;
    }

    /**
     * @notice Emitted when the minimum accepted feed turnout is set.
     * @param minTurnoutBIPS The new minimum in basis points.
     */
    event MinTurnoutBIPSSet(
        uint16 minTurnoutBIPS
    );

    /**
     * @notice Emitted when the accepted feed id is changed (feed rename).
     * @param feedId The new feed id.
     */
    event FeedIdSet(
        bytes21 feedId
    );

    /**
     * @notice Emitted when a proof-verified price is published.
     * @param votingRoundId The accepted voting round.
     * @param value The raw signed feed value.
     * @param decimals The raw feed decimals.
     * @param turnoutBIPS The feed turnout in basis points.
     * @param normalizedValue The stored price, normalized to 1e18.
     * @param roundEndTs The canonical round end timestamp stored with it.
     */
    event PricePublished(
        uint32 indexed votingRoundId,
        int32 value,
        int8 decimals,
        uint16 turnoutBIPS,
        uint128 normalizedValue,
        uint64 roundEndTs
    );

    /**
     * @notice Reverts on invalid configuration, at initialization (zero relay
     *         or feed id, degenerate Relay round schedule, out-of-range
     *         turnout minimum) or from the setters (zero feed id,
     *         out-of-range turnout minimum).
     */
    error InvalidStoreConfig();

    /**
     * @notice Reverts when publishing or reading a feed other than the
     *         configured one.
     * @param feedId The rejected feed id.
     */
    error WrongFeedId(
        bytes21 feedId
    );

    /**
     * @notice Reverts when publishing a round not strictly newer than the
     *         stored watermark (including replays of the stored round).
     *         Round zero can therefore never be the first publication — the
     *         empty watermark is also zero; irrelevant for realistic
     *         deployments, which start long after round zero.
     * @param storedVotingRoundId The current watermark.
     */
    error RoundNotNewer(
        uint32 storedVotingRoundId
    );

    /**
     * @notice Reverts when publishing a round that has not ended yet.
     */
    error RoundNotFinished();

    /**
     * @notice Reverts when publishing a feed below the minimum turnout.
     * @param turnoutBIPS The rejected turnout.
     */
    error LowTurnout(
        uint16 turnoutBIPS
    );

    /**
     * @notice Reverts when a feed value is not positive, or its normalized
     *         1e18 value is zero or does not fit `uint128`.
     */
    error InvalidFeedValue();

    /**
     * @notice Reverts when `msg.value` does not cover the Relay protocol fee.
     * @param required The Relay fee in wei.
     * @param provided The value supplied by the caller.
     */
    error InsufficientRelayFee(
        uint256 required,
        uint256 provided
    );

    /**
     * @notice Reverts when the Relay returns false for the feed proof. The
     *         canonical Relay instead reverts internally on an invalid Merkle
     *         proof, so that revert bubbles rather than surfacing as this error.
     */
    error InvalidProof();

    /**
     * @notice Reverts when reading the store before any price was published.
     */
    error PriceNotPublished();

    /**
     * @notice Publishes the configured FTSO anchor feed for a finished voting
     *         round. Permissionless: the value is authenticated by its Merkle
     *         proof against the configured `Relay`, and only a round strictly
     *         newer than the stored watermark is accepted.
     * @param _proof The FTSO feed with its Merkle proof.
     * @dev Payable: `msg.value` must cover the Relay protocol fee for the
     *      FTSO protocol id. The entire value is forwarded and the Relay
     *      does not refund overpayment, so attach exactly the fee.
     */
    function publishPrices(
        IFtsoFeedPublisher.FeedWithProof calldata _proof
    )
        external payable;

    /**
     * @notice Returns the proof-verified price, 1e18-scaled, and the
     *         canonical round-end timestamp; rejects wrong feed ids and
     *         reads before the first publish.
     * @param _feedId The feed id.
     * @return _value The feed value, 1e18-scaled.
     * @return _timestamp The canonical round-end timestamp.
     * @dev Intentionally projects production FtsoV2's payable signature as
     *      `view`, issuing a STATICCALL: sound for zero-fee core feeds,
     *      fails closed if a fee or state write is due. This allows one read
     *      path for FtsoV2 and this store.
     */
    function getFeedByIdInWei(
        bytes21 _feedId
    )
        external view
        returns (
            uint256 _value,
            uint64 _timestamp
        );

    /**
     * @notice The `Relay` the store verifies feed proofs against.
     */
    function relay() external view returns (address);

    /**
     * @notice The single FTSO feed id the store accepts.
     */
    function feedId() external view returns (bytes21);

    /**
     * @notice Unix timestamp of voting round 0, read from the `Relay` at
     *         initialization.
     */
    function firstVotingRoundStartTs() external view returns (uint32);

    /**
     * @notice Voting round duration in seconds, read from the `Relay` at
     *         initialization.
     */
    function votingEpochDurationSeconds() external view returns (uint8);

    /**
     * @notice Minimum accepted feed turnout in basis points.
     */
    function minTurnoutBIPS() external view returns (uint16);

    /**
     * @notice The stored, proof-verified price.
     */
    function storePrice()
        external view
        returns (
            uint128 value,
            uint32 votingRoundId,
            uint64 roundEndTs
        );
}
