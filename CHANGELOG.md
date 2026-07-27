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
- Send side: implements `ILayerZeroDVN` — `getFee` permissionless, `assignJob`
  restricted to allowlisted message libraries, both rejecting non-empty
  per-DVN options; pricing delegated to a replaceable fee lib.
- Governance: two-step ownership; `addSourceConfig`, `upgradeToAndCall`,
  `setTimelockDuration`, and pause-role changes are timelocked;
  `removeSourceConfig`, pause/unpause, and the send/pricing wiring are
  immediate; `renounceOwnership` reverts (disabled in the ownership base, so
  every contract built on it inherits the guarantee).
- Pause: role-gated circuit breaker (`PausableWithRoles`) guarding `verifyPacket`.
- `FdcDVNFeeLib` — send-side pricing from LayerZero's on-chain PriceFeed (gas
  legs) plus FTSO (USD leg), with fail-closed guards on detectably broken
  inputs (zero gas quotes, stale or future-dated USD prices). Initialized
  with its full global pricing configuration; per-destination configs added
  per route.
- `FtsoV2PriceStore` — proof-backed single-feed FTSO price store for chains
  without FTSO (UUPS): permissionless publishing verified against the
  chain's `Relay` for its protocol fee, round schedule read from the Relay
  itself, values served through FtsoV2's `getFeedByIdInWei` selector and
  return shape (declared `view` where the real one is `payable`).
- Public interfaces under `contracts/userInterfaces`; contracts organized
  into `dvn/` and `ftso/` domain folders.
- Foundry + Soldeer setup, a config-driven `DeployDvnStack` script (store +
  fee lib + DVN + pricing/source configs + roles + timelock + governance
  handover in one run, with reuse of existing contracts), and a TypeScript
  deployment helper toolchain.
- GitLab CI (lint, typecheck, format, test, coverage, spellcheck, scanners) and
  blocking OpenZeppelin upgrade-safety validation.
- Foundry unit + integration suites (incl. the real pinned `EndpointV2`/
  `ReceiveUln302` and an FTSO view projection).
