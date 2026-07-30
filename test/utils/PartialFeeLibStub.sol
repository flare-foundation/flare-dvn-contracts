// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

/// @dev Serves the three getters `_validateFeeLib` reads, independently settable
///      so each of its requires can be reached in isolation. A real fee lib
///      leaves the first two zero, which only ever exercises one of them.
contract PartialFeeLibStub {
    uint8 private decimals;
    uint64 private gasUnits;
    uint32 private homeEid;

    constructor(uint8 _decimals, uint64 _gasUnits, uint32 _fdcHomeEid) {
        decimals = _decimals;
        gasUnits = _gasUnits;
        homeEid = _fdcHomeEid;
    }

    function srcNativeDecimals() external view returns (uint8) {
        return decimals;
    }

    function verifyGasUnits() external view returns (uint64) {
        return gasUnits;
    }

    function fdcHomeEid() external view returns (uint32) {
        return homeEid;
    }
}
