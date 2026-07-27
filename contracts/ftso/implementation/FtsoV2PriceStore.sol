// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {IFtsoFeedPublisher} from "flare-periphery/src/flare/IFtsoFeedPublisher.sol";
import {IRelay} from "flare-periphery/src/flare/IRelay.sol";
import {UUPSUpgradeable} from "@openzeppelin/contracts/proxy/utils/UUPSUpgradeable.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {OwnableWithTimelock} from "../../utils/implementation/OwnableWithTimelock.sol";
import {IFtsoV2PriceStore} from "../../userInterfaces/IFtsoV2PriceStore.sol";
import {IIFtsoV2PriceStore} from "../interface/IIFtsoV2PriceStore.sol";

/**
 * @title FtsoV2PriceStore
 * @notice Single-feed proof-backed FTSO store for chains without FTSO.
 *         Anyone may publish a finished, strictly-newer anchor round proven
 *         against the configured Relay — for the Relay protocol fee; trust
 *         follows that Relay (Flare consensus on Flare chains, plus the
 *         mirror's own governance elsewhere). Reads return the 1e18 value
 *         and the canonical round-end timestamp.
 * @dev UUPS proxy with a stable consumer/publisher address. Store-specific
 *      owner surface: turnout changes, rename-only feed-id changes, and
 *      timelocked upgrades. A relay change is an upgrade — the mirror is
 *      expected to be proxied.
 */
