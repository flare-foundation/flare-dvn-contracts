<p align="left">
  <a href="https://flare.network/" target="blank"><img src="https://content.flare.network/Flare-2.svg" width="410" height="106" alt="Flare Logo" /></a>
</p>

# Flare DVN Contracts

LayerZero V2 DVN (Decentralized Verifier Network) smart contracts backed by
the FDC (Flare Data Connector). A DVN proves that a LayerZero packet was
genuinely emitted on the source chain; here that proof reduces to an FDC
`EVMTransaction` attestation checked against the destination chain's `Relay`
Merkle root — so cross-chain messages inherit the security of Flare's
signing-policy voter set, the weighted data providers whose signatures the
`Relay` checks against a threshold.

Governance can upgrade these contracts on any chain. Upgrades traverse the
owner timelock only while a nonzero duration is configured; every proxy
initializes at zero (immediate execution), so production deployments must set
one explicitly. A non-Flare destination reads from a mirror `Relay`: relaying
roots to it is permissionless and an accepted root is still authenticated by
those same signatures, so the mirror adds a liveness dependency (it must be
kept current), trust that it was initialized with Flare's genuine signing
policy, and trust in its own proxy admin, which can replace the verifying code
outright.

## Contracts

| Contract | Role |
| --- | --- |
| `FdcVerifierDVN.sol` | Deployed once per destination chain, as a UUPS-upgradeable implementation. **Receive side:** verifies FDC `EVMTransaction` proofs of source `PacketSent` logs from any configured source chain, then calls `ReceiveUln302.verify(header, payloadHash, confirmations)`. **Send side:** implements `ILayerZeroDVN` (`getFee`/`assignJob`) so the same address can be an OApp's send-config DVN. |
| `FdcVerifierDVNProxy.sol` | The `ERC1967` proxy that fronts the verifier — the stable address OApps configure; upgrades go through the verifier's owner-timelock `upgradeToAndCall` path. |
| `FdcDVNFeeLib.sol` | Send-side pricing hook (one instance per chain), set on the DVN via `setFeeLib`. |
| `FdcDVNFeeLibProxy.sol` | The `ERC1967` proxy that fronts the fee lib. |
| `FtsoV2PriceStore.sol` | On non-Flare chains, a Merkle-proven store of the source-native/USD FTSO price that the fee lib's fixed-USD term reads. |
| `FtsoV2PriceStoreProxy.sol` | The `ERC1967` proxy that fronts the price store. |

`FdcVerifierDVN`'s receive side answers one question: *does this FDC proof prove
that this exact LayerZero packet was emitted by a configured source chain's
Endpoint, to this chain, with at least that source's required confirmations?*
Source chains are configured per LayerZero endpoint id, so one contract per
destination chain covers all inbound pathways. The off-chain attestation, the
relayer, and message delivery live in other repositories.

On the send side, `FdcDVNFeeLib` prices each job from LayerZero's on-chain
`PriceFeed` (the destination-gas legs) plus a per-destination fixed-USD term
converted at a source-native/USD FTSO price — read live on Flare chains, or
from `FtsoV2PriceStore` on non-Flare chains.

## Development and contribution

For more on the Flare Data Connector, see the
[developer hub — FDC overview](https://dev.flare.network/fdc/overview/).

You can also reach out to us on [discord](https://discord.com/invite/flarenetwork).

If you're interested in contributing, please see [CONTRIBUTING.md](./CONTRIBUTING.md).

## Security

If you have found a possible vulnerability please see [SECURITY.md](./SECURITY.md).
