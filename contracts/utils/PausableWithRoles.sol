// SPDX-License-Identifier: MIT
pragma solidity ^0.8.27;

import {EnumerableSet} from "@openzeppelin/contracts/utils/structs/EnumerableSet.sol";
import {OwnableWithTimelock} from "./OwnableWithTimelock.sol";
import {IPausableWithRoles} from "../userInterfaces/IPausableWithRoles.sol";

/**
 * @title PausableWithRoles
 * @notice Adds a role-gated pause switch on top of `OwnableWithTimelock`.
 * @dev Adapted from flare-smart-accounts. Pausers pause and unpausers unpause
 *      immediately for fast incident response; the owner manages both role sets
 *      through the timelock. State lives at a dedicated ERC-7201 slot, distinct
 *      from the inherited timelock slot, so the names are prefixed to avoid
 *      collision with `OwnableWithTimelock`'s own storage accessor.
 */
abstract contract PausableWithRoles is OwnableWithTimelock, IPausableWithRoles {
    using EnumerableSet for EnumerableSet.AddressSet;

    /// @custom:storage-location erc7201:utils.PausableWithRoles.State
    struct PauseState {
        bool paused;
        EnumerableSet.AddressSet pausers;
        EnumerableSet.AddressSet unpausers;
    }

    bytes32 internal constant PAUSE_STATE_POSITION = keccak256(
        abi.encode(uint256(keccak256("utils.PausableWithRoles.State")) - 1)
    ) & ~bytes32(uint256(0xff));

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

    /// @inheritdoc IPausableWithRoles
    function addPausers(
        address[] calldata _pausers
    )
        external
        virtual
        onlyOwnerWithTimelock
    {
        PauseState storage state = _pauseState();
        for (uint256 i = 0; i < _pausers.length; i++) {
            require(state.pausers.add(_pausers[i]), PauserAlreadyAdded(_pausers[i]));
            emit PauserAdded(_pausers[i]);
        }
    }

    /// @inheritdoc IPausableWithRoles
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

    /// @inheritdoc IPausableWithRoles
    function addUnpausers(
        address[] calldata _unpausers
    )
        external
        virtual
        onlyOwnerWithTimelock
    {
        PauseState storage state = _pauseState();
        for (uint256 i = 0; i < _unpausers.length; i++) {
            require(state.unpausers.add(_unpausers[i]), UnpauserAlreadyAdded(_unpausers[i]));
            emit UnpauserAdded(_unpausers[i]);
        }
    }

    /// @inheritdoc IPausableWithRoles
    function removeUnpausers(
        address[] calldata _unpausers
    )
        external
        virtual
        onlyOwnerWithTimelock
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
