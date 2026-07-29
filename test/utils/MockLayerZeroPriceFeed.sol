// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

/// @dev Minimal LayerZero PriceFeed stand-in: mirrors the pinned
///      `PriceFeed._estimateFeeWithDefaultModel` math (calldata gas + execution
///      gas, priced at the remote gas price and converted by the price ratio)
///      so tests can compute exact expected fees. Prices are keyed by the
///      normalized eid (`eid % 30_000`), as in the real contract.
contract MockLayerZeroPriceFeed {
    struct MockPrice {
        uint128 priceRatio;
        uint64 gasPriceInUnit;
        uint32 gasPerByte;
    }

    // Settable, as it is on the real PriceFeed (setPriceRatioDenominator), so
    // a fee lib that hardcoded 1e20 instead of reading the returned value is
    // detectable.
    uint128 public priceRatioDenominator = 1e20;

    mapping(uint32 eid => MockPrice) public prices;
    uint128 public nativePriceUSD;
    // Forces a zeroed denominator to exercise the fee lib's fail-closed guard.
    bool public returnZeroDenominator;
    // Flat fee added to every estimate; distinguishes the required two
    // per-transaction estimates from one collapsed aggregate estimate.
    uint256 public perCallFeeWei;
    // Forces a zero fee for the estimate whose `_gas` equals this value, so
    // each leg's fail-closed guard can be exercised independently.
    uint256 public zeroFeeForGas;
    // Same, for the price ratio: the OP-stack model can return a nonzero fee
    // with a zero ratio, and each leg guards the ratio separately.
    uint256 public zeroRatioForGas;

    function setPrice(uint32 _dstEid, uint128 _priceRatio, uint64 _gasPriceInUnit, uint32 _gasPerByte) external {
        prices[_dstEid % 30_000] = MockPrice(_priceRatio, _gasPriceInUnit, _gasPerByte);
    }

    function setNativePriceUSD(uint128 _usd) external {
        nativePriceUSD = _usd;
    }

    function setReturnZeroDenominator(bool _zero) external {
        returnZeroDenominator = _zero;
    }

    function setPerCallFee(uint256 _wei) external {
        perCallFeeWei = _wei;
    }

    function setZeroFeeForGas(uint256 _gas) external {
        zeroFeeForGas = _gas;
    }

    function setZeroRatioForGas(uint256 _gas) external {
        zeroRatioForGas = _gas;
    }

    function setPriceRatioDenominator(uint128 _denominator) external {
        priceRatioDenominator = _denominator;
    }

    function estimateFeeByEid(
        uint32 _dstEid,
        uint256 _callDataSize,
        uint256 _gas
    )
        external view
        returns (uint256, uint128, uint128, uint128)
    {
        MockPrice memory price = prices[_dstEid % 30_000];
        uint256 remoteFee = (_callDataSize * price.gasPerByte + _gas) * price.gasPriceInUnit;
        uint256 fee = (remoteFee * price.priceRatio) / priceRatioDenominator + perCallFeeWei;
        if (zeroFeeForGas != 0 && _gas == zeroFeeForGas) {
            fee = 0;
        }
        uint128 ratio = (zeroRatioForGas != 0 && _gas == zeroRatioForGas) ? 0 : price.priceRatio;
        uint128 denominator = returnZeroDenominator ? 0 : priceRatioDenominator;
        return (fee, ratio, denominator, nativePriceUSD);
    }
}
