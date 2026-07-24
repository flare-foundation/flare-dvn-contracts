// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

/* solhint-disable no-console */
// Console output is this file's purpose: it is a measurement harness that
// also gates COMMIT_GAS_UNITS, so it doubles as a measurement-backed
// regression test.

import {Test, console2} from "forge-std/Test.sol";
import {EndpointV2} from "@layerzerolabs/lz-evm-protocol-v2/contracts/EndpointV2.sol";
import {ReceiveUln302} from "@layerzerolabs/lz-evm-messagelib-v2/contracts/uln/uln302/ReceiveUln302.sol";
import {UlnConfig, SetDefaultUlnConfigParam} from "@layerzerolabs/lz-evm-messagelib-v2/contracts/uln/UlnBase.sol";
import {FdcDVNFeeLib} from "../contracts/dvn/implementation/FdcDVNFeeLib.sol";
import {MockOApp} from "./utils/MockOApp.sol";

/**
 * @title CommitVerificationGasTest
 * @notice Measures `commitVerification` against the pinned EndpointV2 +
 *         ReceiveUln302 across the supported ULN DVN configurations, and
 *         gates the fee lib's COMMIT_GAS_UNITS: every vector must fit the
 *         constant, so a dependency or compiler change that breaks the
 *         budget fails CI. Votes are cast in `setUp` (a separate tx), so the
 *         commit reads cold storage like a real committer transaction. The
 *         reported figure excludes the 21k intrinsic overhead and calldata
 *         gas, conservatively includes a cold ULN account (~2.6k), and is
 *         pre-refund.
 */
contract CommitVerificationGasTest is Test {
    uint32 private constant LOCAL_EID = 202;
    uint64 private constant CONFS = 2;
    uint64 private constant NONCE = 1;
    bytes32 private constant SENDER = keccak256("sender");
    bytes32 private constant PAYLOAD_HASH = keccak256("payload");

    EndpointV2 private endpoint;
    ReceiveUln302 private uln;
    MockOApp private oapp;
    bytes32 private receiverB32;
    uint256 private commitGasUnits;

    function setUp() public {
        commitGasUnits = new FdcDVNFeeLib().COMMIT_GAS_UNITS();
        endpoint = new EndpointV2(LOCAL_EID, address(this));
        uln = new ReceiveUln302(address(endpoint));
        oapp = new MockOApp();
        receiverB32 = bytes32(uint256(uint160(address(oapp))));
        endpoint.registerLibrary(address(uln));

        _configureAndVote(101, 1, 0, 0);
        _configureAndVote(102, 2, 0, 0);
        _configureAndVote(103, 3, 2, 1);
        _configureAndVote(104, 5, 0, 0);
        _configureAndVote(105, 8, 0, 0);
        _configureAndVote(106, 5, 3, 3);
    }

    function testCommitGas1Required() public {
        _measure(101, "1 required");
    }

    function testCommitGas2Required() public {
        _measure(102, "2 required");
    }

    function testCommitGas3Required2Optional() public {
        _measure(103, "3 required + 2 optional (threshold 1)");
    }

    function testCommitGas5Required() public {
        _measure(104, "5 required");
    }

    function testCommitGas8Required() public {
        // The supported operational ceiling COMMIT_GAS_UNITS is priced for.
        _measure(105, "8 required");
    }

    function testCommitGas5Required3Optional() public {
        // Worst supported mixed shape: 8 total, optional threshold met last.
        _measure(106, "5 required + 3 optional (threshold 3)");
    }

    // Sets a default ULN config for `_srcEid` with the given DVN counts and
    // casts the votes needed for a commit (all required + threshold optional).
    function _configureAndVote(
        uint32 _srcEid,
        uint8 _requiredCount,
        uint8 _optionalCount,
        uint8 _optionalThreshold
    )
        private
    {
        // Deterministic, strictly ascending addresses: the ULN requires the
        // DVN lists sorted and duplicate-free.
        address[] memory required = new address[](_requiredCount);
        for (uint256 i = 0; i < _requiredCount; i++) {
            required[i] = address(uint160(uint256(_srcEid) * 0x1000 + i + 1));
        }
        address[] memory optional = new address[](_optionalCount);
        for (uint256 i = 0; i < _optionalCount; i++) {
            optional[i] = address(uint160(uint256(_srcEid) * 0x2000 + i + 1));
        }

        SetDefaultUlnConfigParam[] memory params = new SetDefaultUlnConfigParam[](1);
        params[0] = SetDefaultUlnConfigParam({
            eid: _srcEid,
            config: UlnConfig({
                confirmations: CONFS,
                requiredDVNCount: _requiredCount,
                optionalDVNCount: _optionalCount,
                optionalDVNThreshold: _optionalThreshold,
                requiredDVNs: required,
                optionalDVNs: optional
            })
        });
        uln.setDefaultUlnConfigs(params);
        endpoint.setDefaultReceiveLibrary(_srcEid, address(uln), 0);

        bytes memory header = _header(_srcEid);
        for (uint256 i = 0; i < _requiredCount; i++) {
            vm.prank(required[i]);
            uln.verify(header, PAYLOAD_HASH, CONFS);
        }
        // Vote the LAST `_optionalThreshold` optionals, so the commit scans
        // the whole optional list before the threshold is met (worst case).
        for (uint256 i = _optionalCount - _optionalThreshold; i < _optionalCount; i++) {
            vm.prank(optional[i]);
            uln.verify(header, PAYLOAD_HASH, CONFS);
        }
    }

    function _measure(
        uint32 _srcEid,
        string memory _label
    )
        private
    {
        bytes memory header = _header(_srcEid);
        uint256 before = gasleft();
        uln.commitVerification(header, PAYLOAD_HASH);
        uint256 used = before - gasleft();

        // Regression gate: every supported configuration must fit the priced
        // constant (the coverage job skips this file, but `forge test` runs
        // it in CI).
        assertLe(
            used + 21_000,
            commitGasUnits,
            "COMMIT_GAS_UNITS no longer covers a supported configuration"
        );

        // Sanity: the commit actually landed at the endpoint.
        assertEq(
            endpoint.inboundPayloadHash(address(oapp), _srcEid, SENDER, NONCE),
            PAYLOAD_HASH,
            "commit did not land"
        );

        console2.log(_label);
        console2.log("  execution gas (measured):", used);
        console2.log("  + 21k intrinsic          :", used + 21_000);
    }

    function _header(
        uint32 _srcEid
    )
        private view
        returns (bytes memory)
    {
        return abi.encodePacked(uint8(1), NONCE, _srcEid, SENDER, LOCAL_EID, receiverB32);
    }
}
