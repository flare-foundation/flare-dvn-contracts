// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {Test} from "forge-std/Test.sol";
import {Create2} from "@openzeppelin/contracts/utils/Create2.sol";
import {Create3} from "@openzeppelin/contracts/utils/Create3.sol";
import {Create3Deployer} from "../contracts/utils/implementation/Create3Deployer.sol";
import {ICreate3Deployer} from "../contracts/userInterfaces/ICreate3Deployer.sol";

/// @dev Two constructor shapes, so a test can prove the address ignores both the
///      creation code and its arguments.
contract Payload {
    uint256 public value;

    constructor(uint256 _value) {
        value = _value;
    }
}

contract BiggerPayload {
    bytes public blob;
    address public who;

    constructor(bytes memory _blob, address _who) {
        blob = _blob;
        who = _who;
    }
}

contract Reverter {
    constructor() {
        revert("no");
    }
}

/**
 * @title Create3DeployerTest
 * @notice Pins the property the deployer exists for: the address depends on the
 *         caller and salt only. Also pins the two things that make it safe to
 *         use across chains - salts are namespaced per caller, and an address is
 *         single-use.
 */
contract Create3DeployerTest is Test {
    bytes32 private constant SALT = keccak256("dvn.proxy.v1");
    address private constant ALICE = address(0xA11CE);
    address private constant BOB = address(0xB0B);

    // OpenZeppelin's CREATE3 proxy init code, restated rather than imported so a
    // change to it fails here instead of silently moving every address.
    bytes private constant PROXY_INIT_CODE = hex"73365f5f37365f34f06012573d5f5f3e3d5ffd5b005f526014600cf3";

    Create3Deployer private deployer;

    function setUp() public {
        deployer = new Create3Deployer();
    }

    function testAddressIgnoresCreationCodeAndArguments() public {
        address predicted = deployer.addressOf(ALICE, SALT);

        vm.prank(ALICE);
        address first = deployer.deploy(SALT, abi.encodePacked(type(Payload).creationCode, abi.encode(1)));
        assertEq(first, predicted, "deployed address does not match the prediction");

        // A different salt, a different contract, different arguments: the
        // address still follows only from (caller, salt).
        bytes32 other = keccak256("dvn.fee.lib.v1");
        address predictedOther = deployer.addressOf(ALICE, other);
        vm.prank(ALICE);
        address second = deployer.deploy(
            other,
            abi.encodePacked(type(BiggerPayload).creationCode, abi.encode(bytes("a much longer blob"), BOB))
        );
        assertEq(second, predictedOther, "second address does not match the prediction");
        assertTrue(first != second, "distinct salts collided");
    }

    function testSameCallerAndSaltReachOneAddressForAnyCode() public {
        // The direct form of the property: not two salts for two contracts,
        // but one (caller, salt) pair deploying different code in two
        // histories, meeting at one address.
        address predicted = deployer.addressOf(ALICE, SALT);

        uint256 snapshot = vm.snapshotState();
        vm.prank(ALICE);
        assertEq(
            deployer.deploy(SALT, abi.encodePacked(type(Payload).creationCode, abi.encode(1))),
            predicted,
            "first history missed the prediction"
        );

        assertTrue(vm.revertToState(snapshot), "snapshot revert failed");
        vm.prank(ALICE);
        assertEq(
            deployer.deploy(
                SALT,
                abi.encodePacked(type(BiggerPayload).creationCode, abi.encode(bytes("other code entirely"), BOB))
            ),
            predicted,
            "second history missed the prediction"
        );
    }

    function testAddressIsIndependentOfChainAndNonce() public {
        // Same deployer address, same caller, same salt: the prediction must
        // survive a different chain id and a bumped account nonce, which is the
        // whole reason for not using plain CREATE.
        address predicted = deployer.addressOf(ALICE, SALT);

        vm.chainId(4242);
        vm.setNonce(ALICE, 17);
        assertEq(deployer.addressOf(ALICE, SALT), predicted, "prediction moved with chain id or nonce");

        vm.prank(ALICE);
        assertEq(
            deployer.deploy(SALT, abi.encodePacked(type(Payload).creationCode, abi.encode(7))),
            predicted,
            "deployment moved with chain id or nonce"
        );
        assertEq(Payload(predicted).value(), 7, "constructor argument lost");
    }

    function testSaltsAreNamespacedPerCaller() public {
        // Without this an unrelated account could occupy the address we intend
        // to use on a chain we have not deployed to yet.
        assertTrue(
            deployer.addressOf(ALICE, SALT) != deployer.addressOf(BOB, SALT),
            "one salt reaches the same address for two callers"
        );

        vm.prank(BOB);
        deployer.deploy(SALT, abi.encodePacked(type(Payload).creationCode, abi.encode(1)));

        // Bob taking his own SALT leaves Alice's untouched.
        vm.prank(ALICE);
        address aliceTarget = deployer.deploy(SALT, abi.encodePacked(type(Payload).creationCode, abi.encode(2)));
        assertEq(aliceTarget, deployer.addressOf(ALICE, SALT), "Alice's address was affected by Bob");
        assertEq(Payload(aliceTarget).value(), 2, "wrong contract at Alice's address");
    }

    function testRedeployingASaltReverts() public {
        vm.prank(ALICE);
        deployer.deploy(SALT, abi.encodePacked(type(Payload).creationCode, abi.encode(1)));

        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(ICreate3Deployer.SaltAlreadyUsed.selector, SALT));
        deployer.deploy(SALT, abi.encodePacked(type(Payload).creationCode, abi.encode(2)));
    }

    function testRevertingConstructorLeavesNothingBehindAndBubbles() public {
        // The reason survives: OpenZeppelin's proxy copies the return data and reverts
        // rather than swallowing it, which is why the library is worth using.
        vm.prank(ALICE);
        vm.expectRevert(bytes("no"));
        deployer.deploy(SALT, type(Reverter).creationCode);

        // The salt stays usable: nothing was recorded and no code exists.
        assertEq(deployer.addressOf(ALICE, SALT).code.length, 0, "code left at the address");
        vm.prank(ALICE);
        deployer.deploy(SALT, abi.encodePacked(type(Payload).creationCode, abi.encode(3)));
        assertEq(Payload(deployer.addressOf(ALICE, SALT)).value(), 3, "salt unusable after a failure");
    }

    function testEmptyCreationCodeReverts() public {
        vm.prank(ALICE);
        vm.expectRevert(Create3.Create3EmptyBytecode.selector);
        deployer.deploy(SALT, "");
    }

    function testEmptyRuntimeRevertsAndTheSaltStaysUsable() public {
        // PUSH1 0 PUSH1 0 RETURN: init code that succeeds returning no code.
        // Accepting it would spend the child on an empty account, after which
        // a retry passes the salt check but dies inside OpenZeppelin.
        vm.prank(ALICE);
        vm.expectRevert(ICreate3Deployer.EmptyRuntimeCode.selector);
        deployer.deploy(SALT, hex"60006000f3");

        // The revert rolled the child back too, so the salt still works.
        vm.prank(ALICE);
        deployer.deploy(SALT, abi.encodePacked(type(Payload).creationCode, abi.encode(4)));
        assertEq(Payload(deployer.addressOf(ALICE, SALT)).value(), 4, "salt unusable after the revert");
    }

    function testSendingValueIsRefused() public {
        // Deliberately not payable: nothing here deploys a payable constructor,
        // so value could only be refunded or trapped.
        vm.deal(ALICE, 1 ether);
        vm.prank(ALICE);
        // solhint-disable-next-line avoid-low-level-calls
        (bool ok, ) = address(deployer).call{value: 1 ether}(
            abi.encodeCall(
                ICreate3Deployer.deploy,
                (SALT, abi.encodePacked(type(Payload).creationCode, abi.encode(1)))
            )
        );
        assertFalse(ok, "deploy accepted value");
        assertEq(deployer.addressOf(ALICE, SALT).code.length, 0, "deployed anyway");
    }

    function testPredictionMatchesTheDerivationByHand() public view {
        // Derived here rather than by calling the contract, so the two-step
        // formula is pinned: CREATE2 for the proxy, then its nonce-1 CREATE.
        bytes32 effective = keccak256(abi.encode(ALICE, SALT));
        address child = Create2.computeAddress(effective, keccak256(PROXY_INIT_CODE), address(deployer));
        address expected = address(uint160(uint256(keccak256(abi.encodePacked(hex"d694", child, hex"01")))));
        assertEq(deployer.addressOf(ALICE, SALT), expected, "address derivation drifted");
    }
}
