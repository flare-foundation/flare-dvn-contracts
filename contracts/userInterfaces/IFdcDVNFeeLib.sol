// SPDX-License-Identifier: MIT
pragma solidity >=0.8.4 <0.9;

/**
 * @title IFdcDVNFeeLib
 * @notice Pricing hook for the Flare FDC DVN. The DVN delegates `getFee` and
 *         `assignJob` quotes to an owner-set implementation of this interface,
 *         so the pricing model can evolve (flat fee, pushed gas oracle, FTSO
 *         conversion) without redeploying the DVN.
 */
interface IFdcDVNFeeLib {

    /**
     * @notice Quotes the DVN fee for verifying a packet.
     * @param _dstEid LayerZero endpoint id of the destination chain.
     * @param _confirmations Source-chain confirmations requested for the job.
     * @param _sender The source OApp requesting the job.
     * @param _options DVN options (unused by current pricing models).
     * @return fee Fee in source-chain native wei.
     */
    function getFee(
        uint32 _dstEid,
        uint64 _confirmations,
        address _sender,
        bytes calldata _options
    )
        external view
        returns (uint256 fee);
}
