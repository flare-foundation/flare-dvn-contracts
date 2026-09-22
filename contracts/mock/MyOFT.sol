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

    /// A tenth of that: more than a test run needs, and far enough from the
    /// ceiling that reaching it is not a finite number of transactions.
    uint256 public constant MAX_MINT = 10_000 ether;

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
     * @dev No owner check: that would keep the bottleneck this exists to
     *      remove. The per-call cap is not about who may mint but about how
     *      far `totalSupply` can be pushed in one transaction - an uncapped
     *      mint of the remaining headroom would make every later `_mint`
     *      revert, and `_credit` mints, so the chain could never receive a
     *      packet again. The cap does not apply there: arrivals go through
     *      `_mint` directly.
     * @param _to Recipient.
     * @param _amount Amount, in the token's 18 decimals, at most `MAX_MINT`.
     */
    function mint(
        address _to,
        uint256 _amount
    )
        external
    {
        require(_amount <= MAX_MINT, "mint: at most MAX_MINT per call");
        _mint(_to, _amount);
    }
}
