<p align="left">
  <a href="https://flare.network/" target="blank"><img src="https://content.flare.network/Flare-2.svg" width="410" height="106" alt="Flare Logo" /></a>
</p>

# Flare DVN Contracts

LayerZero V2 DVN (Decentralized Verifier Network) smart contracts backed by
Flare's FDC (Flare Data Connector). A DVN proves that a LayerZero packet was
genuinely emitted on the source chain; here that proof reduces to a Flare FDC
`EVMTransaction` attestation checked against the destination chain's `Relay`
Merkle root — so cross-chain messages are secured by the Flare validator set.

Flare sits in the middle as the attestation layer; it is never endpoint A or B.

## Contracts

| Contract | Role |
| --- | --- |
| `FdcVerifierDVN.sol` | Deployed once per destination chain, as a UUPS-upgradeable implementation. **Receive side:** verifies FDC `EVMTransaction` proofs of source `PacketSent` logs from any configured source chain, then calls `ReceiveUln302.verify(header, payloadHash, confirmations)`. **Send side:** implements `ILayerZeroDVN` (`getFee`/`assignJob`) so the same address can be an OApp's send-config DVN. |
| `FdcVerifierDVNProxy.sol` | The `ERC1967` proxy that fronts the verifier — the stable address OApps configure; upgrades go through the verifier's timelocked `upgradeToAndCall`. |
| `FdcDVNFeeLib.sol` | Send-side pricing hook (one instance per chain), set on the DVN via `setFeeLib`. |

`FdcVerifierDVN`'s receive side answers exactly one question: *does this FDC
proof prove that this exact LayerZero packet was emitted by a configured source
chain's Endpoint, to this chain, with at least that source's required
confirmations?* If yes, it forwards to LayerZero's `ReceiveUln302`. Supported
source chains are configured per LayerZero endpoint id, so one contract per
destination chain covers all inbound pathways. It also acts as the send-side
DVN, priced by `FdcDVNFeeLib` in this repo; the off-chain attestation, the
relayer, and message delivery live in other repositories.

## Development and contribution

For more on the Flare Data Connector, see the
[developer hub — FDC overview](https://dev.flare.network/fdc/overview/).

You can also reach out to us on [discord](https://discord.com/invite/flarenetwork).

If you're interested in contributing, please see [CONTRIBUTING.md](./CONTRIBUTING.md).

## Security

If you have found a possible vulnerability please see [SECURITY.md](./SECURITY.md).
