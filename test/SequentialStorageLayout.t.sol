// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Test} from "forge-std/Test.sol";
import {FdcDVNFeeLib} from "../contracts/dvn/implementation/FdcDVNFeeLib.sol";
import {FdcDVNFeeLibProxy} from "../contracts/dvn/implementation/FdcDVNFeeLibProxy.sol";
import {FdcVerifierDVN} from "../contracts/dvn/implementation/FdcVerifierDVN.sol";
import {FdcVerifierDVNProxy} from "../contracts/dvn/implementation/FdcVerifierDVNProxy.sol";
import {IIFdcDVNFeeLib} from "../contracts/dvn/interface/IIFdcDVNFeeLib.sol";
import {IFdcDVNFeeLib} from "../contracts/userInterfaces/IFdcDVNFeeLib.sol";
import {IFdcVerifierDVN} from "../contracts/userInterfaces/IFdcVerifierDVN.sol";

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
    uint32 private constant HOME_EID = 0x55667788;
    address private constant PRICE_FEED = address(0xFEED);

    uint32 private constant LOCAL_EID = 0xCAFEBABE;
    address private constant RELAY = address(0xBEEF);
    address private constant RECEIVE_ULN = address(0xC0FFEE);
    address private constant FEE_LIB = address(0xFEEB);
    address private constant MESSAGE_LIB = address(0x11B5);
    uint32 private constant SRC_EID = 0x0000A1CE;
    bytes32 private constant FDC_SOURCE_ID = bytes32("testSRC");
    address private constant SRC_DVN = address(0xE7D0);
    uint16 private constant REQ_CONFS = 7;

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
                    rootRelayCallDataSize: ROOT_CDS,
                    fdcHomeEid: HOME_EID
                })
            )
        );

        // Slot 0 packs all six scalars; the offsets are what an upgrade must
        // preserve, and what a width change to any one of them would shift.
        uint256 slot0 = _load(proxy, 0);
        assertEq(_field(slot0, 0, 1), DECIMALS, "srcNativeDecimals: slot 0 offset 0");
        assertEq(_field(slot0, 1, 8), VERIFY_GAS, "verifyGasUnits: slot 0 offset 1");
        assertEq(_field(slot0, 9, 4), VERIFY_CDS, "verifyCallDataSize: slot 0 offset 9");
        assertEq(_field(slot0, 13, 8), ROOT_GAS, "rootRelayGasUnits: slot 0 offset 13");
        assertEq(_field(slot0, 21, 4), ROOT_CDS, "rootRelayCallDataSize: slot 0 offset 21");
        assertEq(_field(slot0, 25, 4), HOME_EID, "fdcHomeEid: slot 0 offset 25");
        // Nothing may occupy the remaining 3 bytes; an appended field must not
        // silently land inside this slot.
        assertEq(_field(slot0, 29, 3), 0, "slot 0 must have 3 free trailing bytes");

        // Slot 1 is the dstConfigs mapping root: never written directly, so it
        // stays zero while an entry lives at keccak256(key . slot).
        assertEq(_load(proxy, 1), 0, "dstConfigs mapping root must be slot 1");
        assertEq(_load(proxy, 2), uint256(uint160(PRICE_FEED)), "priceFeed: slot 2");

        // configuredDstEids (EnumerableSet.UintSet) is two slots: the values
        // array then its position mapping. An entry pins both.
        FdcDVNFeeLib(proxy).setDstConfigs(
            _eids(HOME_EID),
            _dstConfigs(IFdcDVNFeeLib.DstConfig({fixedUsd: 1, minFeeWei: 2}))
        );
        assertEq(_load(proxy, 3), 1, "configuredDstEids values length: slot 3");
        assertEq(
            _load(proxy, uint256(keccak256(abi.encode(uint256(3))))),
            uint256(HOME_EID),
            "configuredDstEids[0]: derived from slot 3"
        );
        assertEq(_load(proxy, 4), 0, "configuredDstEids position mapping must be slot 4");
        assertEq(
            _load(proxy, uint256(keccak256(abi.encode(uint256(HOME_EID), uint256(4))))),
            1,
            "configuredDstEids position of HOME_EID: derived from slot 4"
        );
        // The entry the setDstConfigs above wrote is what actually pins the
        // mapping to slot 1; its zero root proves nothing on its own. One
        // slot, two packed halves: fixedUsd low, minFeeWei high.
        uint256 dstEntry = _load(proxy, uint256(keccak256(abi.encode(uint256(HOME_EID), uint256(1)))));
        assertEq(_field(dstEntry, 0, 16), 1, "dstConfigs[HOME_EID].fixedUsd: slot 1 entry offset 0");
        assertEq(_field(dstEntry, 16, 16), 2, "dstConfigs[HOME_EID].minFeeWei: slot 1 entry offset 16");
    }

    function testVerifierSequentialLayout() public {
        address[] memory messageLibs = new address[](1);
        messageLibs[0] = MESSAGE_LIB;
        FdcVerifierDVN dvn = FdcVerifierDVN(
            address(
                new FdcVerifierDVNProxy(
                    // Immutable, so outside the layout under test.
                    address(new FdcVerifierDVN(address(0xE1D))),
                    RELAY,
                    RECEIVE_ULN,
                    LOCAL_EID,
                    address(this),
                    FEE_LIB,
                    messageLibs
                )
            )
        );
        // Every slot from 2 up must be reachable through a value only its own
        // declaration produces. Left empty, slots 2-5 read zero under any
        // declaration order and no assertion over them can tell orders apart.
        dvn.setSrcConfigs(
            _eids(SRC_EID),
            _srcConfigs(
                IFdcVerifierDVN.SrcConfig({
                    fdcSourceId: FDC_SOURCE_ID,
                    srcDvn: SRC_DVN,
                    requiredConfirmations: REQ_CONFS
                })
            )
        );
        address proxy = address(dvn);

        assertEq(_load(proxy, 0), uint256(uint160(RELAY)), "relay: slot 0");

        // receiveUln302 and localEid share slot 1.
        uint256 slot1 = _load(proxy, 1);
        assertEq(_field(slot1, 0, 20), uint256(uint160(RECEIVE_ULN)), "receiveUln302: slot 1 offset 0");
        assertEq(_field(slot1, 20, 4), LOCAL_EID, "localEid: slot 1 offset 20");

        // A mapping root is never written, so slot 2 stays zero either way; the
        // entry at its derived slot is what pins the mapping to slot 2.
        assertEq(_load(proxy, 2), 0, "srcConfigs mapping root must be slot 2");
        uint256 srcConfigSlot = uint256(keccak256(abi.encode(SRC_EID, uint256(2))));
        assertEq(
            _load(proxy, srcConfigSlot),
            uint256(FDC_SOURCE_ID),
            "srcConfigs[SRC_EID].fdcSourceId: derived from slot 2"
        );
        // The struct's second word packs srcDvn and the confirmations.
        uint256 srcConfigWord1 = _load(proxy, srcConfigSlot + 1);
        assertEq(
            _field(srcConfigWord1, 0, 20),
            uint256(uint160(SRC_DVN)),
            "srcConfigs[SRC_EID].srcDvn: word 1 offset 0"
        );
        assertEq(_field(srcConfigWord1, 20, 2), REQ_CONFS, "requiredConfirmations: word 1 offset 20");

        // EnumerableSet.AddressSet is two slots: the values array then its
        // position mapping, so feeLib lands at 5 rather than 4.
        assertEq(_load(proxy, 3), 1, "messageLibs values array length: slot 3");
        assertEq(
            _load(proxy, uint256(keccak256(abi.encode(uint256(3))))),
            uint256(uint160(MESSAGE_LIB)),
            "messageLibs[0]: derived from slot 3"
        );
        assertEq(_load(proxy, 4), 0, "messageLibs position mapping must be slot 4");
        assertEq(
            _load(proxy, uint256(keccak256(abi.encode(bytes32(uint256(uint160(MESSAGE_LIB))), uint256(4))))),
            1,
            "messageLibs position of MESSAGE_LIB: derived from slot 4"
        );

        assertEq(_load(proxy, 5), uint256(uint160(FEE_LIB)), "feeLib: slot 5");

        // configuredSrcEids (EnumerableSet.UintSet) is two slots: the values
        // array then its position mapping; the source added above pins both.
        assertEq(_load(proxy, 6), 1, "configuredSrcEids values length: slot 6");
        assertEq(
            _load(proxy, uint256(keccak256(abi.encode(uint256(6))))),
            uint256(SRC_EID),
            "configuredSrcEids[0]: derived from slot 6"
        );
        assertEq(_load(proxy, 7), 0, "configuredSrcEids position mapping must be slot 7");
        assertEq(
            _load(proxy, uint256(keccak256(abi.encode(uint256(SRC_EID), uint256(7))))),
            1,
            "configuredSrcEids position of SRC_EID: derived from slot 7"
        );
    }

    function _load(address _proxy, uint256 _slot) private view returns (uint256) {
        return uint256(vm.load(_proxy, bytes32(_slot)));
    }

    // Single-entry batches; the batch setters take arrays.
    function _eids(uint32 _eid) private pure returns (uint32[] memory eids) {
        eids = new uint32[](1);
        eids[0] = _eid;
    }

    function _srcConfigs(
        IFdcVerifierDVN.SrcConfig memory _config
    ) private pure returns (IFdcVerifierDVN.SrcConfig[] memory configs) {
        configs = new IFdcVerifierDVN.SrcConfig[](1);
        configs[0] = _config;
    }

    function _dstConfigs(
        IFdcDVNFeeLib.DstConfig memory _dstConfig
    ) private pure returns (IFdcDVNFeeLib.DstConfig[] memory dstConfigs) {
        dstConfigs = new IFdcDVNFeeLib.DstConfig[](1);
        dstConfigs[0] = _dstConfig;
    }

    /// @dev Extracts `_bytes` bytes at byte `_offset` of a packed slot.
    function _field(uint256 _word, uint256 _offset, uint256 _bytes) private pure returns (uint256) {
        return (_word >> (_offset * 8)) & ((1 << (_bytes * 8)) - 1);
    }
}
