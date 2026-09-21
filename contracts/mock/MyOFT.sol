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
 *      `contracts/dvn` references it. The whole supply is minted to the
 *      delegate at construction - the same address that owns the token and
 *      configures it on the endpoint - so one account owns it, wires it and
 *      hands out test balances. A test token needs no issuance policy, and a
 *      mint function would be one more thing to govern.
 */
contract MyOFT is OFT {
    /// Enough to fund a long test campaign without a faucet.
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
}
