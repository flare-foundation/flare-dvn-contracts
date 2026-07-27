// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {Test} from "forge-std/Test.sol";

import {FtsoV2PriceStore} from "../contracts/ftso/implementation/FtsoV2PriceStore.sol";
import {FtsoV2PriceStoreProxy} from "../contracts/ftso/implementation/FtsoV2PriceStoreProxy.sol";
import {IFtsoV2PriceStore} from "../contracts/userInterfaces/IFtsoV2PriceStore.sol";
import {IOwnableWithTimelock} from "../contracts/userInterfaces/IOwnableWithTimelock.sol";
import {IFtsoFeedPublisher} from "flare-periphery/src/flare/IFtsoFeedPublisher.sol";
import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {FtsoV2PriceStoreHarness} from "./utils/FtsoV2PriceStoreHarness.sol";
import {FtsoV2PriceStoreUpgradeMock} from "./utils/FtsoV2PriceStoreUpgradeMock.sol";
import {MockRelay} from "./utils/MockRelay.sol";

contract FtsoV2PriceStoreTest is Test {
    // Round schedule: round 0 starts at 100_000, 90s rounds, so at the warped
    // now (1_000_000) the current round is 10_000.
    uint64 private constant ROUND_ZERO_TS = 100_000;
    uint64 private constant ROUND_DURATION = 90;
    uint32 private constant FINISHED_ROUND = 9_998;
    uint8 private constant FTSO_PROTOCOL_ID = 100;
    uint16 private constant MIN_TURNOUT_BIPS = 100;

    // The published feed: 15000 at 6 decimals normalizes to 0.015e18.
    int32 private constant FEED_VALUE = 15_000;
    int8 private constant FEED_DECIMALS = 6;
    uint16 private constant FEED_TURNOUT = 5_000;
    uint128 private constant NORMALIZED_VALUE = 0.015e18;

    bytes21 private constant FEED_ID = bytes21(bytes22(0x01464c522f5553440000000000000000000000000000));

    FtsoV2PriceStore private store;
    MockRelay private relay;

    function setUp() public {
        // Start at a realistic timestamp so round arithmetic behaves.
        vm.warp(1_000_000);
        relay = new MockRelay();
        relay.setSchedule(uint32(ROUND_ZERO_TS), uint8(ROUND_DURATION));
        store = _deploy(_storeConfig());
    }

    // ── Initialization ────────────────────────────────────────────────────────

    function testInitializeStoresConfig() public view {
        assertEq(store.relay(), address(relay));
        assertEq(store.FTSO_PROTOCOL_ID(), FTSO_PROTOCOL_ID);
        assertEq(store.feedId(), FEED_ID);
        assertEq(store.firstVotingRoundStartTs(), ROUND_ZERO_TS);
        assertEq(store.votingEpochDurationSeconds(), ROUND_DURATION);
        assertEq(store.minTurnoutBIPS(), MIN_TURNOUT_BIPS);
        assertEq(store.owner(), address(this));
    }

    function testInitializeRevertBadConfig() public {
        address impl = address(new FtsoV2PriceStore());

        IFtsoV2PriceStore.StoreConfig memory config = _storeConfig();
        config.relay = address(0);
        vm.expectRevert(IFtsoV2PriceStore.InvalidStoreConfig.selector);
        new FtsoV2PriceStoreProxy(impl, address(this), config);

        config = _storeConfig();
        config.feedId = bytes21(0);
        vm.expectRevert(IFtsoV2PriceStore.InvalidStoreConfig.selector);
        new FtsoV2PriceStoreProxy(impl, address(this), config);

        config = _storeConfig();
        config.minTurnoutBIPS = 0;
        vm.expectRevert(IFtsoV2PriceStore.InvalidStoreConfig.selector);
        new FtsoV2PriceStoreProxy(impl, address(this), config);

        config = _storeConfig();
        config.minTurnoutBIPS = 10_001;
        vm.expectRevert(IFtsoV2PriceStore.InvalidStoreConfig.selector);
        new FtsoV2PriceStoreProxy(impl, address(this), config);
    }

    function testInitializeRevertBadRelaySchedule() public {
        // The schedule comes from the Relay's stateData, so a degenerate or
        // future Relay schedule must reject initialization.
        address impl = address(new FtsoV2PriceStore());

        relay.setSchedule(uint32(ROUND_ZERO_TS), 1);
        vm.expectRevert(IFtsoV2PriceStore.InvalidStoreConfig.selector);
        new FtsoV2PriceStoreProxy(impl, address(this), _storeConfig());

        // Round 0 must already have ended.
        relay.setSchedule(uint32(block.timestamp), uint8(ROUND_DURATION));
        vm.expectRevert(IFtsoV2PriceStore.InvalidStoreConfig.selector);
        new FtsoV2PriceStoreProxy(impl, address(this), _storeConfig());
    }

    function testImplementationCannotBeInitialized() public {
        FtsoV2PriceStore impl = new FtsoV2PriceStore();
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        impl.initialize(address(this), _storeConfig());
    }

    function testInitializeRevertTwice() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        store.initialize(address(this), _storeConfig());
    }

    // ── Turnout threshold ─────────────────────────────────────────────────────

    function testSetMinTurnoutBIPSStoresAndEmits() public {
        vm.expectEmit(true, true, true, true);
        emit IFtsoV2PriceStore.MinTurnoutBIPSSet(FEED_TURNOUT + 1);
        store.setMinTurnoutBIPS(FEED_TURNOUT + 1);
        assertEq(store.minTurnoutBIPS(), FEED_TURNOUT + 1);

        // The raised threshold binds immediately: the default feed's turnout
        // is now insufficient.
        vm.expectRevert(
            abi.encodeWithSelector(IFtsoV2PriceStore.LowTurnout.selector, FEED_TURNOUT)
        );
        store.publishPrices(_feedProof(FINISHED_ROUND));
    }

    function testSetMinTurnoutBIPSRevertOutOfRange() public {
        vm.expectRevert(IFtsoV2PriceStore.InvalidStoreConfig.selector);
        store.setMinTurnoutBIPS(0);
        vm.expectRevert(IFtsoV2PriceStore.InvalidStoreConfig.selector);
        store.setMinTurnoutBIPS(10_001);
    }

    function testSetMinTurnoutBIPSRevertNonOwner() public {
        vm.prank(address(0xBEEF));
        vm.expectRevert(
            abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(0xBEEF))
        );
        store.setMinTurnoutBIPS(200);
    }

    // ── Feed rename ───────────────────────────────────────────────────────────

    function testSetFeedIdKeepsPriceAndWatermark() public {
        store.publishPrices(_feedProof(FINISHED_ROUND));
        bytes21 renamed = bytes21(bytes22(0x01464c52322f55534400000000000000000000000000));

        vm.expectEmit(true, true, true, true);
        emit IFtsoV2PriceStore.FeedIdSet(renamed);
        store.setFeedId(renamed);
        assertEq(store.feedId(), renamed);

        // A rename is the same underlying feed: the stored price stays valid
        // and is served under the new id without a republish.
        (uint256 value, uint64 timestamp) = store.getFeedByIdInWei(renamed);
        assertEq(value, NORMALIZED_VALUE, "stored price lost on rename");
        assertEq(timestamp, _roundEndTs(FINISHED_ROUND), "stored timestamp lost on rename");
        // The old id is no longer accepted.
        vm.expectRevert(
            abi.encodeWithSelector(IFtsoV2PriceStore.WrongFeedId.selector, FEED_ID)
        );
        store.getFeedByIdInWei(FEED_ID);

        // The watermark survives the rename: the already-published round
        // cannot be replayed under the new id, but a newer round can.
        IFtsoFeedPublisher.FeedWithProof memory proof = _feedProof(FINISHED_ROUND);
        proof.body.id = renamed;
        vm.expectRevert(
            abi.encodeWithSelector(IFtsoV2PriceStore.RoundNotNewer.selector, FINISHED_ROUND)
        );
        store.publishPrices(proof);

        proof = _feedProof(FINISHED_ROUND + 1);
        proof.body.id = renamed;
        store.publishPrices(proof);
        (value, ) = store.getFeedByIdInWei(renamed);
        assertEq(value, NORMALIZED_VALUE, "renamed feed not served after republish");
    }

    function testSetFeedIdRevertZero() public {
        vm.expectRevert(IFtsoV2PriceStore.InvalidStoreConfig.selector);
        store.setFeedId(bytes21(0));
    }

    function testSetFeedIdRevertNonOwner() public {
        vm.prank(address(0xBEEF));
        vm.expectRevert(
            abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(0xBEEF))
        );
        store.setFeedId(FEED_ID);
    }

    // ── Publishing ────────────────────────────────────────────────────────────

    function testPublishStoresAndEmits() public {
        vm.expectEmit(true, true, true, true);
        emit IFtsoV2PriceStore.PricePublished(
            FINISHED_ROUND,
            FEED_VALUE,
            FEED_DECIMALS,
            FEED_TURNOUT,
            NORMALIZED_VALUE,
            _roundEndTs(FINISHED_ROUND)
        );
        store.publishPrices(_feedProof(FINISHED_ROUND));

        (uint128 value, uint32 round, uint64 endTs) = store.storePrice();
        assertEq(value, NORMALIZED_VALUE, "normalized value wrong");
        assertEq(round, FINISHED_ROUND, "watermark wrong");
        assertEq(endTs, _roundEndTs(FINISHED_ROUND), "round end wrong");

        // The exact tuple forwarded to the Relay: FTSO protocol id, round,
        // the leaf over the feed body, and the untouched Merkle proof.
        IFtsoFeedPublisher.FeedWithProof memory proof = _feedProof(FINISHED_ROUND);
        assertEq(relay.lastProtocolId(), 100, "wrong Relay protocol id");
        assertEq(relay.lastVotingRound(), FINISHED_ROUND, "wrong round forwarded");
        assertEq(relay.lastLeaf(), keccak256(abi.encode(proof.body)), "wrong leaf hashed");
        assertEq(relay.lastProofHash(), keccak256(abi.encode(proof.merkleProof)), "Merkle proof not forwarded");
    }

    function testPublishPermissionlessCaller() public {
        // publishPrices is permissionless: the publisher bot is never the
        // owner.
        relay.setFee(FTSO_PROTOCOL_ID, 0.05 ether);
        address stranger = address(0x517B);
        vm.deal(stranger, 1 ether);

        vm.prank(stranger);
        store.publishPrices{value: 0.05 ether}(_feedProof(FINISHED_ROUND));

        (uint128 value, , ) = store.storePrice();
        assertEq(value, NORMALIZED_VALUE, "stranger's publish not stored");
        assertEq(relay.lastValue(), 0.05 ether, "fee not forwarded");
    }

    function testPublishRevertExtremePositiveDecimals() public {
        // decimals 127 (divisor exponent -109) must revert InvalidFeedValue,
        // not panic in 10**109; 28 is the first always-zero exponent (-10).
        IFtsoFeedPublisher.FeedWithProof memory proof = _feedProof(FINISHED_ROUND);
        proof.body.decimals = 127;
        vm.expectRevert(IFtsoV2PriceStore.InvalidFeedValue.selector);
        store.publishPrices(proof);

        proof.body.decimals = 28;
        vm.expectRevert(IFtsoV2PriceStore.InvalidFeedValue.selector);
        store.publishPrices(proof);
    }

    function testPublishRevertExtremeNegativeDecimals() public {
        // Negative decimals raise the exponent: -60 gives 10**78, which
        // overflows uint256. The `exponent <= 59` guard is the only thing
        // turning that into InvalidFeedValue instead of an arithmetic panic —
        // exponents 60..77 are caught later by the uint128 cap instead, so this
        // is the one input that covers the guard itself.
        IFtsoFeedPublisher.FeedWithProof memory proof = _feedProof(FINISHED_ROUND);
        proof.body.decimals = -60;
        vm.expectRevert(IFtsoV2PriceStore.InvalidFeedValue.selector);
        store.publishPrices(proof);
    }

    function testPublishAtNegativeExponentBoundary() public {
        // Exponent -9 (decimals 27) is the deepest divisor that can leave a
        // nonzero result: max int32 / 1e9 == 2.
        IFtsoFeedPublisher.FeedWithProof memory proof = _feedProof(FINISHED_ROUND);
        proof.body.decimals = 27;
        proof.body.value = type(int32).max;

        store.publishPrices(proof);
        (uint128 value, , ) = store.storePrice();
        assertEq(value, uint128(uint256(int256(type(int32).max))) / 1e9);
    }

    function testPublishNegativeDecimals() public {
        // decimals -2 scales up by 1e20.
        IFtsoFeedPublisher.FeedWithProof memory proof = _feedProof(FINISHED_ROUND);
        proof.body.decimals = -2;

        store.publishPrices(proof);
        (uint128 value, , ) = store.storePrice();
        assertEq(value, uint256(uint32(uint256(int256(proof.body.value)))) * 1e20);
    }

    function testPublishTruncatingDivision() public {
        // decimals 20 divides by 100 and floors.
        IFtsoFeedPublisher.FeedWithProof memory proof = _feedProof(FINISHED_ROUND);
        proof.body.decimals = 20;
        proof.body.value = 15_099;

        store.publishPrices(proof);
        (uint128 value, , ) = store.storePrice();
        assertEq(value, 150);
    }

    function testPublishRevertBeyondUint128() public {
        // Max int32 at decimals -20 (exponent 38) exceeds uint128.
        IFtsoFeedPublisher.FeedWithProof memory proof = _feedProof(FINISHED_ROUND);
        proof.body.decimals = -20;
        proof.body.value = type(int32).max;

        vm.expectRevert(IFtsoV2PriceStore.InvalidFeedValue.selector);
        store.publishPrices(proof);
    }

    function testPublishRoundEndingExactlyNow() public {
        // Round 9_999 ends exactly at the warped now (1_000_000): accepted.
        store.publishPrices(_feedProof(9_999));
        (, uint32 round, uint64 endTs) = store.storePrice();
        assertEq(round, 9_999);
        assertEq(endTs, uint64(block.timestamp));

        // The next round ends in the future: rejected.
        vm.expectRevert(IFtsoV2PriceStore.RoundNotFinished.selector);
        store.publishPrices(_feedProof(10_000));
    }

    function testPublishAtExactTurnoutMinimum() public {
        IFtsoFeedPublisher.FeedWithProof memory proof = _feedProof(FINISHED_ROUND);
        proof.body.turnoutBIPS = MIN_TURNOUT_BIPS;
        store.publishPrices(proof);
        (uint128 value, , ) = store.storePrice();
        assertEq(value, NORMALIZED_VALUE);
    }

    function testPublishIsNonReentrant() public {
        // A Relay that reenters publishPrices during verify is cut off by the
        // transient reentrancy guard, so the watermark stays monotone no
        // matter what the external call does with control flow.
        relay.setReenter(
            address(store),
            abi.encodeCall(store.publishPrices, (_feedProof(FINISHED_ROUND + 1)))
        );
        vm.expectRevert(ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector);
        store.publishPrices(_feedProof(FINISHED_ROUND));
    }

    function testPublishRevertWrongFeedId() public {
        IFtsoFeedPublisher.FeedWithProof memory proof = _feedProof(FINISHED_ROUND);
        proof.body.id = bytes21(bytes22(0x014554482f5553440000000000000000000000000000));
        vm.expectRevert(
            abi.encodeWithSelector(IFtsoV2PriceStore.WrongFeedId.selector, proof.body.id)
        );
        store.publishPrices(proof);
    }

    function testPublishRevertRoundNotNewer() public {
        store.publishPrices(_feedProof(FINISHED_ROUND));

        vm.expectRevert(
            abi.encodeWithSelector(IFtsoV2PriceStore.RoundNotNewer.selector, FINISHED_ROUND)
        );
        store.publishPrices(_feedProof(FINISHED_ROUND));

        vm.expectRevert(
            abi.encodeWithSelector(IFtsoV2PriceStore.RoundNotNewer.selector, FINISHED_ROUND)
        );
        store.publishPrices(_feedProof(FINISHED_ROUND - 1));

        // Skipping rounds forward is allowed (sparse publishing).
        store.publishPrices(_feedProof(FINISHED_ROUND + 1));
    }

    function testPublishRevertRoundNotFinished() public {
        // Round 10_000 is the current round at the warped timestamp.
        vm.expectRevert(IFtsoV2PriceStore.RoundNotFinished.selector);
        store.publishPrices(_feedProof(10_000));
    }

    function testPublishRevertLowTurnout() public {
        IFtsoFeedPublisher.FeedWithProof memory proof = _feedProof(FINISHED_ROUND);
        proof.body.turnoutBIPS = MIN_TURNOUT_BIPS - 1;
        vm.expectRevert(
            abi.encodeWithSelector(IFtsoV2PriceStore.LowTurnout.selector, MIN_TURNOUT_BIPS - 1)
        );
        store.publishPrices(proof);
    }

    function testPublishRevertNonPositiveValue() public {
        IFtsoFeedPublisher.FeedWithProof memory proof = _feedProof(FINISHED_ROUND);
        proof.body.value = 0;
        vm.expectRevert(IFtsoV2PriceStore.InvalidFeedValue.selector);
        store.publishPrices(proof);

        proof.body.value = -1;
        vm.expectRevert(IFtsoV2PriceStore.InvalidFeedValue.selector);
        store.publishPrices(proof);
    }

    function testPublishRevertNormalizedOverflow() public {
        // 2e9 * 10^(18 - (-25)) = 2e52 exceeds uint128.
        IFtsoFeedPublisher.FeedWithProof memory proof = _feedProof(FINISHED_ROUND);
        proof.body.value = 2_000_000_000;
        proof.body.decimals = -25;
        vm.expectRevert(IFtsoV2PriceStore.InvalidFeedValue.selector);
        store.publishPrices(proof);
    }

    function testPublishRevertNormalizedZero() public {
        // 15000 / 10^(30 - 18) floors to zero.
        IFtsoFeedPublisher.FeedWithProof memory proof = _feedProof(FINISHED_ROUND);
        proof.body.decimals = 30;
        vm.expectRevert(IFtsoV2PriceStore.InvalidFeedValue.selector);
        store.publishPrices(proof);
    }

    function testPublishRequiresRelayFee() public {
        relay.setFee(FTSO_PROTOCOL_ID, 5);

        vm.expectRevert(
            abi.encodeWithSelector(IFtsoV2PriceStore.InsufficientRelayFee.selector, uint256(5), uint256(4))
        );
        store.publishPrices{value: 4}(_feedProof(FINISHED_ROUND));

        store.publishPrices{value: 5}(_feedProof(FINISHED_ROUND));
        (, uint32 round, ) = store.storePrice();
        assertEq(round, FINISHED_ROUND, "publish with exact fee failed");

        // Overpaying is allowed; the excess is the caller's own loss (the
        // Relay keeps the whole msg.value, no refund).
        store.publishPrices{value: 7}(_feedProof(FINISHED_ROUND + 1));
        (, round, ) = store.storePrice();
        assertEq(round, FINISHED_ROUND + 1, "publish with overpaid fee failed");
        assertEq(address(store).balance, 0, "store must never hold value");
    }

    function testPublishRevertInvalidProof() public {
        relay.setVerifyReturn(false);
        vm.expectRevert(IFtsoV2PriceStore.InvalidProof.selector);
        store.publishPrices(_feedProof(FINISHED_ROUND));
    }

    function testPublishBubblesRelayRevert() public {
        // A canonical Relay reverts internally on a bad proof rather than
        // returning false; that revert must bubble through publishPrices.
        relay.setVerifyRevert(true);
        vm.expectRevert(MockRelay.MockRelayRevert.selector);
        store.publishPrices(_feedProof(FINISHED_ROUND));
    }

    // ── Reading (FtsoV2-compatible) ───────────────────────────────────────────

    function testGetFeedByIdInWeiReturnsStoredPrice() public {
        store.publishPrices(_feedProof(FINISHED_ROUND));
        (uint256 value, uint64 timestamp) = store.getFeedByIdInWei(FEED_ID);
        assertEq(value, NORMALIZED_VALUE);
        assertEq(timestamp, _roundEndTs(FINISHED_ROUND));
    }

    function testGetFeedByIdInWeiRevertWrongFeedId() public {
        store.publishPrices(_feedProof(FINISHED_ROUND));
        bytes21 wrongId = bytes21(bytes22(0x014554482f5553440000000000000000000000000000));
        vm.expectRevert(
            abi.encodeWithSelector(IFtsoV2PriceStore.WrongFeedId.selector, wrongId)
        );
        store.getFeedByIdInWei(wrongId);
    }

    function testGetFeedByIdInWeiRevertUnpublished() public {
        vm.expectRevert(IFtsoV2PriceStore.PriceNotPublished.selector);
        store.getFeedByIdInWei(FEED_ID);
    }

    // ── Upgrades and ownership ────────────────────────────────────────────────

    function testUpgradeKeepsState() public {
        store.publishPrices(_feedProof(FINISHED_ROUND));

        store.upgradeToAndCall(address(new FtsoV2PriceStore()), "");

        (uint128 value, uint32 round, ) = store.storePrice();
        assertEq(value, NORMALIZED_VALUE, "store price lost");
        assertEq(round, FINISHED_ROUND, "watermark lost");
        assertEq(store.feedId(), FEED_ID, "config lost");
    }

    function testUpgradeRevertNonOwner() public {
        address newImpl = address(new FtsoV2PriceStore());
        vm.prank(address(0xBEEF));
        vm.expectRevert(
            abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(0xBEEF))
        );
        store.upgradeToAndCall(newImpl, "");
    }

    function testUpgradeIsTimelocked() public {
        address v2 = address(new FtsoV2PriceStore());
        uint256 start = vm.getBlockTimestamp();
        store.setTimelockDuration(1 days);

        // Owner's call only queues; the implementation is unchanged.
        bytes memory encodedCall = abi.encodeCall(store.upgradeToAndCall, (v2, ""));
        store.upgradeToAndCall(v2, "");
        assertTrue(_implementation(address(store)) != v2, "upgrade applied before delay");

        // After the delay, anyone executes it and the upgrade lands.
        vm.warp(start + 1 days);
        store.executeTimelockedCall(encodedCall);
        assertEq(_implementation(address(store)), v2, "upgrade not applied after delay");
    }

    function testUpgradeWithMigrationData() public {
        // A realistic V2: appended state migrated via a reinitializer passed
        // through upgradeToAndCall data; every storage domain survives.
        store.publishPrices(_feedProof(FINISHED_ROUND));

        address v2 = address(new FtsoV2PriceStoreUpgradeMock());
        store.upgradeToAndCall(v2, abi.encodeCall(FtsoV2PriceStoreUpgradeMock.initializeV2, (9)));

        assertEq(FtsoV2PriceStoreUpgradeMock(address(store)).newField(), 9, "migration did not run");
        (uint128 value, uint32 round, ) = store.storePrice();
        assertEq(value, NORMALIZED_VALUE, "price lost");
        assertEq(round, FINISHED_ROUND, "watermark lost");
        assertEq(store.feedId(), FEED_ID, "config lost");
        assertEq(store.owner(), address(this), "owner lost");
    }

    function testImplementationInitializerLockedAtMax() public {
        // The constructor waiver suppresses the validator's check, so this is
        // the proof that _disableInitializers() holds.
        FtsoV2PriceStoreHarness lockHarness = new FtsoV2PriceStoreHarness();
        assertEq(lockHarness.initializedVersion(), type(uint64).max, "implementation not locked");
    }

    function testRenounceOwnershipDisabled() public {
        vm.expectRevert(IOwnableWithTimelock.RenounceDisabled.selector);
        store.renounceOwnership();
    }

    // ── Helpers ───────────────────────────────────────────────────────────────

    function _deploy(IFtsoV2PriceStore.StoreConfig memory _config) internal returns (FtsoV2PriceStore) {
        return FtsoV2PriceStore(
            address(new FtsoV2PriceStoreProxy(address(new FtsoV2PriceStore()), address(this), _config))
        );
    }

    function _storeConfig() internal view returns (IFtsoV2PriceStore.StoreConfig memory) {
        return
            IFtsoV2PriceStore.StoreConfig({
                relay: address(relay),
                feedId: FEED_ID,
                minTurnoutBIPS: MIN_TURNOUT_BIPS
            });
    }

    function _feedProof(uint32 _round) internal pure returns (IFtsoFeedPublisher.FeedWithProof memory) {
        bytes32[] memory merkleProof = new bytes32[](2);
        merkleProof[0] = keccak256("proof-node-0");
        merkleProof[1] = keccak256("proof-node-1");
        return
            IFtsoFeedPublisher.FeedWithProof({
                merkleProof: merkleProof,
                body: IFtsoFeedPublisher.Feed({
                    votingRoundId: _round,
                    id: FEED_ID,
                    value: FEED_VALUE,
                    turnoutBIPS: FEED_TURNOUT,
                    decimals: FEED_DECIMALS
                })
            });
    }

    function _roundEndTs(uint32 _round) internal pure returns (uint64) {
        return ROUND_ZERO_TS + (uint64(_round) + 1) * ROUND_DURATION;
    }

    function _implementation(address _proxy) internal view returns (address) {
        // ERC-1967 implementation slot.
        bytes32 slot = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
        return address(uint160(uint256(vm.load(_proxy, slot))));
    }
}
