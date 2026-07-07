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

| Contract | Side | Role |
| --- | --- | --- |
| `FdcVerifierDVN.sol` | destination | Verifies an FDC `EVMTransaction` proof of the source `PacketSent`, then calls `ReceiveUln302.verify(header, payloadHash, confirmations)`. |

`FdcVerifierDVN` answers exactly one question: *does this FDC proof prove that
this exact LayerZero packet was emitted by the expected source Endpoint, from
the expected source EID, to the expected destination EID, with the expected
confirmations?* If yes, it forwards to LayerZero's `ReceiveUln302`. Everything
else (source-side fee/job accounting, off-chain attestation and delivery) lives
in other repositories.

## Development and contribution

For more on the Flare Data Connector, see the
[developer hub — FDC overview](https://dev.flare.network/fdc/overview/).

You can also reach out to us on [discord](https://discord.com/invite/flarenetwork).

If you're interested in contributing, please see [CONTRIBUTING.md](./CONTRIBUTING.md).

## Security

If you have found a possible vulnerability please see [SECURITY.md](./SECURITY.md).
