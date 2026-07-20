// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {Test, stdError} from "forge-std/Test.sol";

import {FdcDVNFeeLib} from "../contracts/implementation/FdcDVNFeeLib.sol";
import {FdcVerifierDVN} from "../contracts/implementation/FdcVerifierDVN.sol";
import {FdcVerifierDVNProxy} from "../contracts/implementation/FdcVerifierDVNProxy.sol";
import {IFdcDVNFeeLib} from "../contracts/userInterfaces/IFdcDVNFeeLib.sol";
import {IFlareContractRegistry} from "flare-periphery/src/flare/IFlareContractRegistry.sol";
import {IFtsoV2} from "../contracts/userInterfaces/IFtsoV2.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {MockFtsoV2Payable} from "./utils/MockFtsoV2Payable.sol";
import {MockRelay} from "./utils/MockRelay.sol";
import {MockReceiveUln302} from "./utils/MockReceiveUln302.sol";

contract FdcDVNFeeLibTest is Test {
    // Destination under test (Sepolia-like: expensive dst native).
    uint32 private constant DST_EID = 40161;

    // Default pricing config: 450k gas, 1.5x margin, $0.10 floor, 1h staleness.
    uint64 private constant GAS_UNITS = 450_000;
    uint16 private constant MULTIPLIER_BPS = 15_000;
    uint128 private constant FLOOR_USD = 0.1e18;
    uint32 private constant MAX_PRICE_AGE = 3600;

    // Pushed prices: dst gas 5 gwei, dst native $2000 (ETH), src native $0.015 (C2FLR).
    uint128 private constant GAS_PRICE = 5 gwei;
    uint128 private constant DST_USD = 2000e18;
    uint128 private constant SRC_USD = 0.015e18;

    address private constant UPDATER = address(0x0BD);

    // FTSO plumbing (Flare ContractRegistry address is a chain-wide constant).
    address private constant REGISTRY = 0xaD67FE66660Fb8dFE9d6b1b4240d8650e30F6019;
    address private constant FTSO = address(0xF750);
    bytes21 private constant SRC_FEED_ID = bytes21(bytes22(0x01464c522f5553440000000000000000000000000000));
    bytes21 private constant DST_FEED_ID = bytes21(bytes22(0x014554482f5553440000000000000000000000000000));

    FdcDVNFeeLib private feeLib;

    function setUp() public {
        // Start at a realistic timestamp so age arithmetic behaves.
        vm.warp(1_000_000);

        feeLib = new FdcDVNFeeLib(address(this), 18);
        feeLib.addUpdaters(_one(UPDATER));
        feeLib.setDstConfig(DST_EID, _config());

        vm.startPrank(UPDATER);
        feeLib.setGasPrice(DST_EID, GAS_PRICE, _now());
        feeLib.setDstNativeUsd(DST_EID, DST_USD, _now());
        feeLib.setSrcNativeUsd(SRC_USD, _now());
        vm.stopPrank();
    }

    // ── Constructor / ownership ───────────────────────────────────────────────

    function testConstructorSetsOwner() public view {
        assertEq(feeLib.owner(), address(this));
    }

    function testConstructorRevertZeroOwner() public {
        vm.expectRevert(
            abi.encodeWithSelector(Ownable.OwnableInvalidOwner.selector, address(0))
        );
        new FdcDVNFeeLib(address(0), 18);
    }

    function testConstructorSetsSrcNativeDecimals() public {
        FdcDVNFeeLib lib = new FdcDVNFeeLib(address(this), 8);
        assertEq(lib.srcNativeDecimals(), 8);
    }

    function testConstructorRevertBadSrcDecimals() public {
        vm.expectRevert(IFdcDVNFeeLib.InvalidDecimals.selector);
        new FdcDVNFeeLib(address(this), 0);

        vm.expectRevert(IFdcDVNFeeLib.InvalidDecimals.selector);
        new FdcDVNFeeLib(address(this), 37);
    }

    function testRenounceOwnershipDisabled() public {
        vm.expectRevert(IFdcDVNFeeLib.RenounceDisabled.selector);
        feeLib.renounceOwnership();
        assertEq(feeLib.owner(), address(this), "owner orphaned");
    }

    function testRenounceOwnershipDisabledForNonOwner() public {
        vm.prank(address(0xBEEF));
        vm.expectRevert(IFdcDVNFeeLib.RenounceDisabled.selector);
        feeLib.renounceOwnership();
    }

    // ── Destination config administration ─────────────────────────────────────

    function testSetDstConfigStoresAndEmits() public {
        IFdcDVNFeeLib.DstConfig memory config = _config();
        config.gasUnits = 500_000;

        vm.expectEmit(true, true, true, true);
        emit IFdcDVNFeeLib.DstConfigSet(DST_EID, config);
        feeLib.setDstConfig(DST_EID, config);

        (, uint64 gasUnits, , , , , ) = feeLib.dstConfigs(DST_EID);
        assertEq(gasUnits, 500_000);
    }

    function testSetDstConfigRevertNonOwner() public {
        vm.prank(address(0xBEEF));
        vm.expectRevert(
            abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(0xBEEF))
        );
        feeLib.setDstConfig(DST_EID, _config());
    }

    function testSetDstConfigRevertInvalid() public {
        IFdcDVNFeeLib.DstConfig memory config = _config();

        vm.expectRevert(IFdcDVNFeeLib.InvalidConfig.selector);
        feeLib.setDstConfig(0, config);

        config.gasUnits = 0;
        vm.expectRevert(IFdcDVNFeeLib.InvalidConfig.selector);
        feeLib.setDstConfig(DST_EID, config);

        config = _config();
        config.multiplierBps = 0;
        vm.expectRevert(IFdcDVNFeeLib.InvalidConfig.selector);
        feeLib.setDstConfig(DST_EID, config);

        // A sub-1x multiplier (a discount) is also rejected.
        config = _config();
        config.multiplierBps = 9_999;
        vm.expectRevert(IFdcDVNFeeLib.InvalidConfig.selector);
        feeLib.setDstConfig(DST_EID, config);

        config = _config();
        config.maxPriceAge = 0;
        vm.expectRevert(IFdcDVNFeeLib.InvalidConfig.selector);
        feeLib.setDstConfig(DST_EID, config);
    }

    function testSetDstConfigAcceptsUnitMultiplier() public {
        // Exactly 1x (10000 bps) is the minimum accepted margin.
        IFdcDVNFeeLib.DstConfig memory config = _config();
        config.multiplierBps = 10_000;
        feeLib.setDstConfig(DST_EID, config);

        (, , uint16 multiplierBps, , , , ) = feeLib.dstConfigs(DST_EID);
        assertEq(multiplierBps, 10_000);
    }

    function testRemoveDstConfigDeletesConfigAndPrices() public {
        vm.expectEmit(true, true, true, true);
        emit IFdcDVNFeeLib.DstConfigRemoved(DST_EID);
        feeLib.removeDstConfig(DST_EID);

        (, uint64 gasUnits, , , , , ) = feeLib.dstConfigs(DST_EID);
        assertEq(gasUnits, 0, "config not deleted");
        (uint128 gasPriceWei, , , ) = feeLib.dstPrices(DST_EID);
        assertEq(gasPriceWei, 0, "prices not deleted");

        vm.expectRevert(
            abi.encodeWithSelector(IFdcDVNFeeLib.UnknownDestination.selector, DST_EID)
        );
        feeLib.getFee(DST_EID, 0, address(0), "");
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

    // ── Updater administration ────────────────────────────────────────────────

    function testAddRemoveUpdaters() public {
        address newUpdater = address(0xB07);
        vm.expectEmit(true, true, true, true);
        emit IFdcDVNFeeLib.UpdaterAdded(newUpdater);
        feeLib.addUpdaters(_one(newUpdater));
        assertTrue(feeLib.isUpdater(newUpdater), "not allowlisted");
        assertEq(feeLib.getUpdaters().length, 2, "expected setUp updater + new");

        vm.expectRevert(abi.encodeWithSelector(IFdcDVNFeeLib.UpdaterAlreadyAdded.selector, newUpdater));
        feeLib.addUpdaters(_one(newUpdater));

        vm.expectEmit(true, true, true, true);
        emit IFdcDVNFeeLib.UpdaterRemoved(newUpdater);
        feeLib.removeUpdaters(_one(newUpdater));
        assertFalse(feeLib.isUpdater(newUpdater), "still allowlisted");
        assertTrue(feeLib.isUpdater(UPDATER), "setUp updater dropped");
        assertEq(feeLib.getUpdaters().length, 1, "expected only setUp updater");

        vm.expectRevert(abi.encodeWithSelector(IFdcDVNFeeLib.NotUpdater.selector, newUpdater));
        feeLib.removeUpdaters(_one(newUpdater));
    }

    function testAddUpdatersRevertZeroAddress() public {
        vm.expectRevert(IFdcDVNFeeLib.ZeroAddress.selector);
        feeLib.addUpdaters(_one(address(0)));
    }

    function testUpdatersSetAddRemoveMiddle() public {
        // Fresh lib so enumeration starts empty, independent of setUp.
        FdcDVNFeeLib lib = new FdcDVNFeeLib(address(this), 18);
        address a = makeAddr("updaterA");
        address b = makeAddr("updaterB");
        address c = makeAddr("updaterC");
        address[] memory three = new address[](3);
        three[0] = a;
        three[1] = b;
        three[2] = c;
        lib.addUpdaters(three);
        assertEq(lib.getUpdaters().length, 3, "expected 3 updaters");

        // Remove the middle one (swap-and-pop); the others remain and
        // enumeration stays correct regardless of order.
        lib.removeUpdaters(_one(b));
        assertTrue(lib.isUpdater(a), "a dropped");
        assertFalse(lib.isUpdater(b), "b not removed");
        assertTrue(lib.isUpdater(c), "c dropped");

        address[] memory remaining = lib.getUpdaters();
        assertEq(remaining.length, 2, "expected 2 after removal");
        bool hasA = remaining[0] == a || remaining[1] == a;
        bool hasC = remaining[0] == c || remaining[1] == c;
        assertTrue(hasA && hasC, "remaining set should be {a, c}");
    }

    function testAddUpdatersRevertNonOwner() public {
        vm.prank(address(0xBEEF));
        vm.expectRevert(
            abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(0xBEEF))
        );
        feeLib.addUpdaters(_one(address(0xB07)));
    }

    function testRemoveUpdatersRevertNonOwner() public {
        vm.prank(address(0xBEEF));
        vm.expectRevert(
            abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(0xBEEF))
        );
        feeLib.removeUpdaters(_one(UPDATER));
    }

    function testAddUpdatersBatchIsAtomic() public {
        FdcDVNFeeLib lib = new FdcDVNFeeLib(address(this), 18);
        address a = makeAddr("updaterA");
        address[] memory dup = new address[](2);
        dup[0] = a;
        dup[1] = a; // duplicate: the second entry reverts the whole batch

        vm.expectRevert(abi.encodeWithSelector(IFdcDVNFeeLib.UpdaterAlreadyAdded.selector, a));
        lib.addUpdaters(dup);

        // Atomic: the first (valid) entry is rolled back with the revert.
        assertFalse(lib.isUpdater(a), "batch was not atomic");
        assertEq(lib.getUpdaters().length, 0, "set not empty after reverted batch");
    }

    // ── Price pushes ──────────────────────────────────────────────────────────

    function testSetGasPriceStoresAndEmits() public {
        uint64 observedAt = _tick();
        vm.expectEmit(true, true, true, true);
        emit IFdcDVNFeeLib.GasPriceSet(DST_EID, 7 gwei, observedAt);
        vm.prank(UPDATER);
        feeLib.setGasPrice(DST_EID, 7 gwei, observedAt);

        (uint128 gasPriceWei, uint64 gasPriceObservedAt, , ) = feeLib.dstPrices(DST_EID);
        assertEq(gasPriceWei, 7 gwei);
        assertEq(gasPriceObservedAt, observedAt);
    }

    function testSetGasPriceRevertNotUpdater() public {
        vm.expectRevert(IFdcDVNFeeLib.OnlyUpdater.selector);
        feeLib.setGasPrice(DST_EID, 7 gwei, _now());
    }

    function testSetGasPriceRevertUnknownDestination() public {
        vm.prank(UPDATER);
        vm.expectRevert(
            abi.encodeWithSelector(IFdcDVNFeeLib.UnknownDestination.selector, uint32(1))
        );
        feeLib.setGasPrice(1, 7 gwei, _now());
    }

    function testSetGasPriceRevertZero() public {
        vm.prank(UPDATER);
        vm.expectRevert(IFdcDVNFeeLib.InvalidPrice.selector);
        feeLib.setGasPrice(DST_EID, 0, _now());
    }

    function testSetGasPriceRevertFutureObservation() public {
        vm.prank(UPDATER);
        vm.expectRevert(IFdcDVNFeeLib.FutureObservation.selector);
        feeLib.setGasPrice(DST_EID, 7 gwei, _now() + 1);
    }

    function testSetGasPriceRevertStaleObservation() public {
        // Fail fast: an observation already older than maxPriceAge would only
        // ever produce stale quotes, so the push itself is rejected.
        vm.warp(vm.getBlockTimestamp() + 10 * MAX_PRICE_AGE);
        vm.prank(UPDATER);
        vm.expectRevert(IFdcDVNFeeLib.StaleObservation.selector);
        feeLib.setGasPrice(DST_EID, 7 gwei, _now() - MAX_PRICE_AGE - 1);
    }

    function testSetGasPriceRevertNonMonotonicObservation() public {
        // A delayed or reordered push (e.g. a second updater key whose older
        // observation lands after a newer one) can never overwrite forward
        // progress: equal and older observations are both rejected.
        uint64 observedAt = _tick();
        vm.warp(vm.getBlockTimestamp() + 100);
        vm.startPrank(UPDATER);
        feeLib.setGasPrice(DST_EID, 7 gwei, observedAt);

        vm.expectRevert(IFdcDVNFeeLib.NonMonotonicObservation.selector);
        feeLib.setGasPrice(DST_EID, 8 gwei, observedAt); // equal
        vm.expectRevert(IFdcDVNFeeLib.NonMonotonicObservation.selector);
        feeLib.setGasPrice(DST_EID, 8 gwei, observedAt - 1); // older
        vm.stopPrank();

        (uint128 gasPriceWei, , , ) = feeLib.dstPrices(DST_EID);
        assertEq(gasPriceWei, 7 gwei, "older observation overwrote a newer one");
    }

    function testSetDstNativeUsdStoresAndEmits() public {
        uint64 observedAt = _tick();
        vm.expectEmit(true, true, true, true);
        emit IFdcDVNFeeLib.DstNativeUsdSet(DST_EID, 2500e18, observedAt);
        vm.prank(UPDATER);
        feeLib.setDstNativeUsd(DST_EID, 2500e18, observedAt);

        (, , uint128 nativeUsd, uint64 nativeUsdObservedAt) = feeLib.dstPrices(DST_EID);
        assertEq(nativeUsd, 2500e18);
        assertEq(nativeUsdObservedAt, observedAt);
    }

    function testSetDstNativeUsdRevertNotUpdater() public {
        vm.expectRevert(IFdcDVNFeeLib.OnlyUpdater.selector);
        feeLib.setDstNativeUsd(DST_EID, 2500e18, _now());
    }

    function testSetSrcNativeUsdStoresAndEmits() public {
        uint64 observedAt = _tick();
        vm.expectEmit(true, true, true, true);
        emit IFdcDVNFeeLib.SrcNativeUsdSet(0.02e18, observedAt);
        vm.prank(UPDATER);
        feeLib.setSrcNativeUsd(0.02e18, observedAt);

        assertEq(feeLib.srcNativeUsd(), 0.02e18);
        assertEq(feeLib.srcNativeUsdObservedAt(), observedAt);
    }

    function testSetSrcNativeUsdRevertZero() public {
        vm.prank(UPDATER);
        vm.expectRevert(IFdcDVNFeeLib.InvalidPrice.selector);
        feeLib.setSrcNativeUsd(0, _now());
    }

    function testSetSrcNativeUsdOldObservationStaleAtQuoteTime() public {
        // The source price has no stale-at-push bound (maxPriceAge is per
        // destination), so an old observation pushes fine — and then every
        // quote rejects it as stale, measured from the OBSERVATION time.
        vm.warp(vm.getBlockTimestamp() + 10 * MAX_PRICE_AGE);
        uint64 old = _now() - MAX_PRICE_AGE - 1;
        vm.startPrank(UPDATER);
        feeLib.setGasPrice(DST_EID, GAS_PRICE, _now());
        feeLib.setDstNativeUsd(DST_EID, DST_USD, _now());
        feeLib.setSrcNativeUsd(SRC_USD, old);
        vm.stopPrank();

        vm.expectRevert(IFdcDVNFeeLib.StaleSrcUsdPrice.selector);
        feeLib.getFee(DST_EID, 2, address(0), "");
    }

    function testQuoteFreshnessMeasuredFromObservation() public {
        // The mempool-delay scenario: a push whose observation is near the
        // age limit goes stale maxPriceAge after OBSERVATION, not after the
        // transaction landed.
        vm.warp(vm.getBlockTimestamp() + 2 * MAX_PRICE_AGE);
        uint64 observedAt = _now() - MAX_PRICE_AGE + 10;
        vm.startPrank(UPDATER);
        feeLib.setGasPrice(DST_EID, GAS_PRICE, observedAt); // accepted: age < max
        feeLib.setDstNativeUsd(DST_EID, DST_USD, _tick());
        feeLib.setSrcNativeUsd(SRC_USD, _now());
        vm.stopPrank();
        feeLib.getFee(DST_EID, 2, address(0), "");

        // 11 seconds after inclusion the observation exceeds maxPriceAge.
        vm.warp(vm.getBlockTimestamp() + 10);
        vm.expectRevert(
            abi.encodeWithSelector(IFdcDVNFeeLib.StaleGasPrice.selector, DST_EID)
        );
        feeLib.getFee(DST_EID, 2, address(0), "");
    }

    // ── Price sanity bounds ───────────────────────────────────────────────────

    function testSetGasPriceBoundsStoresAndEmits() public {
        vm.expectEmit(true, true, true, true);
        emit IFdcDVNFeeLib.GasPriceBoundsSet(DST_EID, 1 gwei, 100 gwei);
        feeLib.setGasPriceBounds(DST_EID, 1 gwei, 100 gwei);

        (uint128 min, uint128 max) = feeLib.gasPriceBounds(DST_EID);
        assertEq(min, 1 gwei);
        assertEq(max, 100 gwei);
    }

    function testSetBoundsRevertNonOwner() public {
        vm.prank(address(0xBEEF));
        vm.expectRevert(
            abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, address(0xBEEF))
        );
        feeLib.setGasPriceBounds(DST_EID, 1 gwei, 100 gwei);
    }

    function testSetBoundsRevertMinAboveMax() public {
        vm.expectRevert(IFdcDVNFeeLib.InvalidBounds.selector);
        feeLib.setGasPriceBounds(DST_EID, 100 gwei, 1 gwei);

        vm.expectRevert(IFdcDVNFeeLib.InvalidBounds.selector);
        feeLib.setDstNativeUsdBounds(DST_EID, 2, 1);

        vm.expectRevert(IFdcDVNFeeLib.InvalidBounds.selector);
        feeLib.setSrcNativeUsdBounds(2, 1);
    }

    function testSetBoundsAllowsMinWithoutMax() public {
        // max == 0 keeps the upper bound disabled while a floor still applies.
        feeLib.setGasPriceBounds(DST_EID, 1 gwei, 0);
        (uint128 min, uint128 max) = feeLib.gasPriceBounds(DST_EID);
        assertEq(min, 1 gwei);
        assertEq(max, 0);
    }

    function testGasPriceRejectedAboveMax() public {
        feeLib.setGasPriceBounds(DST_EID, 0, 100 gwei);
        vm.prank(UPDATER);
        vm.expectRevert(IFdcDVNFeeLib.PriceOutOfBounds.selector);
        feeLib.setGasPrice(DST_EID, 101 gwei, _tick());
    }

    function testGasPriceRejectedBelowMin() public {
        feeLib.setGasPriceBounds(DST_EID, 1 gwei, 100 gwei);
        vm.prank(UPDATER);
        vm.expectRevert(IFdcDVNFeeLib.PriceOutOfBounds.selector);
        feeLib.setGasPrice(DST_EID, 1 gwei - 1, _tick());
    }

    function testGasPriceAcceptedWithinBounds() public {
        feeLib.setGasPriceBounds(DST_EID, 1 gwei, 100 gwei);
        vm.startPrank(UPDATER);
        feeLib.setGasPrice(DST_EID, 1 gwei, _tick()); // min edge
        feeLib.setGasPrice(DST_EID, 100 gwei, _tick()); // max edge
        vm.stopPrank();
        (uint128 gasPriceWei, , , ) = feeLib.dstPrices(DST_EID);
        assertEq(gasPriceWei, 100 gwei);
    }

    function testDstNativeUsdBoundsEnforced() public {
        feeLib.setDstNativeUsdBounds(DST_EID, 100e18, 10_000e18);
        vm.startPrank(UPDATER);
        vm.expectRevert(IFdcDVNFeeLib.PriceOutOfBounds.selector);
        feeLib.setDstNativeUsd(DST_EID, 99e18, _tick());
        vm.expectRevert(IFdcDVNFeeLib.PriceOutOfBounds.selector);
        feeLib.setDstNativeUsd(DST_EID, 10_001e18, _tick());
        feeLib.setDstNativeUsd(DST_EID, 2000e18, _tick()); // within
        vm.stopPrank();
    }

    function testSrcNativeUsdBoundsEnforced() public {
        feeLib.setSrcNativeUsdBounds(0.001e18, 1e18);
        vm.startPrank(UPDATER);
        vm.expectRevert(IFdcDVNFeeLib.PriceOutOfBounds.selector);
        feeLib.setSrcNativeUsd(2e18, _tick());
        feeLib.setSrcNativeUsd(0.02e18, _tick()); // within
        vm.stopPrank();
    }

    function testUnsetBoundsAllowAnyValue() public {
        // No bounds configured (setUp leaves them unset): extreme values push.
        vm.prank(UPDATER);
        feeLib.setGasPrice(DST_EID, type(uint128).max, _tick());
        (uint128 gasPriceWei, , , ) = feeLib.dstPrices(DST_EID);
        assertEq(gasPriceWei, type(uint128).max);
    }

    function testGetFeeRechecksGasPriceAgainstCurrentBounds() public {
        // Inclusive bounds: the already-stored 5 gwei quotes fine.
        feeLib.setGasPriceBounds(DST_EID, 1 gwei, 100 gwei);
        feeLib.getFee(DST_EID, 0, address(0), "");

        // Tightening the bounds rejects the stored value immediately, without
        // waiting for it to go stale (incident-recovery path).
        feeLib.setGasPriceBounds(DST_EID, 10 gwei, 100 gwei);
        vm.expectRevert(IFdcDVNFeeLib.PriceOutOfBounds.selector);
        feeLib.getFee(DST_EID, 0, address(0), "");
    }

    function testGetFeeRechecksDstUsdAgainstCurrentBounds() public {
        feeLib.setDstNativeUsdBounds(DST_EID, 100e18, 10_000e18);
        feeLib.getFee(DST_EID, 0, address(0), "");

        feeLib.setDstNativeUsdBounds(DST_EID, 3000e18, 10_000e18);
        vm.expectRevert(IFdcDVNFeeLib.PriceOutOfBounds.selector);
        feeLib.getFee(DST_EID, 0, address(0), "");
    }

    function testGetFeeRechecksSrcUsdAgainstCurrentBounds() public {
        feeLib.setSrcNativeUsdBounds(0.001e18, 1e18);
        feeLib.getFee(DST_EID, 0, address(0), "");

        feeLib.setSrcNativeUsdBounds(0.02e18, 1e18);
        vm.expectRevert(IFdcDVNFeeLib.PriceOutOfBounds.selector);
        feeLib.getFee(DST_EID, 0, address(0), "");
    }

    function testSettingBoundsDoesNotRefreshPriceTimestamps() public {
        (, uint64 gasAtBefore, , uint64 usdAtBefore) = feeLib.dstPrices(DST_EID);
        uint64 srcAtBefore = feeLib.srcNativeUsdObservedAt();

        vm.warp(vm.getBlockTimestamp() + 100);
        feeLib.setGasPriceBounds(DST_EID, 1, type(uint128).max);
        feeLib.setDstNativeUsdBounds(DST_EID, 1, type(uint128).max);
        feeLib.setSrcNativeUsdBounds(1, type(uint128).max);

        (, uint64 gasAtAfter, , uint64 usdAtAfter) = feeLib.dstPrices(DST_EID);
        assertEq(gasAtAfter, gasAtBefore, "gas timestamp refreshed by bounds");
        assertEq(usdAtAfter, usdAtBefore, "dst usd timestamp refreshed by bounds");
        assertEq(feeLib.srcNativeUsdObservedAt(), srcAtBefore, "src usd timestamp refreshed by bounds");
    }

    function testBoundsChangeDoesNotReviveStalePrice() public {
        // A stale price must stay stale even if bounds admitting it are set:
        // staleness and bounds are independent gates.
        vm.warp(vm.getBlockTimestamp() + MAX_PRICE_AGE + 1);
        feeLib.setGasPriceBounds(DST_EID, 1 gwei, 100 gwei); // admits 5 gwei

        vm.expectRevert(
            abi.encodeWithSelector(IFdcDVNFeeLib.StaleGasPrice.selector, DST_EID)
        );
        feeLib.getFee(DST_EID, 2, address(0), "");
    }

    function testRemoveDstConfigRetainsBounds() public {
        // Bounds deliberately survive removal, so a re-added EID's fresh
        // pushes are constrained by the old bands until reset (fail-safe).
        feeLib.setGasPriceBounds(DST_EID, 1 gwei, 100 gwei);
        feeLib.removeDstConfig(DST_EID);

        (uint128 min, uint128 max) = feeLib.gasPriceBounds(DST_EID);
        assertEq(min, 1 gwei, "min band lost on remove");
        assertEq(max, 100 gwei, "max band lost on remove");

        feeLib.setDstConfig(DST_EID, _config());
        vm.startPrank(UPDATER);
        vm.expectRevert(IFdcDVNFeeLib.PriceOutOfBounds.selector);
        feeLib.setGasPrice(DST_EID, 200 gwei, _tick());
        feeLib.setGasPrice(DST_EID, 50 gwei, _tick()); // within the retained band
        vm.stopPrank();
    }

    function testRemoveDstConfigRetainsObservationWatermark() public {
        // Advance the gas-price observation past setUp's initial one.
        uint64 high = _tick();
        vm.prank(UPDATER);
        feeLib.setGasPrice(DST_EID, 6 gwei, high);

        feeLib.removeDstConfig(DST_EID);
        feeLib.setDstConfig(DST_EID, _config());

        // A delayed observation older than the retained watermark is still
        // rejected — removal must not reopen the monotonic door.
        vm.prank(UPDATER);
        vm.expectRevert(IFdcDVNFeeLib.NonMonotonicObservation.selector);
        feeLib.setGasPrice(DST_EID, 1 gwei, high - 1);

        // A genuinely newer observation is still accepted.
        uint64 fresh = _tick();
        vm.prank(UPDATER);
        feeLib.setGasPrice(DST_EID, 7 gwei, fresh);
        (uint128 gasPriceWei, uint64 gasObservedAt, , ) = feeLib.dstPrices(DST_EID);
        assertEq(gasPriceWei, 7 gwei);
        assertEq(gasObservedAt, fresh);
    }

    function testDormantPushedPriceRejectedOnModeSwitch() public {
        // FTSO mode is active for the source native; a compromised updater
        // pre-positions a malicious dormant pushed value that FTSO reads mask.
        _mockFtso(SRC_FEED_ID, SRC_USD, vm.getBlockTimestamp());
        feeLib.setSrcNativeFeedId(SRC_FEED_ID);
        vm.prank(UPDATER);
        feeLib.setSrcNativeUsd(1, _tick()); // dormant: absurd $1e-18 src native
        feeLib.getFee(DST_EID, 2, address(0), ""); // FTSO path unaffected

        // Recovery drill: install bounds BEFORE switching to pushed mode. The
        // getFee recheck then rejects the dormant value immediately.
        feeLib.setSrcNativeUsdBounds(0.001e18, 1e18);
        feeLib.setSrcNativeFeedId(0);
        vm.expectRevert(IFdcDVNFeeLib.PriceOutOfBounds.selector);
        feeLib.getFee(DST_EID, 2, address(0), "");

        // A fresh in-band push completes the recovery.
        vm.prank(UPDATER);
        feeLib.setSrcNativeUsd(SRC_USD, _tick());
        feeLib.getFee(DST_EID, 2, address(0), "");
    }

    function testFtsoToPushedRecoveryFullOrder() public {
        address trusted = address(0x7405);

        // FTSO mode with a compromised updater's dormant malicious src price.
        _mockFtso(SRC_FEED_ID, SRC_USD, vm.getBlockTimestamp());
        feeLib.setSrcNativeFeedId(SRC_FEED_ID);
        vm.prank(UPDATER);
        feeLib.setSrcNativeUsd(1, _tick());

        // The documented recovery sequence, in order:
        // 1. revoke the compromised updater.
        feeLib.removeUpdaters(_one(UPDATER));
        vm.prank(UPDATER);
        vm.expectRevert(IFdcDVNFeeLib.OnlyUpdater.selector);
        feeLib.setSrcNativeUsd(SRC_USD, _now());

        // 2. install bounds and read them back.
        feeLib.setSrcNativeUsdBounds(0.001e18, 1e18);
        (uint128 min, uint128 max) = feeLib.srcNativeUsdBounds();
        assertEq(min, 0.001e18, "bounds min not installed");
        assertEq(max, 1e18, "bounds max not installed");

        // 3. push a fresh in-band price from a trusted updater.
        feeLib.addUpdaters(_one(trusted));
        vm.prank(trusted);
        feeLib.setSrcNativeUsd(SRC_USD, _tick());

        // 4. only now switch the feed to pushed mode; the quote is healthy.
        feeLib.setSrcNativeFeedId(0);
        uint256 expected = uint256(GAS_UNITS) * GAS_PRICE * DST_USD / SRC_USD * MULTIPLIER_BPS / 10_000;
        assertEq(feeLib.getFee(DST_EID, 2, address(0), ""), expected);
    }

    // ── getFee: pushed-price mode ─────────────────────────────────────────────

    function testGetFeeMatchesFormula() public view {
        // cost = gasUnits * gasPrice * dstUsd / srcUsd
        //      = 450000 * 5 gwei * 2000 / 0.015 = 3e20 src wei; * 1.5 = 4.5e20.
        uint256 expected = uint256(GAS_UNITS) * GAS_PRICE * DST_USD / SRC_USD * MULTIPLIER_BPS / 10_000;
        assertEq(feeLib.getFee(DST_EID, 2, address(0xABCD), ""), expected);
        assertEq(expected, 4.5e20, "worked example drifted");
    }

    function testGetFeeIncludesRelayFee() public {
        // The default config (relayFeeWei = 0) is the baseline; every other
        // getFee test running unchanged on it proves zero is cost-neutral.
        uint256 baseline = feeLib.getFee(DST_EID, 2, address(0), "");

        // Configure a destination Relay protocol fee; it joins the modelled
        // destination cost, so it is converted at the same USD ratio and
        // carries the same margin as the gas leg.
        uint88 relayFee = 0.03 ether; // divisible by 3 so the USD ratio stays exact
        IFdcDVNFeeLib.DstConfig memory config = _config();
        config.relayFeeWei = relayFee;
        feeLib.setDstConfig(DST_EID, config);

        (, , , , , , uint88 storedRelayFee) = feeLib.dstConfigs(DST_EID);
        assertEq(storedRelayFee, relayFee, "relay fee not stored");

        uint256 expected =
            (uint256(GAS_UNITS) * GAS_PRICE + relayFee) * DST_USD / SRC_USD * MULTIPLIER_BPS / 10_000;
        assertEq(feeLib.getFee(DST_EID, 2, address(0), ""), expected);
        assertGt(expected, baseline, "relay fee did not raise the quote");
    }

    function testGetFeeIgnoresUnusedArgs() public view {
        uint256 fee = feeLib.getFee(DST_EID, 2, address(0xABCD), "");
        assertEq(feeLib.getFee(DST_EID, 99, address(0), "opts"), fee);
    }

    function testGetFeeAppliesFloor() public {
        // A negligible gas price pushes the raw cost below the floor.
        vm.prank(UPDATER);
        feeLib.setGasPrice(DST_EID, 1, _tick());

        // floor = ceil(floorUsd * 1e18 / srcUsd), i.e. 0.1 / 0.015 src native.
        uint256 expectedFloor = Math.mulDiv(uint256(FLOOR_USD), 1e18, SRC_USD, Math.Rounding.Ceil);
        assertEq(feeLib.getFee(DST_EID, 2, address(0), ""), expectedFloor);
    }

    function testGetFeeRevertUnknownDestination() public {
        vm.expectRevert(
            abi.encodeWithSelector(IFdcDVNFeeLib.UnknownDestination.selector, uint32(1))
        );
        feeLib.getFee(1, 2, address(0), "");
    }

    function testGetFeeRevertStaleGasPrice() public {
        vm.warp(block.timestamp + MAX_PRICE_AGE + 1);
        // Keep the USD prices fresh so only the gas price is stale.
        vm.startPrank(UPDATER);
        feeLib.setDstNativeUsd(DST_EID, DST_USD, _now());
        feeLib.setSrcNativeUsd(SRC_USD, _now());
        vm.stopPrank();

        vm.expectRevert(
            abi.encodeWithSelector(IFdcDVNFeeLib.StaleGasPrice.selector, DST_EID)
        );
        feeLib.getFee(DST_EID, 2, address(0), "");
    }

    function testGetFeeRevertStaleSrcUsdPrice() public {
        vm.warp(block.timestamp + MAX_PRICE_AGE + 1);
        vm.startPrank(UPDATER);
        feeLib.setGasPrice(DST_EID, GAS_PRICE, _now());
        feeLib.setDstNativeUsd(DST_EID, DST_USD, _now());
        vm.stopPrank();

        vm.expectRevert(IFdcDVNFeeLib.StaleSrcUsdPrice.selector);
        feeLib.getFee(DST_EID, 2, address(0), "");
    }

    function testGetFeeRevertStaleDstUsdPrice() public {
        vm.warp(block.timestamp + MAX_PRICE_AGE + 1);
        vm.startPrank(UPDATER);
        feeLib.setGasPrice(DST_EID, GAS_PRICE, _now());
        feeLib.setSrcNativeUsd(SRC_USD, _now());
        vm.stopPrank();

        vm.expectRevert(
            abi.encodeWithSelector(IFdcDVNFeeLib.StaleDstUsdPrice.selector, DST_EID)
        );
        feeLib.getFee(DST_EID, 2, address(0), "");
    }

    function testGetFeeRevertNoPricesPushed() public {
        feeLib.setDstConfig(40999, _config());
        vm.expectRevert(
            abi.encodeWithSelector(IFdcDVNFeeLib.StaleGasPrice.selector, uint32(40999))
        );
        feeLib.getFee(40999, 2, address(0), "");
    }

    function testFuzzGetFeeMatchesFormula(
        uint64 _gasPrice,
        uint96 _dstUsd,
        uint64 _srcUsd
    )
        public
    {
        vm.assume(_gasPrice != 0);
        vm.assume(_dstUsd != 0);
        vm.assume(_srcUsd != 0);

        uint64 observedAt = _tick();
        vm.startPrank(UPDATER);
        feeLib.setGasPrice(DST_EID, _gasPrice, observedAt);
        feeLib.setDstNativeUsd(DST_EID, _dstUsd, observedAt);
        feeLib.setSrcNativeUsd(_srcUsd, observedAt);
        vm.stopPrank();

        // Mirror the contract exactly: full-precision mulDiv, rounding up.
        uint256 costDstWei = uint256(GAS_UNITS) * _gasPrice;
        uint256 costSrcWei = Math.mulDiv(costDstWei, _dstUsd, _srcUsd, Math.Rounding.Ceil);
        uint256 raw = Math.mulDiv(costSrcWei, MULTIPLIER_BPS, 10_000, Math.Rounding.Ceil);
        uint256 floorWei = Math.mulDiv(uint256(FLOOR_USD), 1e18, _srcUsd, Math.Rounding.Ceil);
        uint256 expected = raw > floorWei ? raw : floorWei;

        assertEq(feeLib.getFee(DST_EID, 2, address(0), ""), expected);
    }

    function testGetFeeHandlesOverflowingIntermediates() public {
        IFdcDVNFeeLib.DstConfig memory config = _config();
        config.floorUsd = 0;
        config.gasUnits = uint64(1) << 63;
        config.multiplierBps = 10_000;
        feeLib.setDstConfig(DST_EID, config);

        uint64 observedAt = _tick();
        vm.startPrank(UPDATER);
        feeLib.setGasPrice(DST_EID, uint128(1) << 127, observedAt);
        feeLib.setDstNativeUsd(DST_EID, uint128(1) << 127, observedAt);
        feeLib.setSrcNativeUsd(uint128(1) << 63, observedAt);
        vm.stopPrank();

        // Both costDstWei * dstUsd and costSrcWei * multiplier overflow,
        // while their respective quotients fit in uint256.
        assertEq(feeLib.getFee(DST_EID, 2, address(0), ""), uint256(1) << 254);
    }

    function testGetFeeRevertUnrepresentableQuotient() public {
        // A compromised updater pushing extremes makes the mathematically
        // correct quotient exceed uint256; Math.mulDiv reverts (fail-safe DoS,
        // never a silent misprice) until sane prices or bounds are restored.
        IFdcDVNFeeLib.DstConfig memory config = _config();
        config.gasUnits = type(uint64).max;
        feeLib.setDstConfig(DST_EID, config);

        uint64 observedAt = _tick();
        vm.startPrank(UPDATER);
        feeLib.setGasPrice(DST_EID, type(uint128).max, observedAt);
        feeLib.setDstNativeUsd(DST_EID, type(uint128).max, observedAt);
        feeLib.setSrcNativeUsd(1, observedAt);
        vm.stopPrank();

        vm.expectRevert(stdError.arithmeticError);
        feeLib.getFee(DST_EID, 2, address(0), "");
    }

    // Deterministic ceil-rounding vectors with hand-computed expectations, so a
    // formula-ordering mistake cannot hide behind a test that mirrors the
    // implementation's own staged math (unlike the fuzz oracle above).

    function testGetFeeCeilVectorGasPath() public {
        // costDst = 3 * 7 = 21; costSrc = ceil(21 * 5 / 13) = ceil(8.07) = 9;
        // fee = ceil(9 * 10001 / 10000) = ceil(9.0009) = 10. Floor disabled.
        // (Pure floor math would give 8 — the gap this vector guards.)
        IFdcDVNFeeLib.DstConfig memory config = _config();
        config.gasUnits = 3;
        config.multiplierBps = 10_001;
        config.floorUsd = 0;
        feeLib.setDstConfig(DST_EID, config);

        uint64 observedAt = _tick();
        vm.startPrank(UPDATER);
        feeLib.setGasPrice(DST_EID, 7, observedAt);
        feeLib.setDstNativeUsd(DST_EID, 5, observedAt);
        feeLib.setSrcNativeUsd(13, observedAt);
        vm.stopPrank();

        assertEq(feeLib.getFee(DST_EID, 2, address(0), ""), 10);
    }

    function testGetFeeCeilVectorDustCost() public {
        // costDst = 1 * 1 = 1; costSrc = ceil(1 * 1 / 3e18) = 1 (dust rounds
        // UP to one atomic unit, never to zero); fee = ceil(1 * 10001 / 10000)
        // = 2; floor = ceil(1 * 1e18 / 3e18) = 1; max(2, 1) = 2.
        IFdcDVNFeeLib.DstConfig memory config = _config();
        config.gasUnits = 1;
        config.multiplierBps = 10_001;
        config.floorUsd = 1;
        feeLib.setDstConfig(DST_EID, config);

        uint64 observedAt = _tick();
        vm.startPrank(UPDATER);
        feeLib.setGasPrice(DST_EID, 1, observedAt);
        feeLib.setDstNativeUsd(DST_EID, 1, observedAt);
        feeLib.setSrcNativeUsd(3e18, observedAt);
        vm.stopPrank();

        assertEq(feeLib.getFee(DST_EID, 2, address(0), ""), 2);
    }

    function testGetFeeCeilVectorFloorPath() public {
        // Same dust-cost gas path (fee = 2), but floorUsd = 10 dominates:
        // floor = ceil(10 * 1e18 / 3e18) = ceil(3.33) = 4; max(2, 4) = 4.
        IFdcDVNFeeLib.DstConfig memory config = _config();
        config.gasUnits = 1;
        config.multiplierBps = 10_001;
        config.floorUsd = 10;
        feeLib.setDstConfig(DST_EID, config);

        uint64 observedAt = _tick();
        vm.startPrank(UPDATER);
        feeLib.setGasPrice(DST_EID, 1, observedAt);
        feeLib.setDstNativeUsd(DST_EID, 1, observedAt);
        feeLib.setSrcNativeUsd(3e18, observedAt);
        vm.stopPrank();

        assertEq(feeLib.getFee(DST_EID, 2, address(0), ""), 4);
    }

    // ── getFee: differing native decimals ─────────────────────────────────────

    function testSetDstConfigRevertBadDecimals() public {
        IFdcDVNFeeLib.DstConfig memory config = _config();

        config.dstNativeDecimals = 0;
        vm.expectRevert(IFdcDVNFeeLib.InvalidDecimals.selector);
        feeLib.setDstConfig(DST_EID, config);

        config.dstNativeDecimals = 37;
        vm.expectRevert(IFdcDVNFeeLib.InvalidDecimals.selector);
        feeLib.setDstConfig(DST_EID, config);
    }

    function testGetFeeScalesForDstDecimals() public {
        // src=18 (setUp lib), dst native has 8 decimals. costDst=1 (dst atomic),
        // ratio dstUsd/srcUsd=1, then scale 10^18/10^8 = 10^10. floor 0.
        IFdcDVNFeeLib.DstConfig memory config = _config();
        config.gasUnits = 1;
        config.multiplierBps = 10_000;
        config.floorUsd = 0;
        config.dstNativeDecimals = 8;
        feeLib.setDstConfig(DST_EID, config);

        uint64 observedAt = _tick();
        vm.startPrank(UPDATER);
        feeLib.setGasPrice(DST_EID, 1, observedAt);
        feeLib.setDstNativeUsd(DST_EID, 1, observedAt);
        feeLib.setSrcNativeUsd(1, observedAt);
        vm.stopPrank();

        assertEq(feeLib.getFee(DST_EID, 2, address(0), ""), 1e10);
    }

    function testGetFeeScalesForSrcDecimals() public {
        // A separate lib whose source native has 6 decimals; dst also 6, so the
        // gas ratio factor is 1, but the USD floor scales by 10^6: floorUsd=1
        // (1e-18 USD) at srcUsd=1 (1e-18 USD/token) is one src token = 1e6.
        FdcDVNFeeLib lib6 = new FdcDVNFeeLib(address(this), 6);
        lib6.addUpdaters(_one(UPDATER));
        IFdcDVNFeeLib.DstConfig memory config = _config();
        config.gasUnits = 1;
        config.multiplierBps = 10_000;
        config.floorUsd = 1;
        config.dstNativeDecimals = 6;
        lib6.setDstConfig(DST_EID, config);

        uint64 observedAt = _now();
        vm.startPrank(UPDATER);
        lib6.setGasPrice(DST_EID, 1, observedAt);
        lib6.setDstNativeUsd(DST_EID, 1, observedAt);
        lib6.setSrcNativeUsd(1, observedAt);
        vm.stopPrank();

        // gas path: mulDiv(1,1,1)=1, scale 10^6/10^6=1 -> 1; floor 10^6 dominates.
        assertEq(lib6.getFee(DST_EID, 2, address(0), ""), 1e6);
    }

    // ── getFee: FTSO mode ─────────────────────────────────────────────────────

    function testGetFeeSrcPriceFromFtso() public {
        _mockFtso(SRC_FEED_ID, SRC_USD, block.timestamp);
        feeLib.setSrcNativeFeedId(SRC_FEED_ID);

        uint256 expected = uint256(GAS_UNITS) * GAS_PRICE * DST_USD / SRC_USD * MULTIPLIER_BPS / 10_000;
        assertEq(feeLib.getFee(DST_EID, 2, address(0), ""), expected);
    }

    function testGetFeeFtsoPriceNotBoundsChecked() public {
        // FTSO-read prices come from a trusted oracle, not the hot updater, so
        // getFee must not apply src-native bounds to them: a band that would
        // reject the value in pushed mode leaves the FTSO quote untouched.
        _mockFtso(SRC_FEED_ID, SRC_USD, block.timestamp);
        feeLib.setSrcNativeFeedId(SRC_FEED_ID);
        feeLib.setSrcNativeUsdBounds(1e18, 2e18); // excludes SRC_USD (0.015e18)

        uint256 expected = uint256(GAS_UNITS) * GAS_PRICE * DST_USD / SRC_USD * MULTIPLIER_BPS / 10_000;
        assertEq(feeLib.getFee(DST_EID, 2, address(0), ""), expected);
    }

    function testGetFeeDstFtsoPriceNotBoundsChecked() public {
        // Same exemption on the destination leg: an FTSO-fed dst native price
        // bypasses dstNativeUsdBounds.
        _mockFtso(DST_FEED_ID, DST_USD, block.timestamp);
        IFdcDVNFeeLib.DstConfig memory config = _config();
        config.dstNativeFeedId = DST_FEED_ID;
        feeLib.setDstConfig(DST_EID, config);
        feeLib.setDstNativeUsdBounds(DST_EID, 1e18, 2e18); // excludes DST_USD (2000e18)

        uint256 expected = uint256(GAS_UNITS) * GAS_PRICE * DST_USD / SRC_USD * MULTIPLIER_BPS / 10_000;
        assertEq(feeLib.getFee(DST_EID, 2, address(0), ""), expected);
    }

    function testFtsoViewProjectionStaticcallSemantics() public {
        // A REAL contract with the production payable signature behind the
        // registry — not a vm.mockCall stub — exercising the load-bearing
        // assumption of the IFtsoV2 view projection: the zero-fee read path is
        // state-free, so reading it via STATICCALL works.
        MockFtsoV2Payable ftso = new MockFtsoV2Payable();
        ftso.setFeed(SRC_USD, uint64(vm.getBlockTimestamp()));
        _mockRegistryTo(address(ftso));
        feeLib.setSrcNativeFeedId(SRC_FEED_ID);

        uint256 expected = uint256(GAS_UNITS) * GAS_PRICE * DST_USD / SRC_USD * MULTIPLIER_BPS / 10_000;
        assertEq(feeLib.getFee(DST_EID, 2, address(0), ""), expected);

        // A positive fee becoming due makes the zero-value staticcall revert:
        // quotes fail safe (availability loss), never a silent misprice.
        ftso.setFeeWei(1);
        vm.expectRevert(bytes("insufficient fee"));
        feeLib.getFee(DST_EID, 2, address(0), "");

        // Operator recovery: switch the token to pushed pricing.
        feeLib.setSrcNativeFeedId(0);
        vm.prank(UPDATER);
        feeLib.setSrcNativeUsd(SRC_USD, _tick());
        assertEq(feeLib.getFee(DST_EID, 2, address(0), ""), expected);
    }

    function testFtsoViewProjectionRevertsOnStateWritingFeed() public {
        // The zero-fee guarantee covers state-free core feeds only: a feed
        // implementation that writes state even at zero fee halts in static
        // context, so quotes revert instead of committing the write.
        MockFtsoV2Payable ftso = new MockFtsoV2Payable();
        ftso.setFeed(SRC_USD, uint64(vm.getBlockTimestamp()));
        ftso.setAlwaysWriteState(true);
        _mockRegistryTo(address(ftso));
        feeLib.setSrcNativeFeedId(SRC_FEED_ID);

        vm.expectRevert();
        feeLib.getFee(DST_EID, 2, address(0), "");
        assertEq(ftso.callCount(), 0, "state write survived a static read");
    }

    function testGetFeeBothPricesFromFtso() public {
        _mockFtso(SRC_FEED_ID, SRC_USD, block.timestamp);
        _mockFtso(DST_FEED_ID, DST_USD, block.timestamp);
        feeLib.setSrcNativeFeedId(SRC_FEED_ID);

        IFdcDVNFeeLib.DstConfig memory config = _config();
        config.dstNativeFeedId = DST_FEED_ID;
        feeLib.setDstConfig(DST_EID, config);

        uint256 expected = uint256(GAS_UNITS) * GAS_PRICE * DST_USD / SRC_USD * MULTIPLIER_BPS / 10_000;
        assertEq(feeLib.getFee(DST_EID, 2, address(0), ""), expected);
    }

    function testGetFeeRevertStaleFtsoPrice() public {
        _mockFtso(SRC_FEED_ID, SRC_USD, block.timestamp - MAX_PRICE_AGE - 1);
        feeLib.setSrcNativeFeedId(SRC_FEED_ID);

        vm.expectRevert(IFdcDVNFeeLib.StaleSrcUsdPrice.selector);
        feeLib.getFee(DST_EID, 2, address(0), "");
    }

    function testGetFeeRevertFutureFtsoPrice() public {
        _mockFtso(SRC_FEED_ID, SRC_USD, block.timestamp + 1);
        feeLib.setSrcNativeFeedId(SRC_FEED_ID);

        vm.expectRevert(IFdcDVNFeeLib.StaleSrcUsdPrice.selector);
        feeLib.getFee(DST_EID, 2, address(0), "");
    }

    function testSetSrcNativeFeedIdClearsBackToPushed() public {
        _mockFtso(SRC_FEED_ID, 0.03e18, block.timestamp);
        feeLib.setSrcNativeFeedId(SRC_FEED_ID);
        uint256 ftsoFee = feeLib.getFee(DST_EID, 2, address(0), "");

        vm.expectEmit(true, true, true, true);
        emit IFdcDVNFeeLib.SrcNativeFeedIdSet(bytes21(0));
        feeLib.setSrcNativeFeedId(bytes21(0));
        uint256 pushedFee = feeLib.getFee(DST_EID, 2, address(0), "");

        // FTSO price ($0.03) is double the pushed price ($0.015), so the
        // FTSO-mode fee is half the pushed-mode fee.
        assertEq(pushedFee, ftsoFee * 2);
    }

    // ── Integration with the DVN ──────────────────────────────────────────────

    function testDvnQuotesThroughFeeLib() public {
        FdcVerifierDVN dvn = FdcVerifierDVN(
            address(
                new FdcVerifierDVNProxy(
                    address(new FdcVerifierDVN()),
                    address(new MockRelay()),
                    address(new MockReceiveUln302()),
                    40294,
                    address(this)
                )
            )
        );
        dvn.setFeeLib(address(feeLib));

        uint256 expected = feeLib.getFee(DST_EID, 2, address(0xABCD), "");
        assertEq(dvn.getFee(DST_EID, 2, address(0xABCD), ""), expected);
        assertGt(expected, 0);
    }

    // ── Helpers ───────────────────────────────────────────────────────────────

    function _config() internal pure returns (IFdcDVNFeeLib.DstConfig memory) {
        return
            IFdcDVNFeeLib.DstConfig({
                floorUsd: FLOOR_USD,
                gasUnits: GAS_UNITS,
                multiplierBps: MULTIPLIER_BPS,
                maxPriceAge: MAX_PRICE_AGE,
                dstNativeDecimals: 18,
                dstNativeFeedId: bytes21(0),
                relayFeeWei: 0
            });
    }

    /// @dev Mocks only the ContractRegistry FtsoV2 lookup (routing it to a real
    ///      deployed stand-in); calls to `_ftso` itself execute normally.
    function _mockRegistryTo(
        address _ftso
    )
        internal
    {
        vm.etch(REGISTRY, hex"00");
        vm.mockCall(
            REGISTRY,
            abi.encodeWithSelector(
                IFlareContractRegistry.getContractAddressByHash.selector,
                keccak256(abi.encode("FtsoV2"))
            ),
            abi.encode(_ftso)
        );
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
            abi.encodeWithSelector(IFtsoV2.getFeedByIdInWei.selector, _feedId),
            abi.encode(_valueWei, uint64(_timestamp))
        );
    }

    function _now() internal view returns (uint64) {
        return uint64(vm.getBlockTimestamp());
    }

    // Advances time by one second and returns it: a re-push needs an
    // observation strictly newer than the one stored in setUp.
    function _tick() internal returns (uint64) {
        vm.warp(vm.getBlockTimestamp() + 1);
        return _now();
    }

    function _one(address _account) private pure returns (address[] memory arr) {
        arr = new address[](1);
        arr[0] = _account;
    }
}
