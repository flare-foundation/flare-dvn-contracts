// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Test} from "forge-std/Test.sol";

import {FdcDVNFeeLib} from "../contracts/dvn/implementation/FdcDVNFeeLib.sol";
import {FdcDVNFeeLibProxy} from "../contracts/dvn/implementation/FdcDVNFeeLibProxy.sol";
import {FdcVerifierDVN} from "../contracts/dvn/implementation/FdcVerifierDVN.sol";
import {FdcVerifierDVNProxy} from "../contracts/dvn/implementation/FdcVerifierDVNProxy.sol";
import {IFdcDVNFeeLib} from "../contracts/userInterfaces/IFdcDVNFeeLib.sol";
import {IIFdcDVNFeeLib} from "../contracts/dvn/interface/IIFdcDVNFeeLib.sol";
import {IOwnableWithTimelock} from "../contracts/userInterfaces/IOwnableWithTimelock.sol";
import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {FdcDVNFeeLibHarness} from "./utils/FdcDVNFeeLibHarness.sol";
import {FdcDVNFeeLibUpgradeMock} from "./utils/FdcDVNFeeLibUpgradeMock.sol";
import {MockLayerZeroPriceFeed} from "./utils/MockLayerZeroPriceFeed.sol";
import {MockRelay} from "./utils/MockRelay.sol";
import {MockReceiveUln302} from "./utils/MockReceiveUln302.sol";

