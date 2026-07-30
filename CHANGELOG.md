# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a
Changelog](https://keepachangelog.com/en/1.0.0/), and this project adheres to
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- `FdcVerifierDVN` — UUPS verifier (behind `FdcVerifierDVNProxy`) that proves a
  source `PacketSent` with an FDC `EVMTransaction` attestation and forwards the
  vote to `ReceiveUln302`. Sources configured per LayerZero endpoint id; a
  submission may only create or strengthen the live vote.
- Send side: implements `ILayerZeroDVN` — `getFee` permissionless, `assignJob`
  restricted to allowlisted message libraries, both rejecting non-empty per-DVN
  options; pricing delegated to a replaceable fee lib.
- Governance: two-step ownership; `addSourceConfig`, `upgradeToAndCall`,
  `setTimelockDuration`, and pause-role changes are timelocked;
  `removeSourceConfig`, pause/unpause, and the send/pricing wiring are
  immediate; `renounceOwnership` reverts. The fee lib cannot be cleared and
  cannot quote zero, so no owner action makes verification free.
- Pause: role-gated circuit breaker (`PausableWithRoles`) guarding
  `verifyPacket`.
- `FdcDVNFeeLib` — send-side pricing entirely from LayerZero's on-chain
  PriceFeed: a destination `verifyPacket` gas leg, an FDC Merkle-root relaying
  gas leg (skipped for the configured `fdcHomeEid`, whose canonical `Relay`
  already holds the root), and a per-destination fixed-USD term converted at
  the PriceFeed's own `nativeTokenPriceUSD`. `fdcHomeEid` is a config field,
  not a constant: the exempt chain follows whichever FDC instance the mesh
  reads, and the deploy script cross-checks it against
  `Relay.signingPolicySetter()`. Gas inputs are global, since the same work
  runs wherever the packet lands; `fixedUsd` is per destination and must be
  nonzero, being the only margin over modelled cost. Fail-closed on zero gas
  quotes and a zero USD price; every PriceFeed input is an updater-pushed
  snapshot with no timestamp, so staleness is not detectable on-chain.
- Public interfaces under `contracts/userInterfaces`; contracts organized into
  a `dvn/` domain folder.
- Foundry + Soldeer setup, a config-driven `DeployDvnStack` script (fee lib +
  DVN + pricing/source configs + roles + timelock + governance handover in one
  run, with reuse of existing contracts), and a TypeScript deployment helper
  toolchain.
- GitLab CI (lint, typecheck, format, test, coverage, spellcheck, scanners) and
  blocking OpenZeppelin upgrade-safety validation.
- Foundry unit + integration suites (incl. the real pinned `EndpointV2`/
  `ReceiveUln302`).
