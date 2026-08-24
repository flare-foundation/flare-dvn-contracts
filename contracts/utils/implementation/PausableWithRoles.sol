// SPDX-License-Identifier: MIT
pragma solidity ^0.8.35;

import {EnumerableSet} from "@openzeppelin/contracts/utils/structs/EnumerableSet.sol";
import {OwnableWithTimelock} from "./OwnableWithTimelock.sol";
import {IPausableWithRoles} from "../../userInterfaces/IPausableWithRoles.sol";
import {IIPausableWithRoles} from "../interface/IIPausableWithRoles.sol";

/**
 * @title PausableWithRoles
 * @notice Adds a role-gated pause switch on top of `OwnableWithTimelock`:
 *         pausers pause and unpausers unpause immediately, while the owner
 *         manages the role sets through the timelock — except unpauser
 *         removal, which is immediate: it can only keep the system paused,
 *         and is the remedy against a compromised unpauser.
 * @dev Adapted from flare-smart-accounts. Uses its own ERC-7201 storage and does
 *      not inherit OpenZeppelin's `Pausable`.
 */
abstract contract PausableWithRoles is OwnableWithTimelock, IIPausableWithRoles {
    using EnumerableSet for EnumerableSet.AddressSet;

    /// @custom:storage-location erc7201:utils.PausableWithRoles.State
    struct PauseState {
        bool paused;
        EnumerableSet.AddressSet pausers;
        EnumerableSet.AddressSet unpausers;
    }

    bytes32 internal constant PAUSE_STATE_POSITION = bytes32(erc7201("utils.PausableWithRoles.State"));

    modifier whenNotPaused() {
        require(!_pauseState().paused, IsPaused());
        _;
    }

    /// @inheritdoc IPausableWithRoles
    function pause()
        external
        virtual
    {
        require(_pauseState().pausers.contains(msg.sender), NotPauser(msg.sender));
        _pauseState().paused = true;
        emit Paused(msg.sender);
    }

    /// @inheritdoc IPausableWithRoles
    function unpause()
        external
        virtual
    {
        require(_pauseState().unpausers.contains(msg.sender), NotUnpauser(msg.sender));
        _pauseState().paused = false;
        emit Unpaused(msg.sender);
    }

    /// @inheritdoc IIPausableWithRoles
    function addPausers(
        address[] calldata _pausers
    )
        external
        virtual
        onlyOwnerWithTimelock
    {
        PauseState storage state = _pauseState();
        for (uint256 i = 0; i < _pausers.length; i++) {
            require(_pausers[i] != address(0), ZeroPauseRoleAccount());
            require(state.pausers.add(_pausers[i]), PauserAlreadyAdded(_pausers[i]));
            emit PauserAdded(_pausers[i]);
        }
    }

    /// @inheritdoc IIPausableWithRoles
    function removePausers(
        address[] calldata _pausers
    )
        external
        virtual
        onlyOwnerWithTimelock
    {
        PauseState storage state = _pauseState();
        for (uint256 i = 0; i < _pausers.length; i++) {
            require(state.pausers.remove(_pausers[i]), NotPauser(_pausers[i]));
            emit PauserRemoved(_pausers[i]);
        }
    }

    /// @inheritdoc IIPausableWithRoles
    function addUnpausers(
        address[] calldata _unpausers
    )
        external
        virtual
        onlyOwnerWithTimelock
    {
        PauseState storage state = _pauseState();
        for (uint256 i = 0; i < _unpausers.length; i++) {
            require(_unpausers[i] != address(0), ZeroPauseRoleAccount());
            require(state.unpausers.add(_unpausers[i]), UnpauserAlreadyAdded(_unpausers[i]));
            emit UnpauserAdded(_unpausers[i]);
        }
    }

    /// @inheritdoc IIPausableWithRoles
    /// @dev Immediate, unlike the other role changes: abusing it can only
    ///      keep the system paused, while delaying it would leave a
    ///      compromised unpauser able to undo every pause for the whole
    ///      timelock window.
    function removeUnpausers(
        address[] calldata _unpausers
    )
        external
        virtual
        onlyOwner
    {
        PauseState storage state = _pauseState();
        for (uint256 i = 0; i < _unpausers.length; i++) {
            require(state.unpausers.remove(_unpausers[i]), NotUnpauser(_unpausers[i]));
            emit UnpauserRemoved(_unpausers[i]);
        }
    }

    /// @inheritdoc IPausableWithRoles
    function isPaused()
        external view
        virtual
        returns (bool)
    {
        return _pauseState().paused;
    }

    /// @inheritdoc IPausableWithRoles
    function isPauser(
        address _account
    )
        external view
        virtual
        returns (bool)
    {
        return _pauseState().pausers.contains(_account);
    }

    /// @inheritdoc IPausableWithRoles
    function isUnpauser(
        address _account
    )
        external view
        virtual
        returns (bool)
    {
        return _pauseState().unpausers.contains(_account);
    }

    /// @inheritdoc IPausableWithRoles
    function getPausers()
        external view
        virtual
        returns (address[] memory)
    {
        return _pauseState().pausers.values();
    }

    /// @inheritdoc IPausableWithRoles
    function getUnpausers()
        external view
        virtual
        returns (address[] memory)
    {
        return _pauseState().unpausers.values();
    }

    function _pauseState()
        internal pure
        returns (PauseState storage _state)
    {
        bytes32 position = PAUSE_STATE_POSITION;
        // solhint-disable-next-line no-inline-assembly
        assembly {
            _state.slot := position
        }
    }
}
