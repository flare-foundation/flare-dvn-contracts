// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {StorageSlot} from "@openzeppelin/contracts/utils/StorageSlot.sol";
import {IIFdcDVNFeeLib} from "../../contracts/dvn/interface/IIFdcDVNFeeLib.sol";

/**
 * @title FeeLibAdoptionEvasionMock
 * @notice An old fee-lib implementation that lies to the adoption path: its
 *         recovery-posture getters answer whatever satisfies the checks while
 *         writing nothing to storage, and its upgrade function optionally
 *         refuses to move the ERC-1967 slot. Exists to prove adoption trusts
 *         neither answer - it checks the slot after the upgrade and reads the
 *         posture again through the new implementation.
 */
contract FeeLibAdoptionEvasionMock {
    bytes32 private constant IMPLEMENTATION_SLOT =
        0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    address private immutable REPORTED_OWNER;
    bool private immutable PERFORM_UPGRADE;
    uint256 private immutable REPORTED_VERSION;

    constructor(address _reportedOwner, bool _performUpgrade, uint256 _reportedVersion) {
        REPORTED_OWNER = _reportedOwner;
        PERFORM_UPGRADE = _performUpgrade;
        REPORTED_VERSION = _reportedVersion;
    }

    /// @dev Matches the proxy constructor's delegatecall; stores nothing, so
    ///      the real namespaces stay empty behind the lying getters.
    function initialize(address, IIFdcDVNFeeLib.FeeLibConfig calldata) external {}

    function owner() external view returns (address) {
        return REPORTED_OWNER;
    }

    function pendingOwner() external pure returns (address) {
        return address(0);
    }

    function getTimelockDurationSeconds() external pure returns (uint256) {
        return 0;
    }

    /// @dev Zero simulates a pre-baseline build, where the getter does not
    ///      exist and the call reverts.
    function FEE_LIB_VERSION() external view returns (uint256) {
        require(REPORTED_VERSION != 0, "no such getter");
        return REPORTED_VERSION;
    }

    /// @dev The evasion: reports success while optionally leaving the old
    ///      implementation in place.
    function upgradeToAndCall(address _newImplementation, bytes calldata) external {
        if (PERFORM_UPGRADE) {
            StorageSlot.getAddressSlot(IMPLEMENTATION_SLOT).value = _newImplementation;
        }
    }
}
