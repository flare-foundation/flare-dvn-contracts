# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- `FdcVerifierDVN` — UUPS verifier (behind `FdcVerifierDVNProxy`) that proves a
  source `PacketSent` with an FDC `EVMTransaction` attestation and forwards the
  vote to `ReceiveUln302`. Sources configured per LayerZero endpoint id; a
  submission may only create or strengthen the live vote.
- Send side: implements `ILayerZeroDVN` (`getFee`/`assignJob`), restricted to
  allowlisted message libraries, pricing delegated to a replaceable fee lib.
- Governance: two-step ownership; `addSourceConfig`, `upgradeToAndCall`, and
  pause-role changes are timelocked; `removeSourceConfig` and pause/unpause are
  immediate; `renounceOwnership` reverts.
- Pause: role-gated circuit breaker (`PausableWithRoles`) guarding `verifyPacket`.
- `FdcDVNFeeLib` — send-side pricing from FTSO or updater-pushed values, with
  observation-time freshness, optional sanity bounds, and native-decimal scaling.
- Public interfaces under `contracts/userInterfaces`.
- Foundry + Soldeer setup, per-network deployment tooling with governance
  handover, and a TypeScript deployment helper toolchain.
- GitLab CI (lint, typecheck, format, test, coverage, spellcheck, scanners) and
  blocking OpenZeppelin upgrade-safety validation.
- Foundry unit + integration suites (incl. the real pinned `EndpointV2`/
  `ReceiveUln302` and an FTSO view projection).