contract FtsoV2PriceStore is IIFtsoV2PriceStore, OwnableWithTimelock, ReentrancyGuardTransient, UUPSUpgradeable {
    uint256 public constant BPS_DENOMINATOR = 10000;

    // FTSO anchor-feed protocol id on the Relay — a Flare Systems Protocol
    // constant (FDC is 200), identical on every Flare network and mirror.
    uint8 public constant FTSO_PROTOCOL_ID = 100;

    // Sequential proxy storage (initialized, not immutable). Append-only:
    // never reorder/remove; add new state only at the end. Ownership,
    // initialization, and timelock use ERC-7201 namespaces; the reentrancy
    // guard uses transient storage; the implementation pointer uses ERC-1967.

    address public relay;
    // The schedule fields mirror the widths `IRelay.stateData()` supplies, so
    // these four pack into a single slot read once per publish.
    bytes21 public feedId;
    uint32 public firstVotingRoundStartTs;
    uint8 public votingEpochDurationSeconds;
    uint16 public minTurnoutBIPS;

    // The stored proof-verified price; `votingRoundId` is a strictly
    // increasing watermark.
    StorePrice public storePrice;

    /// @dev Disables initializers so the logic contract cannot be taken over.
    ///      The upgrade validator flags any constructor, hence the waiver;
    ///      `testImplementationCannotBeInitialized` proves the lock holds.
    /// @custom:oz-upgrades-unsafe-allow constructor
    constructor() {
        _disableInitializers();
    }

    /// @inheritdoc IIFtsoV2PriceStore
    function initialize(
        address _initialOwner,
        StoreConfig calldata _config
    )
        external
        initializer
    {
        require(
            _config.relay != address(0) &&
            _config.feedId != bytes21(0) &&
            _config.minTurnoutBIPS >= 1 && _config.minTurnoutBIPS <= BPS_DENOMINATOR,
            InvalidStoreConfig()
        );
        // The round schedule is read from the Relay, not supplied at deploy
        (, uint32 roundZeroStartTs, uint8 roundDurationSeconds, , , , , , , , ) =
            IRelay(_config.relay).stateData();
        require(
            roundDurationSeconds > 1 &&
            uint256(roundZeroStartTs) + roundDurationSeconds <= block.timestamp,
            InvalidStoreConfig()
        );
        __Ownable_init(_initialOwner);
        relay = _config.relay;
        feedId = _config.feedId;
        firstVotingRoundStartTs = roundZeroStartTs;
        votingEpochDurationSeconds = roundDurationSeconds;
        minTurnoutBIPS = _config.minTurnoutBIPS;
    }

    /// @inheritdoc IFtsoV2PriceStore
    /// @dev `nonReentrant` prevents a callback during `relay.verify` from
    ///      reentering `publishPrices` before the post-call watermark update.
    function publishPrices(
        IFtsoFeedPublisher.FeedWithProof calldata _proof
    )
        external payable
        nonReentrant
    {
        IFtsoFeedPublisher.Feed calldata feed = _proof.body;
        require(feed.id == feedId, WrongFeedId(feed.id));
        require(feed.votingRoundId > storePrice.votingRoundId, RoundNotNewer(storePrice.votingRoundId));
        uint64 roundEndTs =
            firstVotingRoundStartTs + (uint64(feed.votingRoundId) + 1) * votingEpochDurationSeconds;
        require(roundEndTs <= block.timestamp, RoundNotFinished());
        require(feed.turnoutBIPS >= minTurnoutBIPS, LowTurnout(feed.turnoutBIPS));
        require(feed.value > 0, InvalidFeedValue());
        // getFeedByIdInWei serves values 1e18-scaled ("in wei"), so the raw
        // feed is normalized once here rather than on every read.
        uint256 normalized = _normalize(feed.value, feed.decimals);

        // The whole msg.value is forwarded and the Relay keeps any excess
        // (no refund) — overpaying is the caller's own loss.
        uint256 relayFee = IRelay(relay).protocolFeeInWei(FTSO_PROTOCOL_ID);
        require(msg.value >= relayFee, InsufficientRelayFee(relayFee, msg.value));
        // The canonical Relay reverts internally on an invalid Merkle proof;
        // InvalidProof() only fires if a Relay returns false without
        // reverting. A bad proof reverts this call either way.
        bytes32 leaf = keccak256(abi.encode(feed));
        require(
            IRelay(relay).verify{value: msg.value}(FTSO_PROTOCOL_ID, feed.votingRoundId, leaf, _proof.merkleProof),
            InvalidProof()
        );

        storePrice = StorePrice(uint128(normalized), feed.votingRoundId, roundEndTs);
        emit PricePublished(
            feed.votingRoundId,
            feed.value,
            feed.decimals,
            feed.turnoutBIPS,
            uint128(normalized),
            roundEndTs
        );
    }

    /// @inheritdoc IIFtsoV2PriceStore
    function setMinTurnoutBIPS(
        uint16 _minTurnoutBIPS
    )
        external
        onlyOwner
    {
        require(_minTurnoutBIPS >= 1 && _minTurnoutBIPS <= BPS_DENOMINATOR, InvalidStoreConfig());
        minTurnoutBIPS = _minTurnoutBIPS;
        emit MinTurnoutBIPSSet(_minTurnoutBIPS);
    }

    /// @inheritdoc IIFtsoV2PriceStore
    function setFeedId(
        bytes21 _feedId
    )
        external
        onlyOwner
    {
        require(_feedId != bytes21(0), InvalidStoreConfig());
        feedId = _feedId;
        emit FeedIdSet(_feedId);
    }

    /// @inheritdoc IFtsoV2PriceStore
    function getFeedByIdInWei(
        bytes21 _feedId
    )
        external view
        returns (
            uint256 _value,
            uint64 _timestamp
        )
    {
        require(_feedId == feedId, WrongFeedId(_feedId));
        StorePrice memory price = storePrice;
        require(price.value != 0, PriceNotPublished());
        return (price.value, price.roundEndTs);
    }

    /**
     * @notice Upgrades the UUPS implementation through the owner-timelock
     *         path: with a nonzero duration the exact call is queued for
     *         permissionless execution after its ETA; with zero it executes
     *         immediately.
     * @param _newImplementation The new implementation address.
     * @param _data Optional post-upgrade initialization calldata.
     */
    function upgradeToAndCall(
        address _newImplementation,
        bytes memory _data
    )
        public payable
        override
        onlyOwnerWithTimelock
    {
        super.upgradeToAndCall(_newImplementation, _data);
    }

    /**
     * @notice Disabled to prevent permanently frozen administration; rotate
     *         governance through two-step ownership transfer.
     */
    function renounceOwnership()
        public
        pure
        override
    {
        revert RenounceDisabled();
    }

    /// @dev Empty: authorization is `onlyOwnerWithTimelock` on the
    ///      `upgradeToAndCall` wrapper above.
    function _authorizeUpgrade(
        address
    )
        internal
        override
    {}

    /// @dev Normalizes a positive value from `_decimals` decimals to 1e18;
    ///      rejects zero results and values beyond `uint128`.
    function _normalize(
        int32 _value,
        int8 _decimals
    )
        internal pure
        returns (uint256 _normalized)
    {
        uint256 value = uint256(int256(_value));
        int256 exponent = 18 - int256(_decimals);
        if (exponent >= 0) {
            // 10**59 * max int32 still fits uint256; larger exponents are
            // invalid feed data and would overflow uint128 anyway.
            require(exponent <= 59, InvalidFeedValue());
            _normalized = value * 10 ** uint256(exponent);
        } else {
            // A positive int32 (< 10^10) normalizes to zero for any divisor
            // exponent of 10+; reject before 10**(-exponent) can overflow.
            require(exponent > -10, InvalidFeedValue());
            _normalized = value / 10 ** uint256(-exponent);
        }
        require(_normalized != 0 && _normalized <= type(uint128).max, InvalidFeedValue());
    }
}
