// SPDX-License-Identifier: MIT
pragma solidity >=0.8.4 <0.9;

/**
 * @title IIRelayFeeExemption
 * @notice Supplemental interface for the Relay fee-exemption getter that is
 *         not yet present in the pinned `flare-periphery` `IRelay` interface.
 */
interface IIRelayFeeExemption {

    /**
     * @notice Returns whether an account is exempt from Relay protocol fees.
     * @param _account The account checked.
     * @return True when the account pays no protocol fee.
     */
    function feeExemptAddress(
        address _account
    )
        external view
        returns (bool);
}