contract FdcDVNFeeLibTest is Test {
    // Destination under test (Ethereum-like: expensive dst native).
    uint32 private constant DST_EID = 30101;
    // The chain whose canonical Relay holds this deployment's FDC roots, so it
    // is the one destination charged no root relay. Coston2 for the tracked
    // configs; an arbitrary distinct eid is enough for the unit tests.
    uint32 private constant HOME_EID = 40294;

    // Default pricing config: 450k verify gas over 8kB of worst-case proof
    // calldata, 500k root-relay gas over 5kB, $0.30 fixed component.
    uint64 private constant VERIFY_GAS_UNITS = 450_000;
    uint32 private constant VERIFY_CALL_DATA_SIZE = 8_000;
    uint64 private constant ROOT_RELAY_GAS_UNITS = 500_000;
    uint32 private constant ROOT_RELAY_CALL_DATA_SIZE = 5_000;
    uint128 private constant FIXED_USD = 0.3e18;

    // Mocked LayerZero PriceFeed entry for the destination: 0.25 gwei dst gas,
    // 12 gas/calldata-byte, dst->src ratio 296,000 (x 1e20 denominator).
    uint64 private constant GAS_PRICE = 0.25 gwei;
    uint32 private constant GAS_PER_BYTE = 12;
    uint128 private constant PRICE_RATIO = 2.96e25;

    // Source native USD price at the PriceFeed's own 1e20 scale.
    uint128 private constant SRC_NATIVE_USD = 0.0067e20;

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
        feeLib.setDstConfigs(_eids(DST_EID), _dstConfigs(_config()));
        priceFeed.setNativePriceUSD(SRC_NATIVE_USD);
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

    function testInitializeWiresFullConfig() public view {
        assertEq(feeLib.srcNativeDecimals(), 18);
        assertEq(feeLib.priceFeed(), address(priceFeed));
        assertEq(feeLib.verifyGasUnits(), VERIFY_GAS_UNITS);
        assertEq(feeLib.verifyCallDataSize(), VERIFY_CALL_DATA_SIZE);
        assertEq(feeLib.rootRelayGasUnits(), ROOT_RELAY_GAS_UNITS);
        assertEq(feeLib.rootRelayCallDataSize(), ROOT_RELAY_CALL_DATA_SIZE);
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
        uint32[] memory eids = feeLib.getConfiguredDstEids();
        assertEq(eids.length, 1, "configured destination set lost");
        assertEq(eids[0], DST_EID, "configured destination lost");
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

    function testPricingSettersAreTimelocked() public {
        uint256 start = vm.getBlockTimestamp();
        feeLib.setTimelockDuration(1 days);

        // A mistyped gas input or fixedUsd mis-prices a route while every gate
        // still passes, so the change is queued for review rather than applied.
        bytes memory setGas = abi.encodeCall(feeLib.setVerifyGas, (1, 2));
        feeLib.setVerifyGas(1, 2);
        assertEq(feeLib.verifyGasUnits(), VERIFY_GAS_UNITS, "verify gas changed before the delay");

        bytes memory setRoot = abi.encodeCall(feeLib.setRootRelayGas, (3, 4));
        feeLib.setRootRelayGas(3, 4);
        assertEq(feeLib.rootRelayGasUnits(), ROOT_RELAY_GAS_UNITS, "root relay gas changed before the delay");

        IFdcDVNFeeLib.DstConfig memory config = IFdcDVNFeeLib.DstConfig({fixedUsd: FIXED_USD * 2, minFeeWei: 0});
        bytes memory setDst = abi.encodeCall(feeLib.setDstConfigs, (_eids(DST_EID), _dstConfigs(config)));
        feeLib.setDstConfigs(_eids(DST_EID), _dstConfigs(config));
        (uint128 fixedUsdBefore, ) = feeLib.dstConfigs(DST_EID);
        assertEq(fixedUsdBefore, FIXED_USD, "dst config changed before the delay");

        // Both directions: a new feed points pricing at an unverified contract,
        // and clearing one is no longer an incident lever either.
        bytes memory setFeed = abi.encodeCall(feeLib.setPriceFeed, (address(0xFEED)));
        feeLib.setPriceFeed(address(0xFEED));
        assertEq(feeLib.priceFeed(), address(priceFeed), "price feed changed before the delay");

        vm.warp(start + 1 days);
        feeLib.executeTimelockedCall(setGas);
        feeLib.executeTimelockedCall(setRoot);
        feeLib.executeTimelockedCall(setDst);
        feeLib.executeTimelockedCall(setFeed);
        assertEq(feeLib.verifyGasUnits(), 1, "verify gas not applied after the delay");
        assertEq(feeLib.rootRelayGasUnits(), 3, "root relay gas not applied after the delay");
        (uint128 fixedUsdAfter, ) = feeLib.dstConfigs(DST_EID);
        assertEq(fixedUsdAfter, FIXED_USD * 2, "dst config not applied after the delay");
        assertEq(feeLib.priceFeed(), address(0xFEED), "price feed not applied after the delay");
    }

    function testRemoveDstConfigsStaysImmediateWhileTheTimelockIsArmed() public {
        // Withdrawing a route is the fast lever that makes delaying the setters
        // affordable: you can always stop selling, just not reprice, at once.
        feeLib.setTimelockDuration(1 days);

        feeLib.removeDstConfigs(_eids(DST_EID));
        (uint128 fixedUsdRemoved, ) = feeLib.dstConfigs(DST_EID);
        assertEq(fixedUsdRemoved, 0, "removeDstConfigs was delayed");
    }

    function testUpgradeWithMigrationData() public {
        // A realistic V2: appended state migrated via a reinitializer passed
        // through upgradeToAndCall data; every storage domain survives.
        address v2 = address(new FdcDVNFeeLibUpgradeMock());
        feeLib.upgradeToAndCall(v2, abi.encodeCall(FdcDVNFeeLibUpgradeMock.initializeV2, (7)));

        assertEq(FdcDVNFeeLibUpgradeMock(address(feeLib)).newField(), 7, "migration did not run");
        assertEq(feeLib.priceFeed(), address(priceFeed), "wiring lost");
        assertEq(feeLib.verifyGasUnits(), VERIFY_GAS_UNITS, "verify gas lost");
        assertEq(feeLib.rootRelayGasUnits(), ROOT_RELAY_GAS_UNITS, "root relay gas lost");
        (uint128 fixedUsdKept, ) = feeLib.dstConfigs(DST_EID);
        assertEq(fixedUsdKept, FIXED_USD, "dst config lost");
        assertEq(feeLib.owner(), address(this), "owner lost");
    }

    function testImplementationInitializerLockedAtMax() public {
        // The constructor waiver suppresses the validator's check, so this is
        // the proof that _disableInitializers() holds.
        FdcDVNFeeLibHarness lockHarness = new FdcDVNFeeLibHarness();
        assertEq(lockHarness.initializedVersion(), type(uint64).max, "implementation not locked");
    }

    // ── Destination config administration ─────────────────────────────────────

    function testSetDstConfigsStoresAndEmits() public {
        IFdcDVNFeeLib.DstConfig memory config = _config();

        vm.expectEmit(true, true, true, true);
        emit IFdcDVNFeeLib.DstConfigSet(DST_EID, config);
        feeLib.setDstConfigs(_eids(DST_EID), _dstConfigs(config));

        (uint128 fixedUsdSet, ) = feeLib.dstConfigs(DST_EID);
        assertEq(fixedUsdSet, FIXED_USD);
    }

    function testSetDstConfigsRevertInvalid() public {
        IFdcDVNFeeLib.DstConfig memory config = _config();

        vm.expectRevert(IFdcDVNFeeLib.InvalidConfig.selector);
        feeLib.setDstConfigs(_eids(0), _dstConfigs(config));

        // A zero fixedUsd would quote at bare modelled gas cost, and is also
        // how an unconfigured destination is detected.
        config = _config();
        config.fixedUsd = 0;
        vm.expectRevert(IFdcDVNFeeLib.InvalidConfig.selector);
        feeLib.setDstConfigs(_eids(DST_EID), _dstConfigs(config));
    }

    function testSetDstConfigsRevertNonOwner() public {
        vm.prank(address(0xBEEF));
        vm.expectRevert(
            abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(0xBEEF))
        );
        feeLib.setDstConfigs(_eids(DST_EID), _dstConfigs(_config()));
    }

    function testRemoveDstConfigsDeletes() public {
        vm.expectEmit(true, true, true, true);
        emit IFdcDVNFeeLib.DstConfigRemoved(DST_EID);
        feeLib.removeDstConfigs(_eids(DST_EID));

        (uint128 fixedUsdDeleted, ) = feeLib.dstConfigs(DST_EID);
        assertEq(fixedUsdDeleted, 0, "config not deleted");

        vm.expectRevert(
            abi.encodeWithSelector(IFdcDVNFeeLib.UnknownDst.selector, DST_EID)
        );
        feeLib.getFee(DST_EID, 2, address(0), "");
    }

    function testRemoveDstConfigsRevertUnknown() public {
        vm.expectRevert(
            abi.encodeWithSelector(IFdcDVNFeeLib.UnknownDst.selector, uint32(1))
        );
        feeLib.removeDstConfigs(_eids(1));
    }

    function testRemoveDstConfigsRevertNonOwner() public {
        vm.prank(address(0xBEEF));
        vm.expectRevert(
            abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(0xBEEF))
        );
        feeLib.removeDstConfigs(_eids(DST_EID));
    }

    function testSetDstConfigsWritesEveryBatchEntry() public {
        uint32[] memory eids = new uint32[](2);
        eids[0] = DST_EID;
        eids[1] = 40999;
        IFdcDVNFeeLib.DstConfig[] memory configs = new IFdcDVNFeeLib.DstConfig[](2);
        configs[0] = IFdcDVNFeeLib.DstConfig({fixedUsd: FIXED_USD * 2, minFeeWei: 0});
        configs[1] = IFdcDVNFeeLib.DstConfig({fixedUsd: FIXED_USD, minFeeWei: 7});

        vm.expectEmit(true, true, true, true);
        emit IFdcDVNFeeLib.DstConfigSet(eids[0], configs[0]);
        vm.expectEmit(true, true, true, true);
        emit IFdcDVNFeeLib.DstConfigSet(eids[1], configs[1]);
        feeLib.setDstConfigs(eids, configs);

        (uint128 updated, ) = feeLib.dstConfigs(DST_EID);
        (, uint128 floor) = feeLib.dstConfigs(40999);
        assertEq(updated, FIXED_USD * 2, "first entry not updated");
        assertEq(floor, 7, "second entry not written");
        assertEq(feeLib.getConfiguredDstEids().length, 2, "both eids must be tracked");
    }

    function testSetDstConfigsRevertLengthMismatch() public {
        uint32[] memory twoEids = new uint32[](2);
        twoEids[0] = DST_EID;
        twoEids[1] = 40999;
        IFdcDVNFeeLib.DstConfig[] memory twoConfigs = new IFdcDVNFeeLib.DstConfig[](2);
        twoConfigs[0] = _config();
        twoConfigs[1] = _config();

        vm.expectRevert(IFdcDVNFeeLib.LengthMismatch.selector);
        feeLib.setDstConfigs(twoEids, _dstConfigs(_config()));

        // The surplus direction is the one only a length check catches: the
        // loop is bounded by the eids, so an extra config would be dropped.
        vm.expectRevert(IFdcDVNFeeLib.LengthMismatch.selector);
        feeLib.setDstConfigs(_eids(DST_EID), twoConfigs);
    }

    function testSetDstConfigsRevertsWholeBatchOnOneBadEntry() public {
        uint32[] memory eids = new uint32[](2);
        eids[0] = 40999;
        eids[1] = DST_EID;
        IFdcDVNFeeLib.DstConfig[] memory configs = new IFdcDVNFeeLib.DstConfig[](2);
        configs[0] = _config();
        configs[1] = IFdcDVNFeeLib.DstConfig({fixedUsd: 0, minFeeWei: 0});

        vm.expectRevert(IFdcDVNFeeLib.InvalidConfig.selector);
        feeLib.setDstConfigs(eids, configs);

        (uint128 fixedUsd, ) = feeLib.dstConfigs(40999);
        assertEq(fixedUsd, 0, "the valid entry must not survive the revert");
    }

    function testRemoveDstConfigsDeletesEveryBatchEntry() public {
        feeLib.setDstConfigs(_eids(40999), _dstConfigs(_config()));
        uint32[] memory eids = new uint32[](2);
        eids[0] = DST_EID;
        eids[1] = 40999;

        feeLib.removeDstConfigs(eids);

        assertEq(feeLib.getConfiguredDstEids().length, 0, "both eids must be gone");
    }

    function testRemoveDstConfigsRevertsWholeBatchOnUnpriced() public {
        uint32[] memory eids = new uint32[](2);
        eids[0] = DST_EID;
        eids[1] = 40999;

        vm.expectRevert(
            abi.encodeWithSelector(IFdcDVNFeeLib.UnknownDst.selector, uint32(40999))
        );
        feeLib.removeDstConfigs(eids);

        (uint128 fixedUsd, ) = feeLib.dstConfigs(DST_EID);
        assertEq(fixedUsd, FIXED_USD, "the removable entry must survive the revert");
    }

    function testConfiguredDstEidsMirrorTheConfigs() public {
        // The enumerable set is what answers "which destinations do we
        // support" on-chain, so it must track set and remove exactly, and an
        // upsert must not duplicate.
        uint32[] memory eids = feeLib.getConfiguredDstEids();
        assertEq(eids.length, 1, "setUp configures exactly one destination");
        assertEq(eids[0], DST_EID, "the configured eid is missing");

        feeLib.setDstConfigs(_eids(DST_EID), _dstConfigs(_config()));
        feeLib.setDstConfigs(_eids(40999), _dstConfigs(_config()));
        eids = feeLib.getConfiguredDstEids();
        assertEq(eids.length, 2, "upsert duplicated, or the add was missed");

        feeLib.removeDstConfigs(_eids(DST_EID));
        eids = feeLib.getConfiguredDstEids();
        assertEq(eids.length, 1, "remove did not shrink the set");
        assertEq(eids[0], 40999, "the wrong eid was removed");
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

    // ── getFee: formula ───────────────────────────────────────────────────────

    function testGetFeeMatchesFormula() public view {
        uint256 fee = feeLib.getFee(DST_EID, 2, address(0xABCD), "");
        assertEq(fee, _expectedFee(SRC_NATIVE_USD));
        // Worked example so the formula can't silently drift:
        // verify = (8000*12 + 450000) * 0.25 gwei * 296000 = 40.404e18
        // root   = (5000*12 + 500000) * 0.25 gwei * 296000 = 41.44e18
        // fixed  = $0.30 / $0.0067 = 44.776119... FLR
        assertEq(fee, 126620119402985074627, "worked example drifted");
    }

    function testGetFeeFloorsTheGasLegsAtMinFeeWei() public {
        // The floor guards the summed gas legs and the USD margin rides on
        // top, so the margin is never absorbed into covering gas. From the
        // worked example: verify 40.404e18 + root 41.44e18 gas legs.
        uint256 computed = feeLib.getFee(DST_EID, 2, address(0), "");
        uint256 gasLegs = 40_404_000_000_000_000_000 + 41_440_000_000_000_000_000;
        uint256 usdTerm = computed - gasLegs;

        uint128 floor = 1000e18;
        feeLib.setDstConfigs(
            _eids(DST_EID),
            _dstConfigs(IFdcDVNFeeLib.DstConfig({fixedUsd: FIXED_USD, minFeeWei: floor}))
        );
        assertEq(
            feeLib.getFee(DST_EID, 2, address(0), ""),
            floor + usdTerm,
            "the floor must replace the gas legs and keep the margin on top"
        );

        // A floor below the gas legs changes nothing.
        feeLib.setDstConfigs(
            _eids(DST_EID),
            _dstConfigs(IFdcDVNFeeLib.DstConfig({fixedUsd: FIXED_USD, minFeeWei: 1}))
        );
        assertEq(feeLib.getFee(DST_EID, 2, address(0), ""), computed, "a floor below the gas legs must not bind");
    }

    function testSetDstConfigsStoresTheFloor() public {
        feeLib.setDstConfigs(
            _eids(DST_EID),
            _dstConfigs(IFdcDVNFeeLib.DstConfig({fixedUsd: FIXED_USD, minFeeWei: 7e18}))
        );
        (uint128 fixedUsd, uint128 minFeeWei) = feeLib.dstConfigs(DST_EID);
        assertEq(fixedUsd, FIXED_USD, "fixedUsd lost beside the floor");
        assertEq(minFeeWei, 7e18, "the floor was not stored");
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
                (DST_EID, uint256(VERIFY_CALL_DATA_SIZE), uint256(VERIFY_GAS_UNITS))
            )
        );
        vm.expectCall(
            address(priceFeed),
            abi.encodeCall(
                MockLayerZeroPriceFeed.estimateFeeByEid,
                (DST_EID, uint256(ROOT_RELAY_CALL_DATA_SIZE), uint256(ROOT_RELAY_GAS_UNITS))
            )
        );

        assertEq(
            feeLib.getFee(DST_EID, 2, address(0), ""),
            _verifyFee() + _rootRelayFee() + 2 * 1e15 + _fixedTerm(SRC_NATIVE_USD, 18),
            "per-call overhead not paid twice"
        );
    }

    function testGetFeeScalesWithNativeDecimals() public {
        // srcNativeDecimals scales only the fixed term; the gas legs already
        // arrive in source native.
        uint256 gasFee = _verifyFee() + _rootRelayFee();

        FdcDVNFeeLib six = _freshLib(6);
        assertEq(
            six.getFee(DST_EID, 2, address(0), ""),
            gasFee + _fixedTerm(SRC_NATIVE_USD, 6)
        );
        FdcDVNFeeLib many = _freshLib(36);
        assertEq(
            many.getFee(DST_EID, 2, address(0), ""),
            gasFee + _fixedTerm(SRC_NATIVE_USD, 36)
        );
        FdcDVNFeeLib one = _freshLib(1);
        assertEq(
            one.getFee(DST_EID, 2, address(0), ""),
            gasFee + _fixedTerm(SRC_NATIVE_USD, 1)
        );
    }

    function testGetFeeIgnoresUnusedArgs() public view {
        // Sender does not affect the quote, and neither does the confirmation
        // count below FDC's ceiling; options and an over-ceiling count affect it
        // only by being rejected.
        uint256 fee = feeLib.getFee(DST_EID, 2, address(0xABCD), "");
        assertEq(feeLib.getFee(DST_EID, 99, address(0), ""), fee);
        assertEq(feeLib.getFee(DST_EID, type(uint16).max, address(0), ""), fee);
    }

    function testGetFeeRevertConfirmationsAboveFdcMax() public {
        // Quoted directly rather than through the DVN, which applies the same
        // bound first: the lib owes a caller reaching it straight the same answer.
        uint64 tooMany = uint64(type(uint16).max) + 1;
        vm.expectRevert(
            abi.encodeWithSelector(IFdcDVNFeeLib.ConfirmationsExceedFdcMax.selector, tooMany)
        );
        feeLib.getFee(DST_EID, tooMany, address(0), "");
    }

    function testGetFeeRevertWithOptions() public {
        // LayerZero routes options by DVN index, so a non-empty value means one
        // reached this position - not that it was addressed to this DVN by
        // identity. No option type is supported, so it must fail loudly rather
        // than be charged for and discarded — matching the reference fee lib.
        vm.expectRevert(IFdcDVNFeeLib.UnsupportedOptions.selector);
        feeLib.getFee(DST_EID, 2, address(0), "opts");
    }

    function testGetFeeFixedTermRoundsUp() public {
        // $0.30 / $0.014 is not integral; the quote must round up.
        uint128 awkwardUsd = 0.014e20;
        priceFeed.setNativePriceUSD(awkwardUsd);
        assertEq(feeLib.getFee(DST_EID, 2, address(0), ""), _expectedFee(awkwardUsd));
        uint256 floorTerm =
            (uint256(FIXED_USD) * 1e20 * 1e18) / (uint256(1e18) * awkwardUsd);
        assertEq(
            _fixedTerm(awkwardUsd, 18), floorTerm + 1, "test premise: division must not be exact"
        );
    }

    // ── getFee: fail-closed guards ────────────────────────────────────────────

    function testGetFeeRevertUnknownDst() public {
        vm.expectRevert(
            abi.encodeWithSelector(IFdcDVNFeeLib.UnknownDst.selector, uint32(1))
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

    function testGetFeeRevertZeroRatioDenominator() public {
        priceFeed.setReturnZeroDenominator(true);
        vm.expectRevert(
            abi.encodeWithSelector(IFdcDVNFeeLib.InvalidGasQuote.selector, DST_EID)
        );
        feeLib.getFee(DST_EID, 2, address(0), "");
    }

    function testGetFeeRevertZeroSrcUsd() public {
        // No timestamp exists on the PriceFeed's USD price, so a zero - an
        // updater that never set one - is the only detectable failure.
        priceFeed.setNativePriceUSD(0);
        vm.expectRevert(IFdcDVNFeeLib.InvalidSrcUsdPrice.selector);
        feeLib.getFee(DST_EID, 2, address(0), "");
    }

    function testGetFeeSkipsRootRelayForTheFdcHomeDestination() public {
        // The home chain's canonical Relay already holds the FDC root, so there
        // is no mirror to push to and nothing to charge for.
        priceFeed.setPrice(HOME_EID, PRICE_RATIO, GAS_PRICE, GAS_PER_BYTE);
        feeLib.setDstConfigs(_eids(HOME_EID), _dstConfigs(_config()));

        assertEq(
            feeLib.getFee(HOME_EID, 2, address(0), ""),
            _verifyFee() + _fixedTerm(SRC_NATIVE_USD, 18),
            "root relay charged to the FDC home destination"
        );
        // Same inputs elsewhere do pay it, so the skip is the only difference.
        assertEq(
            feeLib.getFee(DST_EID, 2, address(0), "") - feeLib.getFee(HOME_EID, 2, address(0), ""),
            _rootRelayFee(),
            "the two destinations should differ by exactly the root relay leg"
        );
    }

    function testGetFeeChargesRootRelayToANonHomeFlareFamilyDestination() public {
        // Coston2 is the home chain here, so Flare mainnet is charged like any
        // other mirror destination. A hardcoded Flare-only skip got this wrong:
        // whether a relay happens depends on which FDC this deployment reads,
        // not on the destination being a Flare-family chain.
        uint32 flareMainnetEid = 30295;
        priceFeed.setPrice(flareMainnetEid, PRICE_RATIO, GAS_PRICE, GAS_PER_BYTE);
        feeLib.setDstConfigs(_eids(flareMainnetEid), _dstConfigs(_config()));

        assertEq(
            feeLib.getFee(flareMainnetEid, 2, address(0), ""),
            _verifyFee() + _rootRelayFee() + _fixedTerm(SRC_NATIVE_USD, 18),
            "a non-home destination must pay the root relay leg"
        );
    }

    function testZeroFdcHomeEidExemptsNoDestination() public {
        // Documented behavior with no coverage until now: zero means "no
        // destination is exempt", not "every destination is". A guard reading
        // `fdcHomeEid != 0 && _dstEid != fdcHomeEid` would skip the leg for
        // everything and no other test would notice.
        IIFdcDVNFeeLib.FeeLibConfig memory config = _initConfig();
        config.fdcHomeEid = 0;
        FdcDVNFeeLib lib = FdcDVNFeeLib(
            address(new FdcDVNFeeLibProxy(address(new FdcDVNFeeLib()), address(this), config))
        );
        lib.setDstConfigs(_eids(DST_EID), _dstConfigs(_config()));

        assertEq(
            lib.getFee(DST_EID, 2, address(0), ""),
            _verifyFee() + _rootRelayFee() + _fixedTerm(SRC_NATIVE_USD, 18),
            "a zero home eid must leave every destination paying the root relay"
        );
    }

    function testFdcHomeEidIsTheConfiguredValue() public view {
        // Reading it back from the contract would be a tautology; this is the
        // value the fixture initialized it with.
        assertEq(feeLib.fdcHomeEid(), HOME_EID, "fdcHomeEid should come from the config");
    }

    function testGetFeeIsInvariantToTheDenominatorScale() public {
        // priceRatio and nativeTokenPriceUSD are both defined against the
        // PriceFeed's denominator, which is owner-settable. Rescaling all three
        // together describes identical prices, so the quote must not move. A
        // fee lib that hardcoded 1e20 instead of reading the returned value
        // would double the fixed term here.
        uint256 before = feeLib.getFee(DST_EID, 2, address(0), "");

        priceFeed.setPriceRatioDenominator(0.5e20);
        priceFeed.setPrice(DST_EID, PRICE_RATIO / 2, GAS_PRICE, GAS_PER_BYTE);
        priceFeed.setNativePriceUSD(SRC_NATIVE_USD / 2);

        assertEq(
            feeLib.getFee(DST_EID, 2, address(0), ""),
            before,
            "quote moved under a consistent rescale"
        );
    }


    function testGetFeeRevertZeroVerifyLegOnly() public {
        // The root-relay leg still quotes; only the verify estimate is zeroed.
        // Round 5 asserted both directions and the round-6 rewrite kept one.
        priceFeed.setZeroFeeForGas(VERIFY_GAS_UNITS);
        vm.expectRevert(
            abi.encodeWithSelector(IFdcDVNFeeLib.InvalidGasQuote.selector, DST_EID)
        );
        feeLib.getFee(DST_EID, 2, address(0), "");
    }

    function testGetFeeRevertZeroVerifyLegOnlyForHomeDestination() public {
        // On the home branch the root-relay leg is skipped, so the verify guard
        // is the only gas guard on the path.
        uint32 flareEid = HOME_EID;
        feeLib.setDstConfigs(_eids(flareEid), _dstConfigs(_config()));
        // No PriceFeed entry for this eid at all: gasPriceInUnit defaults to 0.
        vm.expectRevert(
            abi.encodeWithSelector(IFdcDVNFeeLib.InvalidGasQuote.selector, flareEid)
        );
        feeLib.getFee(flareEid, 2, address(0), "");
    }

    function testGetFeeRevertZeroPriceRatio() public {
        // Reachable with a nonzero fee: the OP-stack model prices the L1 leg
        // from Ethereum's entry while returning the destination's own ratio.
        // Zeroed on the verify leg only, or the root leg's guard would catch it.
        priceFeed.setZeroRatioForGas(VERIFY_GAS_UNITS);
        vm.expectRevert(
            abi.encodeWithSelector(IFdcDVNFeeLib.InvalidGasQuote.selector, DST_EID)
        );
        feeLib.getFee(DST_EID, 2, address(0), "");
    }

    function testGetFeeRevertZeroRootRelayRatioOnly() public {
        // The verify leg's ratio is fine; only the root-relay estimate's is zero.
        priceFeed.setZeroRatioForGas(ROOT_RELAY_GAS_UNITS);
        vm.expectRevert(
            abi.encodeWithSelector(IFdcDVNFeeLib.InvalidGasQuote.selector, DST_EID)
        );
        feeLib.getFee(DST_EID, 2, address(0), "");
    }

    function testGetFeeRevertZeroRootRelayLegOnly() public {
        // The verify leg still quotes; only the root relay estimate is zeroed.
        priceFeed.setZeroFeeForGas(ROOT_RELAY_GAS_UNITS);
        vm.expectRevert(
            abi.encodeWithSelector(IFdcDVNFeeLib.InvalidGasQuote.selector, DST_EID)
        );
        feeLib.getFee(DST_EID, 2, address(0), "");
    }

    // ── Gas inputs ────────────────────────────────────────────────────────────

    function testSetVerifyGasStoresAndEmits() public {
        vm.expectEmit(true, true, true, true);
        emit IFdcDVNFeeLib.VerifyGasSet(600_000, 9_000);
        feeLib.setVerifyGas(600_000, 9_000);
        assertEq(feeLib.verifyGasUnits(), 600_000);
        assertEq(feeLib.verifyCallDataSize(), 9_000);
    }

    function testSetRootRelayGasStoresAndEmits() public {
        vm.expectEmit(true, true, true, true);
        emit IFdcDVNFeeLib.RootRelayGasSet(700_000, 6_000);
        feeLib.setRootRelayGas(700_000, 6_000);
        assertEq(feeLib.rootRelayGasUnits(), 700_000);
        assertEq(feeLib.rootRelayCallDataSize(), 6_000);
    }

    function testGasSettersRevertZero() public {
        vm.expectRevert(IFdcDVNFeeLib.InvalidConfig.selector);
        feeLib.setVerifyGas(0, VERIFY_CALL_DATA_SIZE);
        vm.expectRevert(IFdcDVNFeeLib.InvalidConfig.selector);
        feeLib.setVerifyGas(VERIFY_GAS_UNITS, 0);
        vm.expectRevert(IFdcDVNFeeLib.InvalidConfig.selector);
        feeLib.setRootRelayGas(0, ROOT_RELAY_CALL_DATA_SIZE);
        vm.expectRevert(IFdcDVNFeeLib.InvalidConfig.selector);
        feeLib.setRootRelayGas(ROOT_RELAY_GAS_UNITS, 0);
    }

    function testGasSettersRevertNonOwner() public {
        bytes memory err =
            abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(0xBEEF));
        vm.prank(address(0xBEEF));
        vm.expectRevert(err);
        feeLib.setVerifyGas(600_000, 9_000);
        vm.prank(address(0xBEEF));
        vm.expectRevert(err);
        feeLib.setRootRelayGas(700_000, 6_000);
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
                    // getFee never asks the Endpoint.
                    address(new FdcVerifierDVN(address(0xE1D))),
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
            IFdcDVNFeeLib.DstConfig({fixedUsd: FIXED_USD, minFeeWei: 0});
    }

    // Single-entry batches; the batch setters take arrays.
    function _eids(uint32 _eid) internal pure returns (uint32[] memory eids) {
        eids = new uint32[](1);
        eids[0] = _eid;
    }

    function _dstConfigs(
        IFdcDVNFeeLib.DstConfig memory _dstConfig
    ) internal pure returns (IFdcDVNFeeLib.DstConfig[] memory dstConfigs) {
        dstConfigs = new IFdcDVNFeeLib.DstConfig[](1);
        dstConfigs[0] = _dstConfig;
    }

    // A fresh proxy with the default wiring but custom native decimals.
    function _freshLib(uint8 _decimals) internal returns (FdcDVNFeeLib) {
        IIFdcDVNFeeLib.FeeLibConfig memory config = _initConfig();
        config.srcNativeDecimals = _decimals;
        FdcDVNFeeLib lib = FdcDVNFeeLib(
            address(new FdcDVNFeeLibProxy(address(new FdcDVNFeeLib()), address(this), config))
        );
        lib.setDstConfigs(_eids(DST_EID), _dstConfigs(_config()));
        return lib;
    }

    function _initConfig() internal view returns (IIFdcDVNFeeLib.FeeLibConfig memory) {
        return
            IIFdcDVNFeeLib.FeeLibConfig({
                srcNativeDecimals: 18,
                priceFeed: address(priceFeed),
                verifyGasUnits: VERIFY_GAS_UNITS,
                verifyCallDataSize: VERIFY_CALL_DATA_SIZE,
                rootRelayGasUnits: ROOT_RELAY_GAS_UNITS,
                rootRelayCallDataSize: ROOT_RELAY_CALL_DATA_SIZE,
                fdcHomeEid: HOME_EID
            });
    }

    // Mirrors MockLayerZeroPriceFeed's math (itself the pinned PriceFeed
    // default model) for the verifyPacket transaction.
    function _verifyFee() internal pure returns (uint256) {
        return _gasFee(VERIFY_CALL_DATA_SIZE, VERIFY_GAS_UNITS);
    }

    // Same, for relaying one FDC Merkle root to the destination mirror Relay.
    function _rootRelayFee() internal pure returns (uint256) {
        return _gasFee(ROOT_RELAY_CALL_DATA_SIZE, ROOT_RELAY_GAS_UNITS);
    }

    function _gasFee(uint32 _callDataSize, uint64 _gasUnits) internal pure returns (uint256) {
        uint256 remoteFee = (uint256(_callDataSize) * GAS_PER_BYTE + _gasUnits) * GAS_PRICE;
        return (remoteFee * PRICE_RATIO) / 1e20;
    }

    // fixedUsd (1e18) -> source native wei, undoing the PriceFeed's 1e20 scale.
    function _fixedTerm(uint128 _srcNativeUsd, uint8 _decimals) internal pure returns (uint256) {
        return Math.mulDiv(
            FIXED_USD,
            uint256(1e20) * (10 ** _decimals),
            uint256(1e18) * _srcNativeUsd,
            Math.Rounding.Ceil
        );
    }

    function _expectedFee(uint128 _srcNativeUsd) internal pure returns (uint256) {
        return _verifyFee() + _rootRelayFee() + _fixedTerm(_srcNativeUsd, 18);
    }

    function _implementation(address _proxy) internal view returns (address) {
        // ERC-1967 implementation slot.
        bytes32 slot = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;
        return address(uint160(uint256(vm.load(_proxy, slot))));
    }

}
