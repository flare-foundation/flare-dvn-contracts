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
- Governance: one-step ownership, renunciation disabled; `setSrcConfigs`,
  `addMessageLibs`, `setFeeLib`, `setReceiveUln302`, `setDstConfigs`,
  `setVerifyGas`, `setRootRelayGas`, `setPriceFeed`, `withdrawFee`,
  `upgradeToAndCall`, `setTimelockDuration`, and pause-role changes are
  timelocked, except `removeUnpausers` — immediate, as the remedy against a
  compromised unpauser; the removals (`removeSrcConfigs`,
  `removeMessageLibs`, `removeDstConfigs`) and pause/unpause are immediate;
  `renounceOwnership` reverts. The config setters take arrays, so
  onboarding a mesh is one
  queued call per contract, and `setSrcConfigs` is an upsert - a live
  source is corrected in place rather than removed first. The fee lib cannot
  be cleared and cannot quote zero. Governance could still install a
  different fee library or upgrade the verifier, so this is a property of
  the current implementation rather than a guarantee against the owner.
- Pause: role-gated circuit breaker (`PausableWithRoles`) guarding
  `verifyPacket`, `getFee` and `assignJob` - a mesh-wide kill switch, meant
  to be applied to every instance, so a quote requested while paused fails
  rather than advertising a paused route.
- Enumerable configuration surfaces: `getConfiguredSrcEids()` on the
  verifier and `getConfiguredDstEids()` on the fee lib, so the trusted
  sources and priced destinations are on-chain facts rather than event
  replays.
- `FdcDVNFeeLib` — send-side pricing from LayerZero's on-chain PriceFeed
  for the live gas and price inputs, over its own configured parameters
  (`fixedUsd`, `minFeeWei`, the gas and calldata budgets,
  `srcNativeDecimals`, `fdcHomeEid`): a destination `verifyPacket` gas leg,
  an FDC Merkle-root relaying
  gas leg (skipped for the configured `fdcHomeEid`, whose canonical `Relay`
  already holds the root), a per-destination `minFeeWei` floor on the two
  gas legs, and a per-destination fixed-USD term added on top, converted at
  the PriceFeed's own `nativeTokenPriceUSD`. `fdcHomeEid` is a config field,
  not a constant: the exempt chain follows whichever FDC instance the mesh
  reads, and the deploy script cross-checks it against
  `Relay.signingPolicySetter()`. Gas inputs are global, sized for the
  supported worst case rather than measured per destination — the work is
  logically the same wherever the packet lands, though actual gas moves with
  the Relay and ULN implementations and the chain's own pricing. `fixedUsd`
  is per destination and must be
  nonzero, being the only margin over modelled cost. PriceFeed inputs split
  between prices its owner or an approved updater writes and model settings
  only the owner sets, on an upgradeable feed. Fail-closed on zero gas
  quotes and a zero USD price; no PriceFeed input carries a timestamp, so
  staleness is not detectable on-chain.
- Public interfaces under `contracts/userInterfaces`; contracts organized into
  a `dvn/` domain folder.
- Foundry + Soldeer setup, a config-driven `DeployDvnStack` script (fee lib +
  DVN + pricing/source configs + roles + timelock + governance handover in
  one run; the DVN lands at a CREATE3 address shared by every chain in its
  mesh (mainnet and testnet meshes have separate addresses), minted
  through flare-smart-contracts-v2's `Create3Factory`, the fee
  lib is an ordinary per-chain deployment, and a rerun after a confirmed
  pre-DVN failure deploys fresh rather than reusing), and a TypeScript
  deployment helper toolchain - post-broadcast on-chain verification reads
  the deployed stack back and gates the address record.
- GitLab CI (lint, typecheck, format, test, coverage, spellcheck, scanners) and
  blocking OpenZeppelin upgrade-safety validation.
- Foundry unit + integration suites (incl. the real pinned `EndpointV2`/
  `ReceiveUln302`).
- Tooling: upgrade CI gate now checks storage layout against a frozen reference build.
