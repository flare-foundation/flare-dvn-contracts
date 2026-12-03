// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Test} from "forge-std/Test.sol";
import {Initializable} from "@openzeppelin/contracts/proxy/utils/Initializable.sol";
import {FdcVerifierDVN} from "../contracts/dvn/implementation/FdcVerifierDVN.sol";
import {IFdcVerifierDVN} from "../contracts/userInterfaces/IFdcVerifierDVN.sol";

/**
 * @title FdcVerifierDVNUpgradeFromV1Test
 * @notice Builds a proxy from the v1 bytecode frozen in
 *         `deployment/build-info-v1/`, which `verify_dvn` matches against
 *         every deployed v1 stack, configures it through v1's own code,
 *         upgrades it to this implementation through the timelock, and reads
 *         the state back through the new code.
 */
contract FdcVerifierDVNUpgradeFromV1Test is Test {
    string private constant BUILD_INFO = "deployment/build-info-v1/a3e95395eaa62516.json";
    string private constant V1_DVN_SOURCE = "contracts/dvn/implementation/FdcVerifierDVN.sol";
    string private constant V1_PROXY_SOURCE = "contracts/dvn/implementation/FdcVerifierDVNProxy.sol";
    bytes32 private constant IMPLEMENTATION_SLOT = 0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc;

    uint32 private constant LOCAL_EID = 40294;
    address private constant RELAY = address(0xBEEF);
    address private constant RECEIVE_ULN = address(0xC0FFEE);
    address private constant FEE_LIB = address(0xFEEB);
    address private constant MESSAGE_LIB = address(0x11B5);
    address private constant ENDPOINT = address(0xE7D2);
    address private constant PAUSER = address(0xA1);
    address private constant UNPAUSER = address(0xA2);
    uint256 private constant TIMELOCK = 1 hours;

    uint32 private constant SRC_EID_A = 40161;
    bytes32 private constant FDC_SOURCE_ID_A = bytes32("testETH");
    address private constant SRC_A = address(0xA11CE);
    uint16 private constant REQ_CONFS_A = 15;
    uint32 private constant SRC_EID_B = 40231;
    bytes32 private constant FDC_SOURCE_ID_B = bytes32("testARB");
    address private constant SRC_B = address(0xB0B);
    uint16 private constant REQ_CONFS_B = 65_535;

    function testAV1ProxyUpgradesWithItsStateIntact() public {
        string memory buildInfo = vm.readFile(BUILD_INFO);
        address v1 = _create(_v1CreationCode(buildInfo, V1_DVN_SOURCE, "FdcVerifierDVN"), "");
        FdcVerifierDVN dvn = FdcVerifierDVN(
            _create(
                _v1CreationCode(buildInfo, V1_PROXY_SOURCE, "FdcVerifierDVNProxy"),
                abi.encode(v1, RELAY, RECEIVE_ULN, LOCAL_EID, address(this), FEE_LIB, _one(MESSAGE_LIB))
            )
        );

        // Configured through v1's own code; these call shapes did not change.
        uint32[] memory srcEids = new uint32[](2);
        srcEids[0] = SRC_EID_A;
        srcEids[1] = SRC_EID_B;
        IFdcVerifierDVN.SrcConfig[] memory configs = new IFdcVerifierDVN.SrcConfig[](2);
        configs[0] = IFdcVerifierDVN.SrcConfig(FDC_SOURCE_ID_A, SRC_A, REQ_CONFS_A);
        configs[1] = IFdcVerifierDVN.SrcConfig(FDC_SOURCE_ID_B, SRC_B, REQ_CONFS_B);
        dvn.setSrcConfigs(srcEids, configs);
        dvn.addPausers(_one(PAUSER));
        dvn.addUnpausers(_one(UNPAUSER));
        vm.prank(PAUSER);
        dvn.pause();
        dvn.setTimelockDuration(TIMELOCK);
        // v1 has no endpoint: the proxy is running v1's code.
        vm.expectRevert();
        dvn.endpoint();

        address v2 = address(new FdcVerifierDVN(ENDPOINT));
        dvn.upgradeToAndCall(v2, "");
        vm.warp(block.timestamp + TIMELOCK);
        dvn.executeTimelockedCall(abi.encodeCall(dvn.upgradeToAndCall, (v2, "")));

        assertEq(address(uint160(uint256(vm.load(address(dvn), IMPLEMENTATION_SLOT)))), v2, "upgrade did not land");
        assertEq(dvn.endpoint(), ENDPOINT, "endpoint not read from the new code");
        assertEq(dvn.owner(), address(this), "owner");
        assertEq(dvn.getTimelockDurationSeconds(), TIMELOCK, "timelock");
        assertEq(address(dvn.relay()), RELAY, "relay");
        assertEq(dvn.receiveUln302(), RECEIVE_ULN, "receiveUln302");
        assertEq(dvn.localEid(), LOCAL_EID, "localEid");
        assertEq(address(dvn.feeLib()), FEE_LIB, "fee lib");
        assertEq(dvn.getMessageLibs(), _one(MESSAGE_LIB), "message libs");
        assertTrue(dvn.isMessageLib(MESSAGE_LIB), "message-lib lookup");
        assertTrue(dvn.isPauser(PAUSER), "pauser");
        assertTrue(dvn.isUnpauser(UNPAUSER), "unpauser");
        assertTrue(dvn.isPaused(), "pause state");

        uint32[] memory eids = dvn.getConfiguredSrcEids();
        assertEq(eids.length, 2, "configured source set");
        assertEq(eids[0], SRC_EID_A, "first source");
        assertEq(eids[1], SRC_EID_B, "second source");
        // v1's srcEndpointV2 is the same slot and offset, now read as srcDvn.
        _assertSrcConfig(dvn, SRC_EID_A, FDC_SOURCE_ID_A, SRC_A, REQ_CONFS_A);
        _assertSrcConfig(dvn, SRC_EID_B, FDC_SOURCE_ID_B, SRC_B, REQ_CONFS_B);

        vm.expectRevert(Initializable.InvalidInitialization.selector);
        dvn.initialize(RELAY, RECEIVE_ULN, LOCAL_EID, address(this), FEE_LIB, _one(MESSAGE_LIB));
    }

    function _create(
        bytes memory _creationCode,
        bytes memory _args
    )
        private
        returns (address deployed)
    {
        bytes memory code = abi.encodePacked(_creationCode, _args);
        // Creation from raw bytecode: v1's source is not in this tree.
        // solhint-disable-next-line no-inline-assembly
        assembly {
            deployed := create(0, add(code, 0x20), mload(code))
        }
        require(deployed != address(0), "v1 deploy failed");
    }

    function _assertSrcConfig(
        FdcVerifierDVN _dvn,
        uint32 _srcEid,
        bytes32 _fdcSourceId,
        address _srcDvn,
        uint16 _confirmations
    )
        private view
    {
        (bytes32 fdcSourceId, address srcDvn, uint16 confirmations) = _dvn.srcConfigs(_srcEid);
        assertEq(fdcSourceId, _fdcSourceId, "fdcSourceId");
        assertEq(srcDvn, _srcDvn, "srcDvn");
        assertEq(confirmations, _confirmations, "requiredConfirmations");
    }

    function _v1CreationCode(
        string memory _buildInfo,
        string memory _source,
        string memory _contract
    )
        private pure
        returns (bytes memory)
    {
        string memory path = string.concat(".output.contracts['", _source, "'].", _contract, ".evm.bytecode.object");
        return vm.parseBytes(string.concat("0x", vm.parseJsonString(_buildInfo, path)));
    }

    function _one(address _addr) private pure returns (address[] memory list) {
        list = new address[](1);
        list[0] = _addr;
    }
}
