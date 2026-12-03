<p align="left">
  <a href="https://flare.network/" target="blank"><img src="https://content.flare.network/Flare-2.svg" width="300" alt="Flare Logo" /></a>
</p>

# Flare DVN Contracts

LayerZero V2 DVN (Decentralized Verifier Network) smart contracts backed by
the FDC (Flare Data Connector). A DVN proves that a LayerZero packet was
genuinely emitted on the source chain; here that proof is an FDC
`EVMTransaction` attestation checked against the destination chain's `Relay`
Merkle root — so cross-chain messages inherit the security of Flare's
signing-policy voter set, the weighted data providers whose signatures the
`Relay` checks against a threshold. That reduction is conditional: it holds
while the `Relay` and these contracts run their intended implementations,
were initialized correctly, and have honest upgrade owners. See the
[trust model](docs/specs/TrustModel.md) for the full statement.

Governance can upgrade these contracts on any chain. Upgrades traverse the
owner timelock only while a nonzero duration is configured; every proxy
initializes at zero (immediate execution), so production deployments must set
one explicitly.

A `Relay`'s mode is set by `signingPolicySetter`, not by which chain it sits
on: a **setter/home** Relay holds roots natively, and every other deployment
is a **mirror** that roots are relayed onto. Relaying is permissionless and
an accepted root still carries the same signatures, so authenticity still
reduces to the voter set — but a mirror adds its liveness and its initial
signing policy to what must be trusted. Both modes are UUPS proxies whose
per-chain upgrade owner can replace the verifying code outright.

## Documentation

- [Specifications](docs/specs/index.md) — architecture, message lifecycle,
  trust model, fee model, integration guide, API reference
- [Deployment guide](docs/deployment.md)
- [Development guide](docs/development.md) — storage and upgrade safety
- [Operator runbook](docs/operations.md)

## Contracts

| Contract | Role |
| --- | --- |
| `FdcVerifierDVN.sol` | One live instance per stack (production, and staging where deployed), as a UUPS-upgradeable implementation. **Receive side:** verifies FDC `EVMTransaction` proofs of the `JobAssigned` logs its instances on configured source chains write, then calls `ReceiveUln302.verify(header, payloadHash, confirmations)`. **Send side:** implements `ILayerZeroDVN` (`getFee`/`assignJob`) so the same address can be an OApp's send-config DVN; `assignJob` logs each job as `JobAssigned`. |
| `FdcVerifierDVNProxy.sol` | The `ERC1967` proxy that fronts the verifier — the stable address OApps configure; upgrades go through the verifier's owner-timelock `upgradeToAndCall` path. |
| `FdcDVNFeeLib.sol` | Send-side pricing hook (one instance per stack), set on the DVN via `setFeeLib`. |
| `FdcDVNFeeLibProxy.sol` | The `ERC1967` proxy that fronts the fee lib. |

`FdcVerifierDVN`'s receive side answers one question: *does this FDC proof prove
that a configured source chain's instance of this DVN was assigned this exact
LayerZero packet, inside the Endpoint send that emitted it, to this chain,
with at least that source's required confirmations?*
Source chains are configured per LayerZero endpoint id, so one contract per
destination chain covers all inbound pathways. The off-chain attestation, the
relayer, and message delivery live in other repositories.

On the send side, `FdcDVNFeeLib` prices each job from LayerZero's on-chain
`PriceFeed`: a `verifyPacket` gas leg, an FDC root-relaying gas leg (skipped
for the configured FDC home chain, whose canonical `Relay` already holds the
root), a per-destination `minFeeWei` floor on those two gas legs, and a
per-destination fixed-USD term added on top, converted at the PriceFeed's own
source-native USD price.

## Development and contribution

For more on the Flare Data Connector, see the
[developer hub — FDC overview](https://dev.flare.network/fdc/overview/).

You can also reach out to us on [discord](https://discord.com/invite/flarenetwork).

If you're interested in contributing, please see [CONTRIBUTING.md](./CONTRIBUTING.md).

## Security

If you have found a possible vulnerability please see [SECURITY.md](./SECURITY.md).
