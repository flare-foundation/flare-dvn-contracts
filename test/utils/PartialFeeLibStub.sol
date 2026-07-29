// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

/// @dev Serves the two getters `_validateFeeLib` reads, independently settable
///      so each of its requires can be reached in isolation. A real fee lib
///      leaves both zero, which only ever exercises the first.
contract PartialFeeLibStub {
    uint8 private decimals;
    uint64 private gasUnits;

    constructor(uint8 _decimals, uint64 _gasUnits) {
        decimals = _decimals;
        gasUnits = _gasUnits;
    }

    function srcNativeDecimals() external view returns (uint8) {
        return decimals;
    }

    function verifyGasUnits() external view returns (uint64) {
        return gasUnits;
    }
}
