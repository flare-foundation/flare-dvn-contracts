# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added
  - `FdcVerifierDVN` — LayerZero V2 destination-side DVN verifier backed by a
    Flare FDC `EVMTransaction` attestation, deployed once per destination
    chain. Verifies the source `PacketSent` proof against the destination
    `Relay` Merkle root and forwards to `ReceiveUln302.verify`.
    - Validates attestation type, requested log shape, transaction success,
      `PacketSent` topic, packet version, and destination EID.
    - Source chains are configured per LayerZero endpoint id
      (`addSourceConfig`/`removeSourceConfig`: FDC source id, source
      Endpoint, required confirmations), so one instance covers all inbound
      pathways instead of one instance per (source, destination) pair.
    - Forwards the `Relay` verification fee (`protocolFeeInWei`) via a
      `payable` `verifyPacket`, so a future non-zero fee cannot brick
      verification.
    - A source config's `requiredConfirmations` is a floor: stronger proofs
      are accepted and the proven value is forwarded to `ReceiveUln302`, so
      OApps whose receive-ULN needs more than the floor can still be served.
      The send side rejects a quote/job requesting more than FDC can prove
      (`uint16`, i.e. > 65,535 confirmations) with `ConfirmationsExceedFdcMax`.
    - Guards submissions on the DVN's live `ReceiveUln302` vote: a submission
      must create or strengthen the vote; a redundant or weaker one reverts
      (`AlreadyVerified`), refunding the Relay fee, and an active vote can
      never be downgraded. Re-verification stays possible after
      `commitVerification` consumes the vote (the `nilify` recovery flow).
    - Records each verified packet key (`keccak256(headerHash, payloadHash)`)
      in `hasEverVerified` as a permanent historical record. The off-chain worker's
      dedup probe is
      `needsVerification(headerHash, payloadHash, minConfirmations)`, which
      reads the live `ReceiveUln302.hashLookup` vote (via the
      `IReceiveUlnLookup` projection) and mirrors the on-chain guard —
      `hasEverVerified` must not be used as that signal.
    - Upgradeable: `FdcVerifierDVN` is a UUPS implementation behind an
      `ERC1967Proxy` (`FdcVerifierDVNProxy`), initialized via `initialize`
      rather than a constructor. `upgradeToAndCall` is `onlyOwnerWithTimelock`,
      so the verification logic can be replaced only by governance and only
      after the public timelock delay — the address OApps configure stays
      stable across fixes. Authenticity therefore trusts the Flare validator
      set plus governance's timelocked upgrade authority. Storage is
      append-only across upgrades.
    - Governance: owner (governance multisig) is set via `initialize`'s
      `_initialOwner`; ownership transfer is two-step
      (`Ownable2StepUpgradeable`). `addSourceConfig` and `upgradeToAndCall` are
      timelocked via `OwnableWithTimelock` (adapted from flare-smart-accounts;
      queue/execute/cancel, max 7 days, duration 0 disables);
      `removeSourceConfig` is deliberately immediate and blocks new votes for a
      pathway (not a complete kill switch — votes already stored in
      `ReceiveUln302` survive; see the incident-response notes in AGENTS.md).
      `renounceOwnership` reverts on both `FdcVerifierDVN` and `FdcDVNFeeLib` —
      the permanent multisig can rotate via the two-step transfer but can never
      orphan a contract.
    - Pause: a role-gated circuit breaker (`PausableWithRoles`, adapted from
      flare-smart-accounts) guards `verifyPacket`. Pausers `pause` and unpausers
      `unpause` immediately (fast incident response, before the Relay fee is
      spent); managing the pauser/unpauser sets
      (`addPausers`/`removePausers`/`addUnpausers`/`removeUnpausers`) is
      `onlyOwnerWithTimelock`. Pause state lives at a dedicated ERC-7201 slot.
      The send side is not paused (stop it granularly via `setMessageLib`).
    - Send side: implements `ILayerZeroDVN` (`getFee`/`assignJob`) so the
      same address can be an OApp's send-config DVN; `assignJob` is
      restricted to allowlisted message libraries (`setMessageLib`), and
      rejects any `msg.value` (`NonZeroValue`) since the DVN is paid via
      `getFee` and has no native-recovery path. Accrued fees are collected
      via the `withdrawFee` passthrough to the
      send library. Pricing is delegated to an owner-set fee lib
      (`setFeeLib`, `IFdcDVNFeeLib`) so the model can evolve without
      redeploying the DVN; while none is configured, jobs are accepted and
      quoted at zero.
  - `FdcDVNFeeLib` — the pricing hook implementation (one instance per
    chain): `max(gasUnits * dstGasPrice * dstUsd / srcUsd * multiplier,
    floorUsd / srcUsd)` per destination (the multiplier is a margin and must
    be >= 1x / 10000 bps), with native USD prices read live
    from FTSO where a feed id is configured (Flare chains; read through
    `IFtsoV2`, a view projection of the production payable interface,
    sound for zero-fee core feeds) or pushed by the updater role elsewhere;
    destination gas prices are always updater-pushed. Quotes revert on
    stale inputs or unconfigured destinations (fail-safe). Every push carries
    an `observedAt` timestamp (when the updater read the market); pushes with
    future, already-stale, or non-monotonic observations are rejected, and
    quote freshness is measured from the observation — a mempool-delayed
    transaction cannot masquerade as fresh, and a reordered older observation
    can never overwrite a newer one. Optional owner-set
    `[min, max]` sanity bounds on each pushed value
    (`setGasPriceBounds`/`setDstNativeUsdBounds`/`setSrcNativeUsdBounds`),
    enforced at push time and re-checked inside `getFee` against the current
    band (so tightening bounds during incident recovery rejects an already
    stored out-of-range value at once), cap the damage a compromised or buggy
    updater key can do. FTSO-read prices are never bounds-checked. Native
    token decimals are explicit — `srcNativeDecimals` fixed at construction,
    `dstNativeDecimals` per destination (both 1..36) — so the quote scales by
    `10^srcDecimals / 10^dstDecimals` and source/destination need not share
    the same decimals (18/18 reduces to the plain USD ratio).
  - `IFdcVerifierDVN` public interface (extends `ILayerZeroDVN`; events,
    errors, getters) and the `IFdcDVNFeeLib` pricing interface under
    `contracts/userInterfaces`.
  - Foundry + Soldeer project setup (solc 0.8.35, `via_ir`, EVM target
    `cancun`).
  - `solhint` configuration and lint scripts.
  - GitLab CI pipeline (lint, typecheck, format check, test, coverage,
    security scanners, upgrade-safety validation).
  - Upgrade-safety tooling: a dedicated `upgrade_validation` Foundry profile
    emits build-info consumed by the OpenZeppelin `upgrades-core` validator
    (`pnpm validate-upgrade`), and `test/StorageNamespaces.t.sol` pins each
    ERC-7201 namespace slot to its documented id. The validator job blocks on
    failure; once the first implementation is deployed it also gains a
    storage-layout diff against the frozen deployed build-info.
  - Deployment tooling: per-network
    chain-config JSONs, a forge deploy script that deploys and wires the DVN
    (source configs, send-lib allowlist, pause roles, timelock, governance
    handover), a
    bash wrapper (`pnpm deploy_dvn <network>`), and a TypeScript helper that
    records deployed addresses in `deployment/deploys/<network>.json`.
  - TypeScript toolchain for the deployment helpers (tsx, strict tsconfig,
    ESLint, Prettier — Prettier formats TypeScript only, not Solidity).
  - Test suite (100% line coverage) covering the happy path, multi-source
    verification, source-config administration, fee forwarding, the
    no-downgrade vote guard and re-verification lifecycle, every validation
    revert, fuzzed header/tail parsing with an independent hash oracle,
    hand-computed ceil-rounding vectors, bounds/staleness/mode-switch
    lifecycles, and timelock queue lifecycles. An integration suite
    (`test/FdcVerifierDVNUlnIntegration.t.sol`) runs verify -> commit ->
    execute, nilify recovery, confirmation upgrades, and vote-survives-removal
    against the real pinned `EndpointV2`/`ReceiveUln302` (via a test-only
    scoped remapping of OpenZeppelin v4 `Ownable` for the LayerZero
    dependencies), and the FTSO view projection is exercised against a real
    payable-signature feed contract (staticcall semantics, fee fail-safe,
    pushed-price recovery).
