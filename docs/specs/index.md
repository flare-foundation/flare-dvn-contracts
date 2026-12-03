# Flare FDC DVN

Specification documents for the LayerZero V2 DVN in this repository: a
verifier that proves, using a Flare Data Connector (FDC) attestation, the
job its own source-chain instance logged when the send library assigned
it, and forwards the resulting vote to `ReceiveUln302` on the destination
chain.

These docs describe protocol-level behavior and the contracts that
implement it. Where a doc cites a contract, the link goes to the actual
`.sol` file in this repo, which is the source of truth. Deployment
addresses and per-chain configuration values are deliberately not restated
here; they live in `deployment/chain-config/*.json`, in
`deployment/deploys/*.json`, and in the contracts' own getters. Protocol
constants that an integrator has to reason about — the FDC protocol id and
the 65,535 confirmation ceiling — are stated where they matter.

## What it is, in one paragraph

The usual DVN shape is a signature relay: an off-chain quorum watches the
source chain and signs an attestation, and the on-chain contract checks
those signatures — that is what LayerZero's own reference DVN does. This
one instead proves the job **on-chain** from an FDC attestation of the
source transaction, so verification reduces to Flare's signing-policy
voter set rather than to a DVN operator's own signers, conditional on the
`Relay` it reads and on its own instance on the source chain (see [the
trust model](./TrustModel.md)). The trade is
that it inherits FDC's coverage and cadence, and that chains other than
the FDC home need a mirror `Relay` to verify roots against.

## Reading order

- [Architecture](./Architecture.md) — the two contracts, what they hold,
  how they are configured, and what is deterministic about their
  addresses
- [Message lifecycle](./MessageLifecycle.md) — end-to-end life of one
  message, from `send` to execution, including recovery and fee custody
- [Trust model](./TrustModel.md) — who must be honest for a verification
  to be sound, what is assumed, and which risks are accepted
- [Fee model](./FeeModel.md) — what a packet costs and why each term
  exists
- [Integration guide](./Integration.md) — for OApp developers listing
  this DVN
- [API reference](./ApiReference.md) — pointer index into the public
  interfaces

Operational documents live one level up: [deployment](../deployment.md)
— including the chain-config schema, current readiness, and `Relay`
onboarding — and the [operator runbook](../operations.md), which covers
monitoring, incident levers, upgrades and `Relay` migrations.

## Actors

| Actor | Role | Runs on |
|---|---|---|
| OApp (e.g. an OFT) | sends and receives application messages | every chain |
| `EndpointV2` | LayerZero entry point; emits `PacketSent`, delivers `lzReceive` | every chain |
| `SendUln302` | send library: prices and accrues worker fees | source |
| `ReceiveUln302` | receive library: tallies DVN votes, commits | destination |
| **`FdcVerifierDVN`** | quotes and sells jobs on the send side, logging each as `JobAssigned`; verifies on the receive side | every chain |
| Executor | calls `lzReceive` to deliver a committed packet | destination |
| DVN worker | watches `JobAssigned`, buys an FDC proof of it, calls `verifyPacket` | off-chain |
| FDC and `Relay` | Flare attestation and its Merkle root, canonical or mirrored | Flare, destination |

One asymmetry shapes the whole design: **the DVN is paid on the source
chain at send time, but spends gas on the destination chain at verify
time** — two chains, two tokens, two moments.
