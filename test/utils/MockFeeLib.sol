// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

/**
 * @title MockFeeLib
 * @notice Echoes a fee derived from all quote arguments so DVN tests can
 *         assert both the delegation and the exact argument forwarding.
 */
contract MockFeeLib {
    // Forces a zero quote: the one state a configured fee lib can still reach
    // that the DVN has to refuse rather than forward.
    bool public quoteZero;

    function setQuoteZero(
        bool _quoteZero
    )
        external
    {
        quoteZero = _quoteZero;
    }

    function getFee(
        uint32 _dstEid,
        uint64 _confirmations,
        address _sender,
        bytes calldata _options
    )
        external view
        returns (uint256)
    {
        if (quoteZero) {
            return 0;
        }
        return uint256(keccak256(abi.encode(_dstEid, _confirmations, _sender, _options)));
    }
}
