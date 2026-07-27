// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {Test} from "forge-std/Test.sol";

import {FdcDVNFeeLib} from "../contracts/dvn/implementation/FdcDVNFeeLib.sol";
import {FdcDVNFeeLibProxy} from "../contracts/dvn/implementation/FdcDVNFeeLibProxy.sol";
import {FdcVerifierDVN} from "../contracts/dvn/implementation/FdcVerifierDVN.sol";
import {FdcVerifierDVNProxy} from "../contracts/dvn/implementation/FdcVerifierDVNProxy.sol";
import {FtsoV2PriceStore} from "../contracts/ftso/implementation/FtsoV2PriceStore.sol";
import {FtsoV2PriceStoreProxy} from "../contracts/ftso/implementation/FtsoV2PriceStoreProxy.sol";
import {IFdcDVNFeeLib} from "../contracts/userInterfaces/IFdcDVNFeeLib.sol";
import {IIFdcDVNFeeLib} from "../contracts/dvn/interface/IIFdcDVNFeeLib.sol";
import {IFtsoV2PriceStore} from "../contracts/userInterfaces/IFtsoV2PriceStore.sol";
import {IOwnableWithTimelock} from "../contracts/userInterfaces/IOwnableWithTimelock.sol";
import {IFlareContractRegistry} from "flare-periphery/src/flare/IFlareContractRegistry.sol";
import {IFtsoFeedPublisher} from "flare-periphery/src/flare/IFtsoFeedPublisher.sol";
import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {FdcDVNFeeLibHarness} from "./utils/FdcDVNFeeLibHarness.sol";
import {FdcDVNFeeLibUpgradeMock} from "./utils/FdcDVNFeeLibUpgradeMock.sol";
import {MockFtsoV2Payable} from "./utils/MockFtsoV2Payable.sol";
import {MockLayerZeroPriceFeed} from "./utils/MockLayerZeroPriceFeed.sol";
import {MockRelay} from "./utils/MockRelay.sol";
import {MockReceiveUln302} from "./utils/MockReceiveUln302.sol";

