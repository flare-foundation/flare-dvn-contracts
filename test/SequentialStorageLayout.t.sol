// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Test} from "forge-std/Test.sol";
import {FdcDVNFeeLib} from "../contracts/dvn/implementation/FdcDVNFeeLib.sol";
import {FdcDVNFeeLibProxy} from "../contracts/dvn/implementation/FdcDVNFeeLibProxy.sol";
import {FdcVerifierDVN} from "../contracts/dvn/implementation/FdcVerifierDVN.sol";
import {FdcVerifierDVNProxy} from "../contracts/dvn/implementation/FdcVerifierDVNProxy.sol";
import {IIFdcDVNFeeLib} from "../contracts/dvn/interface/IIFdcDVNFeeLib.sol";

/**
 * @title SequentialStorageLayoutTest
 * @notice Pins the slot and offset of every sequential state variable in the
 *         two upgradeable contracts, by writing distinct values and reading the
 *         raw slots back.
 *
 *         The upgrade mocks cannot do this: they inherit their production
 *         contract, so any reorder or width change there is mirrored in the mock
 *         and every "storage survived" assertion still passes. Reading raw slots
 *         is what actually fails when the layout moves.
 *
 *         A deliberate layout change updates the expectations here, which is the
 *         point - it makes the change visible in review rather than silent.
 */
contract SequentialStorageLayoutTest is Test {
    // Distinct, individually identifiable values.
    uint8 private constant DECIMALS = 0x12;
    uint64 private constant VERIFY_GAS = 0x1122334455667788;
    uint32 private constant VERIFY_CDS = 0xAABBCCDD;
    uint64 private constant ROOT_GAS = 0x99AABBCCDDEEFF00;
    uint32 private constant ROOT_CDS = 0x11223344;
    address private constant PRICE_FEED = address(0xFEED);

    uint32 private constant LOCAL_EID = 0xCAFEBABE;
    address private constant RELAY = address(0xBEEF);
    address private constant RECEIVE_ULN = address(0xC0FFEE);

    function testFeeLibSequentialLayout() public {
        address proxy = address(
            new FdcDVNFeeLibProxy(
                address(new FdcDVNFeeLib()),
                address(this),
                IIFdcDVNFeeLib.FeeLibConfig({
                    srcNativeDecimals: DECIMALS,
                    priceFeed: PRICE_FEED,
                    verifyGasUnits: VERIFY_GAS,
                    verifyCallDataSize: VERIFY_CDS,
                    rootRelayGasUnits: ROOT_GAS,
                    rootRelayCallDataSize: ROOT_CDS
                })
            )
        );

        // Slot 0 packs all five scalars; the offsets are what an upgrade must
        // preserve, and what a width change to any one of them would shift.
        uint256 slot0 = _load(proxy, 0);
        assertEq(_field(slot0, 0, 1), DECIMALS, "srcNativeDecimals: slot 0 offset 0");
        assertEq(_field(slot0, 1, 8), VERIFY_GAS, "verifyGasUnits: slot 0 offset 1");
        assertEq(_field(slot0, 9, 4), VERIFY_CDS, "verifyCallDataSize: slot 0 offset 9");
        assertEq(_field(slot0, 13, 8), ROOT_GAS, "rootRelayGasUnits: slot 0 offset 13");
        assertEq(_field(slot0, 21, 4), ROOT_CDS, "rootRelayCallDataSize: slot 0 offset 21");
        // Nothing may occupy the remaining 6 bytes; an appended field must not
        // silently land inside this slot.
        assertEq(_field(slot0, 25, 7), 0, "slot 0 must have 7 free trailing bytes");

        // Slot 1 is the dstConfigs mapping root: never written directly, so it
        // stays zero while an entry lives at keccak256(key . slot).
        assertEq(_load(proxy, 1), 0, "dstConfigs mapping root must be slot 1");
        assertEq(_load(proxy, 2), uint256(uint160(PRICE_FEED)), "priceFeed: slot 2");
    }

    function testVerifierSequentialLayout() public {
        address proxy = address(
            new FdcVerifierDVNProxy(
                address(new FdcVerifierDVN()),
                RELAY,
                RECEIVE_ULN,
                LOCAL_EID,
                address(this),
                address(0),
                new address[](0)
            )
        );

        assertEq(_load(proxy, 0), uint256(uint160(RELAY)), "relay: slot 0");

        // receiveUln302 and localEid share slot 1.
        uint256 slot1 = _load(proxy, 1);
        assertEq(_field(slot1, 0, 20), uint256(uint160(RECEIVE_ULN)), "receiveUln302: slot 1 offset 0");
        assertEq(_field(slot1, 20, 4), LOCAL_EID, "localEid: slot 1 offset 20");

        assertEq(_load(proxy, 2), 0, "sourceConfigs mapping root must be slot 2");
        // EnumerableSet.AddressSet is two slots: the values array then its
        // index mapping, so feeLib lands at 5 rather than 4.
        assertEq(_load(proxy, 3), 0, "messageLibs values array must be slot 3");
        assertEq(_load(proxy, 4), 0, "messageLibs index mapping must be slot 4");
        assertEq(_load(proxy, 5), 0, "feeLib: slot 5, unset in this fixture");
    }

    function _load(address _proxy, uint256 _slot) private view returns (uint256) {
        return uint256(vm.load(_proxy, bytes32(_slot)));
    }

    /// @dev Extracts `_bytes` bytes at byte `_offset` of a packed slot.
    function _field(uint256 _word, uint256 _offset, uint256 _bytes) private pure returns (uint256) {
        return (_word >> (_offset * 8)) & ((1 << (_bytes * 8)) - 1);
    }
}
