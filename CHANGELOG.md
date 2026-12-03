# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a
Changelog](https://keepachangelog.com/en/1.0.0/), and this project adheres to
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- `FdcVerifierDVN` — UUPS verifier (behind `FdcVerifierDVNProxy`) that proves,
  with an FDC `EVMTransaction` attestation, the `JobAssigned` log its source
  instance wrote in `assignJob`, and forwards the vote to `ReceiveUln302`. The
  log holds the packet header, the payload hash and the job's confirmations,
  never the message or the options, so a proof's size does not depend on
  them. `assignJob` logs a job only
  inside the `EndpointV2` send it describes, from the sending OApp's
  selected library; the implementation takes that Endpoint in its
  constructor. Sources configured per LayerZero endpoint id; a
  submission may only create or strengthen the live vote.
- Send side: implements `ILayerZeroDVN` — `getFee` permissionless, `assignJob`
  restricted to allowlisted message libraries, both rejecting non-empty per-DVN
  options; pricing delegated to a replaceable fee lib.
- Governance: one-step ownership with renunciation disabled; trust-expanding
  owner calls are timelocked, removals and pause/unpause immediate; the
  config setters take arrays and `setSrcConfigs` is an upsert. Rules and
  reasoning in `docs/specs/TrustModel.md`.
- Pause: role-gated circuit breaker (`PausableWithRoles`) guarding
  `verifyPacket`, `getFee`, `assignJob` and `needsVerification` - a
  mesh-wide kill switch, meant to be applied to every instance, so a quote
  requested while paused fails rather than advertising a paused route.
- Enumerable configuration surfaces: `getConfiguredSrcEids()` on the
  verifier and `getConfiguredDstEids()` on the fee lib, so the trusted
  sources and priced destinations are on-chain facts rather than event
  replays.
- `FdcDVNFeeLib` — send-side pricing from LayerZero's PriceFeed: a
  `verifyPacket` gas leg, a root-relay gas leg skipped for `fdcHomeEid`, a
  per-destination `minFeeWei` floor and a nonzero `fixedUsd` margin;
  fail-closed on zero quotes. Model in `docs/specs/FeeModel.md`.
- Public interfaces under `contracts/userInterfaces`; contracts organized into
  a `dvn/` domain folder.
- Foundry + Soldeer setup and a config-driven `DeployDvnStack` script — fee
  lib, DVN, configs, roles, timelock and handover in one run, the DVN at a
  CREATE3 address shared across its mesh, and a `<chain>-staging` stack
  beside production at its own address — plus TypeScript post-broadcast
  verification gating the address record. For an upgrade, the same script
  deploys a verifier implementation alone and writes the owner's Safe batch
  that queues it, rehearsed on a fork. Details in `docs/deployment.md`.
- GitLab CI (lint, typecheck, format, test, coverage, spellcheck, scanners) and
  blocking OpenZeppelin upgrade-safety validation.
- Foundry unit + integration suites (incl. the real pinned `EndpointV2`/
  `ReceiveUln302`).
- Tooling: upgrade CI gate now checks storage layout against the frozen reference builds.