contract FdcDVNFeeLibTest is Test {
    // Destination under test (Ethereum-like: expensive dst native).
    uint32 private constant DST_EID = 30101;

    // Default pricing config: 450k verify gas, 8kB worst-case proof calldata,
    // 1.2x gas premium, $0.30 fixed component. (Commit gas is the contract
    // constant COMMIT_GAS_UNITS.)
    uint64 private constant GAS_UNITS = 450_000;
    uint32 private constant CALL_DATA_SIZE = 8_000;
    uint16 private constant GAS_PREMIUM_BPS = 12_000;
    uint128 private constant FIXED_USD = 0.3e18;

    // Mocked LayerZero PriceFeed entry for the destination: 0.25 gwei dst gas,
    // 12 gas/calldata-byte, dst->src ratio 296,000 (x 1e20 denominator).
    uint64 private constant GAS_PRICE = 0.25 gwei;
    uint32 private constant GAS_PER_BYTE = 12;
    uint128 private constant PRICE_RATIO = 2.96e25;

    // Source native USD price (FLR-like) and staleness tolerance.
    uint256 private constant SRC_USD = 0.015e18;
    uint64 private constant MAX_SRC_USD_AGE_SECONDS = 3600;

    // FTSO plumbing (Flare ContractRegistry address is a chain-wide constant).
    address private constant REGISTRY = 0xaD67FE66660Fb8dFE9d6b1b4240d8650e30F6019;
    address private constant FTSO = address(0xF750);
    bytes21 private constant SRC_FEED_ID = bytes21(bytes22(0x01464c522f5553440000000000000000000000000000));

    FdcDVNFeeLib private feeLib;
    MockLayerZeroPriceFeed private priceFeed;

    function setUp() public {
        // Start at a realistic timestamp so age arithmetic behaves.
        vm.warp(1_000_000);

        priceFeed = new MockLayerZeroPriceFeed();
        priceFeed.setPrice(DST_EID, PRICE_RATIO, GAS_PRICE, GAS_PER_BYTE);

        feeLib = FdcDVNFeeLib(
            address(new FdcDVNFeeLibProxy(address(new FdcDVNFeeLib()), address(this), _initConfig()))
        );
        feeLib.setDstConfig(DST_EID, _config());
        _mockFtso(SRC_FEED_ID, SRC_USD, block.timestamp);
    }

    // ── Initialization ────────────────────────────────────────────────────────

    function testInitializeRevertBadDecimals() public {
        address impl = address(new FdcDVNFeeLib());
        IIFdcDVNFeeLib.FeeLibConfig memory config = _initConfig();
        config.srcNativeDecimals = 0;
        vm.expectRevert(IFdcDVNFeeLib.InvalidDecimals.selector);
        new FdcDVNFeeLibProxy(impl, address(this), config);
        config.srcNativeDecimals = 37;
        vm.expectRevert(IFdcDVNFeeLib.InvalidDecimals.selector);
        new FdcDVNFeeLibProxy(impl, address(this), config);
    }

    function testInitializeRevertZeroMaxAge() public {
        // Initialization validates through the same path as the setter, so a
        // deployment cannot be born with an unbounded (zero) USD staleness
        // tolerance — the unset state is unreachable.
        address impl = address(new FdcDVNFeeLib());
        IIFdcDVNFeeLib.FeeLibConfig memory config = _initConfig();
        config.maxSrcUsdAgeSeconds = 0;
        vm.expectRevert(IFdcDVNFeeLib.InvalidAge.selector);
        new FdcDVNFeeLibProxy(impl, address(this), config);
    }

    function testInitializeWiresFullConfig() public view {
        assertEq(feeLib.srcNativeDecimals(), 18);
        assertEq(feeLib.priceFeed(), address(priceFeed));
        assertEq(feeLib.ftsoV2Source(), address(0));
        assertEq(feeLib.srcNativeFeedId(), SRC_FEED_ID);
        assertEq(feeLib.maxSrcUsdAgeSeconds(), MAX_SRC_USD_AGE_SECONDS);
    }

    function testImplementationCannotBeInitialized() public {
        FdcDVNFeeLib impl = new FdcDVNFeeLib();
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        impl.initialize(address(this), _initConfig());
    }

    function testInitializeRevertTwice() public {
        vm.expectRevert(Initializable.InvalidInitialization.selector);
        feeLib.initialize(address(this), _initConfig());
    }

    // ── Upgrades ──────────────────────────────────────────────────────────────

    function testUpgradeKeepsState() public {
        uint256 feeBefore = feeLib.getFee(DST_EID, 2, address(0), "");

        feeLib.upgradeToAndCall(address(new FdcDVNFeeLib()), "");

        assertEq(feeLib.srcNativeDecimals(), 18, "decimals lost");
        assertEq(feeLib.priceFeed(), address(priceFeed), "price feed lost");
        assertEq(feeLib.getFee(DST_EID, 2, address(0), ""), feeBefore, "quote changed");
    }

    function testUpgradeRevertNonOwner() public {
        address newImpl = address(new FdcDVNFeeLib());
        vm.prank(address(0xBEEF));
        vm.expectRevert(
            abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(0xBEEF))
        );
        feeLib.upgradeToAndCall(newImpl, "");
    }

    function testUpgradeIsTimelocked() public {
        address v2 = address(new FdcDVNFeeLib());
        uint256 start = vm.getBlockTimestamp();
        feeLib.setTimelockDuration(1 days);

        // Owner's call only queues; the implementation is unchanged.
        bytes memory encodedCall = abi.encodeCall(feeLib.upgradeToAndCall, (v2, ""));
        feeLib.upgradeToAndCall(v2, "");
        assertTrue(_implementation(address(feeLib)) != v2, "upgrade applied before delay");

        // After the delay, anyone executes it and the upgrade lands.
        vm.warp(start + 1 days);
        feeLib.executeTimelockedCall(encodedCall);
        assertEq(_implementation(address(feeLib)), v2, "upgrade not applied after delay");
    }

    function testUpgradeWithMigrationData() public {
        // A realistic V2: appended state migrated via a reinitializer passed
        // through upgradeToAndCall data; every storage domain survives.
        address v2 = address(new FdcDVNFeeLibUpgradeMock());
        feeLib.upgradeToAndCall(v2, abi.encodeCall(FdcDVNFeeLibUpgradeMock.initializeV2, (7)));

        assertEq(FdcDVNFeeLibUpgradeMock(address(feeLib)).newField(), 7, "migration did not run");
        assertEq(feeLib.priceFeed(), address(priceFeed), "wiring lost");
        assertEq(feeLib.srcNativeFeedId(), SRC_FEED_ID, "feed id lost");
        assertEq(feeLib.maxSrcUsdAgeSeconds(), MAX_SRC_USD_AGE_SECONDS, "tolerance lost");
        (uint128 fixedUsd, , , ) = feeLib.dstConfigs(DST_EID);
        assertEq(fixedUsd, FIXED_USD, "dst config lost");
        assertEq(feeLib.owner(), address(this), "owner lost");
    }

    function testImplementationInitializerLockedAtMax() public {
        // The constructor waiver suppresses the validator's check, so this is
        // the proof that _disableInitializers() holds.
        FdcDVNFeeLibHarness lockHarness = new FdcDVNFeeLibHarness();
        assertEq(lockHarness.initializedVersion(), type(uint64).max, "implementation not locked");
    }

    // ── Destination config administration ─────────────────────────────────────

    function testSetDstConfigStoresAndEmits() public {
        IFdcDVNFeeLib.DstConfig memory config = _config();
        config.gasUnits = 500_000;

        vm.expectEmit(true, true, true, true);
        emit IFdcDVNFeeLib.DstConfigSet(DST_EID, config);
        feeLib.setDstConfig(DST_EID, config);

        (uint128 fixedUsd, uint64 gasUnits, uint32 callDataSize, uint16 gasPremiumBps) =
            feeLib.dstConfigs(DST_EID);
        assertEq(fixedUsd, FIXED_USD);
        assertEq(gasUnits, 500_000);
        assertEq(callDataSize, CALL_DATA_SIZE);
        assertEq(gasPremiumBps, GAS_PREMIUM_BPS);
    }

    function testSetDstConfigRevertInvalid() public {
        IFdcDVNFeeLib.DstConfig memory config = _config();

        vm.expectRevert(IFdcDVNFeeLib.InvalidConfig.selector);
        feeLib.setDstConfig(0, config);

        config = _config();
        config.gasUnits = 0;
        vm.expectRevert(IFdcDVNFeeLib.InvalidConfig.selector);
        feeLib.setDstConfig(DST_EID, config);

        config = _config();
        config.callDataSize = 0;
        vm.expectRevert(IFdcDVNFeeLib.InvalidConfig.selector);
        feeLib.setDstConfig(DST_EID, config);

        // The premium is a margin: below 1x would quote under modelled cost.
        config = _config();
        config.gasPremiumBps = 9_999;
        vm.expectRevert(IFdcDVNFeeLib.InvalidConfig.selector);
        feeLib.setDstConfig(DST_EID, config);
    }

    function testSetDstConfigRevertNonOwner() public {
        vm.prank(address(0xBEEF));
        vm.expectRevert(
            abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(0xBEEF))
        );
        feeLib.setDstConfig(DST_EID, _config());
    }

    function testRemoveDstConfigDeletes() public {
        vm.expectEmit(true, true, true, true);
        emit IFdcDVNFeeLib.DstConfigRemoved(DST_EID);
        feeLib.removeDstConfig(DST_EID);

        (, uint64 gasUnits, , ) = feeLib.dstConfigs(DST_EID);
        assertEq(gasUnits, 0, "config not deleted");

        vm.expectRevert(
            abi.encodeWithSelector(IFdcDVNFeeLib.UnknownDestination.selector, DST_EID)
        );
        feeLib.getFee(DST_EID, 2, address(0), "");
    }

    function testRemoveDstConfigRevertUnknown() public {
        vm.expectRevert(
            abi.encodeWithSelector(IFdcDVNFeeLib.UnknownDestination.selector, uint32(1))
        );
        feeLib.removeDstConfig(1);
    }

    function testRemoveDstConfigRevertNonOwner() public {
        vm.prank(address(0xBEEF));
        vm.expectRevert(
            abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(0xBEEF))
        );
        feeLib.removeDstConfig(DST_EID);
    }

    // ── Pricing-source wiring ─────────────────────────────────────────────────

    function testSetPriceFeedStoresAndEmits() public {
        vm.expectEmit(true, true, true, true);
        emit IFdcDVNFeeLib.PriceFeedSet(address(0xFEED));
        feeLib.setPriceFeed(address(0xFEED));
        assertEq(feeLib.priceFeed(), address(0xFEED));
    }

    function testClearingPriceFeedFailsClosed() public {
        feeLib.setPriceFeed(address(0));
        vm.expectRevert(IFdcDVNFeeLib.PriceFeedNotSet.selector);
        feeLib.getFee(DST_EID, 2, address(0), "");
    }

    function testSetFtsoV2SourceStoresAndEmits() public {
        vm.expectEmit(true, true, true, true);
        emit IFdcDVNFeeLib.FtsoV2SourceSet(address(0xF751));
        feeLib.setFtsoV2Source(address(0xF751));
        assertEq(feeLib.ftsoV2Source(), address(0xF751));
    }

    function testSetSrcNativeFeedIdStoresAndEmits() public {
        vm.expectEmit(true, true, true, true);
        emit IFdcDVNFeeLib.SrcNativeFeedIdSet(SRC_FEED_ID);
        feeLib.setSrcNativeFeedId(SRC_FEED_ID);
        assertEq(feeLib.srcNativeFeedId(), SRC_FEED_ID);
    }

    function testSetMaxSrcUsdAgeSecondsStoresAndEmits() public {
        vm.expectEmit(true, true, true, true);
        emit IFdcDVNFeeLib.MaxSrcUsdAgeSecondsSet(7200);
        feeLib.setMaxSrcUsdAgeSeconds(7200);
        assertEq(feeLib.maxSrcUsdAgeSeconds(), 7200);
    }

    function testSetMaxSrcUsdAgeSecondsRevertZero() public {
        vm.expectRevert(IFdcDVNFeeLib.InvalidAge.selector);
        feeLib.setMaxSrcUsdAgeSeconds(0);
    }

    function testSourceWiringRevertNonOwner() public {
        vm.startPrank(address(0xBEEF));
        bytes memory unauthorized =
            abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(0xBEEF));
        vm.expectRevert(unauthorized);
        feeLib.setPriceFeed(address(0xFEED));
        vm.expectRevert(unauthorized);
        feeLib.setFtsoV2Source(address(0xF751));
        vm.expectRevert(unauthorized);
        feeLib.setSrcNativeFeedId(SRC_FEED_ID);
        vm.expectRevert(unauthorized);
        feeLib.setMaxSrcUsdAgeSeconds(7200);
        vm.stopPrank();
    }

    // ── getFee: formula ───────────────────────────────────────────────────────

    function testGetFeeMatchesFormula() public view {
        uint256 fee = feeLib.getFee(DST_EID, 2, address(0xABCD), "");
        assertEq(fee, _expectedFee(SRC_USD));
        // Worked example so the formula can't silently drift:
        // verify = (8000*12 + 450000) * 0.25 gwei * 296000 = 40.404e18
        // commit = (200*12 + 150000) * 0.25 gwei * 296000  = 11.2776e18
        // gas    = 51.6816e18 * 1.2                        = 62.01792e18
        // fixed  = 0.3e18 * 1e18 / 0.015e18                = 20e18
        assertEq(fee, 82.01792e18, "worked example drifted");
    }

    function testGetFeeMakesTwoSeparateEstimates() public {
        // A flat per-call fee distinguishes the two required per-transaction
        // estimates from one collapsed aggregate (L2 models charge per-tx
        // overhead), and expectCall pins both exact call tuples.
        priceFeed.setPerCallFee(1e15);
        vm.expectCall(
            address(priceFeed),
            abi.encodeCall(
                MockLayerZeroPriceFeed.estimateFeeByEid,
                (DST_EID, uint256(CALL_DATA_SIZE), uint256(GAS_UNITS))
            )
        );
        vm.expectCall(
            address(priceFeed),
            abi.encodeCall(
                MockLayerZeroPriceFeed.estimateFeeByEid,
                (DST_EID, feeLib.COMMIT_CALL_DATA_SIZE(), feeLib.COMMIT_GAS_UNITS())
            )
        );

        uint256 gasFee = Math.mulDiv(
            _verifyFee() + _commitFee() + 2 * 1e15, GAS_PREMIUM_BPS, 10_000, Math.Rounding.Ceil
        );
        assertEq(
            feeLib.getFee(DST_EID, 2, address(0), ""),
            gasFee + Math.mulDiv(FIXED_USD, 1e18, SRC_USD, Math.Rounding.Ceil),
            "per-call overhead not paid twice"
        );
    }

    function testGetFeePremiumRoundsUp() public {
        // A one-wei nudge makes the premium division inexact; the quote must
        // take the ceiling.
        priceFeed.setPerCallFee(1);
        IFdcDVNFeeLib.DstConfig memory config = _config();
        config.gasPremiumBps = 10_001;
        config.fixedUsd = 0;
        feeLib.setDstConfig(DST_EID, config);

        uint256 gasSum = _verifyFee() + _commitFee() + 2;
        assertTrue((gasSum * 10_001) % 10_000 != 0, "test premise: division must not be exact");
        assertEq(feeLib.getFee(DST_EID, 2, address(0), ""), (gasSum * 10_001) / 10_000 + 1);
    }

    function testGetFeeScalesWithNativeDecimals() public {
        // srcNativeDecimals scales only the fixed term (10^dec / srcUsd).
        uint256 gasFee =
            Math.mulDiv(_verifyFee() + _commitFee(), GAS_PREMIUM_BPS, 10_000, Math.Rounding.Ceil);

        FdcDVNFeeLib six = _freshLib(6);
        assertEq(
            six.getFee(DST_EID, 2, address(0), ""),
            gasFee + Math.mulDiv(FIXED_USD, 1e6, SRC_USD, Math.Rounding.Ceil)
        );
        FdcDVNFeeLib many = _freshLib(36);
        assertEq(
            many.getFee(DST_EID, 2, address(0), ""),
            gasFee + Math.mulDiv(FIXED_USD, 1e36, SRC_USD, Math.Rounding.Ceil)
        );
        FdcDVNFeeLib one = _freshLib(1);
        assertEq(
            one.getFee(DST_EID, 2, address(0), ""),
            gasFee + Math.mulDiv(FIXED_USD, 10, SRC_USD, Math.Rounding.Ceil)
        );
    }

    function testGetFeeAcceptsAgeExactlyAtMax() public {
        _mockFtso(SRC_FEED_ID, SRC_USD, block.timestamp - MAX_SRC_USD_AGE_SECONDS);
        assertEq(feeLib.getFee(DST_EID, 2, address(0), ""), _expectedFee(SRC_USD));
    }

    function testGetFeeRevertZeroCommitLegOnly() public {
        // A zero commit estimate must fail closed even when the verify leg
        // is healthy (and vice versa).
        priceFeed.setZeroFeeForGas(feeLib.COMMIT_GAS_UNITS());
        vm.expectRevert(abi.encodeWithSelector(IFdcDVNFeeLib.InvalidGasQuote.selector, DST_EID));
        feeLib.getFee(DST_EID, 2, address(0), "");

        priceFeed.setZeroFeeForGas(GAS_UNITS);
        vm.expectRevert(abi.encodeWithSelector(IFdcDVNFeeLib.InvalidGasQuote.selector, DST_EID));
        feeLib.getFee(DST_EID, 2, address(0), "");
    }

    function testGetFeeIgnoresUnusedArgs() public view {
        // Confirmations and sender do not affect the quote; options do, but
        // only by being rejected (see testGetFeeRevertWithOptions).
        uint256 fee = feeLib.getFee(DST_EID, 2, address(0xABCD), "");
        assertEq(feeLib.getFee(DST_EID, 99, address(0), ""), fee);
    }

    function testGetFeeRevertWithOptions() public {
        // LayerZero routes options per DVN index, so a non-empty value was
        // addressed to this DVN. No option type is supported, so it must fail
        // loudly rather than be charged for and discarded — matching the
        // reference DVN fee lib.
        vm.expectRevert(IFdcDVNFeeLib.UnsupportedOptions.selector);
        feeLib.getFee(DST_EID, 2, address(0), "opts");
    }

    function testGetFeePremiumOneIsNeutral() public {
        IFdcDVNFeeLib.DstConfig memory config = _config();
        config.gasPremiumBps = 10_000;
        feeLib.setDstConfig(DST_EID, config);

        uint256 gasFee = _verifyFee() + _commitFee();
        uint256 fixedSrcWei = Math.mulDiv(FIXED_USD, 1e18, SRC_USD, Math.Rounding.Ceil);
        assertEq(feeLib.getFee(DST_EID, 2, address(0), ""), gasFee + fixedSrcWei);
    }

    function testGetFeeFixedTermRoundsUp() public {
        // 0.3e18 * 1e18 / 0.014e18 is not integral; the quote must round up.
        _mockFtso(SRC_FEED_ID, 0.014e18, block.timestamp);
        uint256 fee = feeLib.getFee(DST_EID, 2, address(0), "");
        assertEq(fee, _expectedFee(0.014e18));
        uint256 fixedFloor = (uint256(FIXED_USD) * 1e18) / 0.014e18;
        uint256 fixedCeil = Math.mulDiv(FIXED_USD, 1e18, 0.014e18, Math.Rounding.Ceil);
        assertEq(fixedCeil, fixedFloor + 1, "test premise: division must not be exact");
    }

    function testGetFeeZeroFixedUsdSkipsUsdRead() public {
        // With no fixed component the USD source must not be consulted: a
        // codeless USD source would revert if the USD path were reached.
        feeLib.setFtsoV2Source(address(0xDEAD));
        IFdcDVNFeeLib.DstConfig memory config = _config();
        config.fixedUsd = 0;
        feeLib.setDstConfig(DST_EID, config);

        uint256 expected =
            Math.mulDiv(_verifyFee() + _commitFee(), GAS_PREMIUM_BPS, 10_000, Math.Rounding.Ceil);
        assertEq(feeLib.getFee(DST_EID, 2, address(0), ""), expected);
    }

    function testGetFeeThroughPriceStore() public {
        // A proof-backed store publishes $0.03 (vs the registry's $0.015), so
        // the two USD sources yield distinguishable quotes.
        MockRelay relay = new MockRelay();
        relay.setSchedule(100_000, 90);
        FtsoV2PriceStore store = FtsoV2PriceStore(
            address(
                new FtsoV2PriceStoreProxy(
                    address(new FtsoV2PriceStore()),
                    address(this),
                    IFtsoV2PriceStore.StoreConfig({
                        relay: address(relay),
                        feedId: SRC_FEED_ID,
                        minTurnoutBIPS: 100
                    })
                )
            )
        );
        store.publishPrices(
            IFtsoFeedPublisher.FeedWithProof({
                merkleProof: new bytes32[](0),
                body: IFtsoFeedPublisher.Feed({
                    votingRoundId: 9_998,
                    id: SRC_FEED_ID,
                    value: 30_000,
                    turnoutBIPS: 5_000,
                    decimals: 6
                })
            })
        );

        feeLib.setFtsoV2Source(address(store));
        assertEq(feeLib.getFee(DST_EID, 2, address(0), ""), _expectedFee(0.03e18));

        // Clearing the override switches back to the registry path.
        feeLib.setFtsoV2Source(address(0));
        assertEq(feeLib.getFee(DST_EID, 2, address(0), ""), _expectedFee(SRC_USD));
    }

    function testGetFeeStaleWhenStoreServesOldRound() public {
        // The store timestamps by ROUND END, not publication time: publishing
        // a genuinely old round now still yields a stale quote.
        MockRelay relay = new MockRelay();
        relay.setSchedule(100_000, 90);
        FtsoV2PriceStore store = FtsoV2PriceStore(
            address(
                new FtsoV2PriceStoreProxy(
                    address(new FtsoV2PriceStore()),
                    address(this),
                    IFtsoV2PriceStore.StoreConfig({
                        relay: address(relay),
                        feedId: SRC_FEED_ID,
                        minTurnoutBIPS: 100
                    })
                )
            )
        );
        // Round 9_000 ended at 910_090 — far older than MAX_SRC_USD_AGE_SECONDS.
        store.publishPrices(
            IFtsoFeedPublisher.FeedWithProof({
                merkleProof: new bytes32[](0),
                body: IFtsoFeedPublisher.Feed({
                    votingRoundId: 9_000,
                    id: SRC_FEED_ID,
                    value: 30_000,
                    turnoutBIPS: 5_000,
                    decimals: 6
                })
            })
        );

        feeLib.setFtsoV2Source(address(store));
        vm.expectRevert(IFdcDVNFeeLib.StaleSrcUsdPrice.selector);
        feeLib.getFee(DST_EID, 2, address(0), "");
    }

    function testStoreFeedRenameNeedsConsumerCoordination() public {
        // A store feed rename halts quotes until every consumer's feed id is
        // coordinated; the retained price then serves under the new id.
        MockRelay relay = new MockRelay();
        relay.setSchedule(100_000, 90);
        FtsoV2PriceStore store = FtsoV2PriceStore(
            address(
                new FtsoV2PriceStoreProxy(
                    address(new FtsoV2PriceStore()),
                    address(this),
                    IFtsoV2PriceStore.StoreConfig({
                        relay: address(relay),
                        feedId: SRC_FEED_ID,
                        minTurnoutBIPS: 100
                    })
                )
            )
        );
        store.publishPrices(
            IFtsoFeedPublisher.FeedWithProof({
                merkleProof: new bytes32[](0),
                body: IFtsoFeedPublisher.Feed({
                    votingRoundId: 9_998,
                    id: SRC_FEED_ID,
                    value: 30_000,
                    turnoutBIPS: 5_000,
                    decimals: 6
                })
            })
        );
        feeLib.setFtsoV2Source(address(store));
        assertEq(feeLib.getFee(DST_EID, 2, address(0), ""), _expectedFee(0.03e18));

        bytes21 renamed = bytes21(bytes22(0x01464c52322f55534400000000000000000000000000));
        store.setFeedId(renamed);
        vm.expectRevert(
            abi.encodeWithSelector(IFtsoV2PriceStore.WrongFeedId.selector, SRC_FEED_ID)
        );
        feeLib.getFee(DST_EID, 2, address(0), "");

        feeLib.setSrcNativeFeedId(renamed);
        assertEq(feeLib.getFee(DST_EID, 2, address(0), ""), _expectedFee(0.03e18));
    }

    function testGetFeeThroughRealPayableFtso() public {
        // The production FtsoV2 declares getFeedByIdInWei payable; the fee
        // lib reads it through the view declaration, i.e. via STATICCALL. A
        // real zero-fee implementation (deployed code, not a vm.mockCall
        // stub) must serve that read.
        MockFtsoV2Payable ftso = new MockFtsoV2Payable();
        ftso.setFeed(SRC_USD, uint64(block.timestamp));
        feeLib.setFtsoV2Source(address(ftso));
        assertEq(feeLib.getFee(DST_EID, 2, address(0), ""), _expectedFee(SRC_USD));
    }

    function testGetFeeRevertWhenFtsoChargesFee() public {
        // If a fee ever became due, the STATICCALL read must revert (fail
        // closed), never silently mis-serve.
        MockFtsoV2Payable ftso = new MockFtsoV2Payable();
        ftso.setFeed(SRC_USD, uint64(block.timestamp));
        ftso.setFeeWei(1);
        feeLib.setFtsoV2Source(address(ftso));
        // The view projection forces msg.value == 0, so the source's own fee
        // check is what rejects the read — assert that exact reason rather than
        // accepting any revert.
        vm.expectRevert(bytes("insufficient fee"));
        feeLib.getFee(DST_EID, 2, address(0), "");
    }

    function testGetFeeRevertWhenFtsoWritesState() public {
        // A source whose read path writes state is incompatible with the view
        // projection; STATICCALL rejects the write and the quote fails closed.
        MockFtsoV2Payable ftso = new MockFtsoV2Payable();
        ftso.setFeed(SRC_USD, uint64(block.timestamp));
        ftso.setAlwaysWriteState(true);
        feeLib.setFtsoV2Source(address(ftso));

        // This is the only genuine STATICCALL violation of the two: a write
        // under a static context reverts with **no** data, where every declared
        // error carries a 4-byte selector. Asserting emptiness is what makes
        // this prove the view projection fails closed, rather than passing on
        // any unrelated revert.
        (bool ok, bytes memory ret) = address(feeLib).staticcall(
            abi.encodeCall(IFdcDVNFeeLib.getFee, (DST_EID, 2, address(0), ""))
        );
        assertFalse(ok, "quote must fail closed");
        assertEq(ret.length, 0, "expected a raw STATICCALL violation, got error data");
    }

    // ── getFee: fail-closed guards ────────────────────────────────────────────

    function testGetFeeRevertUnknownDestination() public {
        vm.expectRevert(
            abi.encodeWithSelector(IFdcDVNFeeLib.UnknownDestination.selector, uint32(1))
        );
        feeLib.getFee(1, 2, address(0), "");
    }

    function testGetFeeRevertUnconfiguredPriceFeedEntry() public {
        // An unconfigured PriceFeed entry returns a zero fee, not a revert;
        // the fee lib must refuse to quote it as free.
        priceFeed.setPrice(DST_EID, PRICE_RATIO, 0, GAS_PER_BYTE);
        vm.expectRevert(
            abi.encodeWithSelector(IFdcDVNFeeLib.InvalidGasQuote.selector, DST_EID)
        );
        feeLib.getFee(DST_EID, 2, address(0), "");
    }

    function testGetFeeRevertZeroPriceRatio() public {
        priceFeed.setReturnZeroRatio(true);
        vm.expectRevert(
            abi.encodeWithSelector(IFdcDVNFeeLib.InvalidGasQuote.selector, DST_EID)
        );
        feeLib.getFee(DST_EID, 2, address(0), "");
    }

    function testGetFeeRevertZeroRatioDenominator() public {
        priceFeed.setReturnZeroDenominator(true);
        vm.expectRevert(
            abi.encodeWithSelector(IFdcDVNFeeLib.InvalidGasQuote.selector, DST_EID)
        );
        feeLib.getFee(DST_EID, 2, address(0), "");
    }

    function testSetSrcNativeFeedIdRevertZero() public {
        vm.expectRevert(IFdcDVNFeeLib.InvalidFeedId.selector);
        feeLib.setSrcNativeFeedId(bytes21(0));
    }

    function testInitializeRevertZeroFeedId() public {
        // Initialization validates through the same path as the setter, so a
        // deployment cannot be born without a source native feed id.
        address impl = address(new FdcDVNFeeLib());
        IIFdcDVNFeeLib.FeeLibConfig memory config = _initConfig();
        config.srcNativeFeedId = bytes21(0);
        vm.expectRevert(IFdcDVNFeeLib.InvalidFeedId.selector);
        new FdcDVNFeeLibProxy(impl, address(this), config);
    }

    function testGetFeeRevertStaleSrcUsd() public {
        _mockFtso(SRC_FEED_ID, SRC_USD, block.timestamp - MAX_SRC_USD_AGE_SECONDS - 1);
        vm.expectRevert(IFdcDVNFeeLib.StaleSrcUsdPrice.selector);
        feeLib.getFee(DST_EID, 2, address(0), "");
    }

    function testGetFeeRevertFutureSrcUsd() public {
        // A future-dated observation signals a broken source or integration;
        // fail closed instead of treating it as fresh.
        _mockFtso(SRC_FEED_ID, SRC_USD, block.timestamp + 1);
        vm.expectRevert(IFdcDVNFeeLib.StaleSrcUsdPrice.selector);
        feeLib.getFee(DST_EID, 2, address(0), "");
    }

    function testGetFeeRevertZeroSrcUsd() public {
        _mockFtso(SRC_FEED_ID, 0, block.timestamp);
        vm.expectRevert(IFdcDVNFeeLib.StaleSrcUsdPrice.selector);
        feeLib.getFee(DST_EID, 2, address(0), "");
    }

    // ── Ownership ─────────────────────────────────────────────────────────────

    function testRenounceOwnershipDisabled() public {
        vm.expectRevert(IOwnableWithTimelock.RenounceDisabled.selector);
        feeLib.renounceOwnership();
    }

    // ── Integration with the DVN ──────────────────────────────────────────────

    function testDvnQuotesThroughFeeLib() public {
        // The DVN is born wired to the fee lib (initialization parameter, no
        // setFeeLib call needed).
        FdcVerifierDVN dvn = FdcVerifierDVN(
            address(
                new FdcVerifierDVNProxy(
                    address(new FdcVerifierDVN()),
                    address(new MockRelay()),
                    address(new MockReceiveUln302()),
                    40294,
                    address(this),
                    address(feeLib),
                    new address[](0)
                )
            )
        );

        uint256 expected = feeLib.getFee(DST_EID, 2, address(0xABCD), "");
        assertEq(dvn.getFee(DST_EID, 2, address(0xABCD), ""), expected);
        assertGt(expected, 0);

        // The option rejection lives in the fee lib, so prove it reaches the
        // caller through the DVN's own send-side entry point.
        vm.expectRevert(IFdcDVNFeeLib.UnsupportedOptions.selector);
        dvn.getFee(DST_EID, 2, address(0xABCD), "opts");
    }

    // ── Helpers ───────────────────────────────────────────────────────────────

    function _config() internal pure returns (IFdcDVNFeeLib.DstConfig memory) {
        return
            IFdcDVNFeeLib.DstConfig({
                fixedUsd: FIXED_USD,
                gasUnits: GAS_UNITS,
                callDataSize: CALL_DATA_SIZE,
                gasPremiumBps: GAS_PREMIUM_BPS
            });
    }

    // A fresh proxy with the default wiring but custom native decimals.
    function _freshLib(uint8 _decimals) internal returns (FdcDVNFeeLib) {
        IIFdcDVNFeeLib.FeeLibConfig memory config = _initConfig();
        config.srcNativeDecimals = _decimals;
        FdcDVNFeeLib lib = FdcDVNFeeLib(
            address(new FdcDVNFeeLibProxy(address(new FdcDVNFeeLib()), address(this), config))
        );
        lib.setDstConfig(DST_EID, _config());
        return lib;
    }

    function _initConfig() internal view returns (IIFdcDVNFeeLib.FeeLibConfig memory) {
        return
            IIFdcDVNFeeLib.FeeLibConfig({
                srcNativeDecimals: 18,
                priceFeed: address(priceFeed),
                ftsoV2Source: address(0),
                srcNativeFeedId: SRC_FEED_ID,
                maxSrcUsdAgeSeconds: MAX_SRC_USD_AGE_SECONDS
            });
    }

    // Mirrors MockLayerZeroPriceFeed's math (itself the pinned PriceFeed
    // default model) for the verifyPacket transaction.
    function _verifyFee() internal pure returns (uint256) {
        uint256 remoteFee = (uint256(CALL_DATA_SIZE) * GAS_PER_BYTE + GAS_UNITS) * GAS_PRICE;
        return (remoteFee * PRICE_RATIO) / 1e20;
    }

    // Same, for the commitVerification transaction (fixed calldata size and
    // gas units).
    function _commitFee() internal view returns (uint256) {
        uint256 remoteFee =
            (feeLib.COMMIT_CALL_DATA_SIZE() * GAS_PER_BYTE + feeLib.COMMIT_GAS_UNITS()) * GAS_PRICE;
        return (remoteFee * PRICE_RATIO) / 1e20;
    }

    function _expectedFee(uint256 _srcUsd) internal view returns (uint256) {
        uint256 gasFee =
            Math.mulDiv(_verifyFee() + _commitFee(), GAS_PREMIUM_BPS, 10_000, Math.Rounding.Ceil);
        return gasFee + Math.mulDiv(FIXED_USD, 1e18, _srcUsd, Math.Rounding.Ceil);
    }

    function _implementation(address _proxy) internal view returns (address) {
        // ERC-1967 implementation slot.
        bytes32 slot = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
        return address(uint160(uint256(vm.load(_proxy, slot))));
    }

    function _mockFtso(
        bytes21 _feedId,
        uint256 _valueWei,
        uint256 _timestamp
    )
        internal
    {
        vm.etch(REGISTRY, hex"00");
        vm.etch(FTSO, hex"00");
        vm.mockCall(
            REGISTRY,
            abi.encodeWithSelector(
                IFlareContractRegistry.getContractAddressByHash.selector,
                keccak256(abi.encode("FtsoV2"))
            ),
            abi.encode(FTSO)
        );
        vm.mockCall(
            FTSO,
            abi.encodeWithSelector(IFtsoV2PriceStore.getFeedByIdInWei.selector, _feedId),
            abi.encode(_valueWei, uint64(_timestamp))
        );
    }
}
