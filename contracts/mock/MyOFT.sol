// SPDX-License-Identifier: MIT
pragma solidity ^0.8.35;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {OFT} from "@layerzerolabs/oft-evm/contracts/OFT.sol";

/**
 * @title MyOFT
 * @notice A LayerZero OFT for exercising the DVN end to end: deployed on two
 *         chains and peered, a send burns here and mints there, and the packet
 *         it emits is what `FdcVerifierDVN` verifies.
 * @dev Testnet only, and not part of the DVN's trust surface - nothing in
 *      `contracts/dvn` references it. Supply here stands for nothing, so
 *      `mint` is open to anyone: a tester who needs a balance should not have
 *      to wait on whoever holds the keys.
 */
contract MyOFT is OFT {
    /// A starting balance for the account that wires the mesh.
    uint256 public constant INITIAL_SUPPLY = 100_000 ether;

    /**
     * @param _name Token name.
     * @param _symbol Token symbol.
     * @param _lzEndpoint The LayerZero EndpointV2 on this chain.
     * @param _delegate Owner, and the endpoint delegate allowed to configure
     *        this OApp's libraries and DVNs.
     */
    constructor(
        string memory _name,
        string memory _symbol,
        address _lzEndpoint,
        address _delegate
    )
        OFT(_name, _symbol, _lzEndpoint, _delegate)
        Ownable(_delegate)
    {
        _mint(_delegate, INITIAL_SUPPLY);
    }

    /**
     * @notice Mints to any address, for anyone who asks.
     * @dev Ungoverned on purpose. An owner-only mint would keep the bottleneck
     *      this exists to remove, and a cap would only mean asking twice.
     * @param _to Recipient.
     * @param _amount Amount, in the token's 18 decimals.
     */
    function mint(
        address _to,
        uint256 _amount
    )
        external
    {
        _mint(_to, _amount);
    }
}
