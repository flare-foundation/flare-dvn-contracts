// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {Test} from "forge-std/Test.sol";
import {DeployFdcVerifierDVN} from "../deployment/scripts/DeployFdcVerifierDVN.s.sol";

// Exposes the script's internal validate-then-cast helpers for unit testing
// without driving the full broadcast.
contract DeployHarness is DeployFdcVerifierDVN {
    function toUint16(uint256 _value) external pure returns (uint16) {
        return _toUint16(_value);
    }

    function toUint32(uint256 _value) external pure returns (uint32) {
        return _toUint32(_value);
    }
}

contract DeployFdcVerifierDVNTest is Test {
    DeployHarness private harness;

    function setUp() public {
        harness = new DeployHarness();
    }

    function testToUint16AcceptsMax() public view {
        assertEq(harness.toUint16(type(uint16).max), type(uint16).max);
    }

    function testToUint16RevertsAboveMax() public {
        // Without the guard, 65537 would silently wrap to 1 — a one-confirmation
        // source config the operator never intended.
        vm.expectRevert(
            abi.encodeWithSelector(
                DeployFdcVerifierDVN.ConfigValueOutOfRange.selector,
                uint256(type(uint16).max) + 1,
                uint8(16)
            )
        );
        harness.toUint16(uint256(type(uint16).max) + 1);
    }

    function testToUint32AcceptsMax() public view {
        assertEq(harness.toUint32(type(uint32).max), type(uint32).max);
    }

    function testToUint32RevertsAboveMax() public {
        // Guards localEid and srcEid against modulo-2^32 wraparound.
        vm.expectRevert(
            abi.encodeWithSelector(
                DeployFdcVerifierDVN.ConfigValueOutOfRange.selector,
                uint256(type(uint32).max) + 1,
                uint8(32)
            )
        );
        harness.toUint32(uint256(type(uint32).max) + 1);
    }
}
