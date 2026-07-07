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
    - Records each verified packet key (`keccak256(headerHash, payloadHash)`)
      in `isVerified` as an off-chain idempotency signal; duplicates are not
      rejected on-chain so packets stay re-verifiable after EndpointV2
      recovery flows (`nilify`).
    - Governance: owner (governance multisig) is set via the constructor's
      `_initialOwner`; ownership transfer is two-step (`Ownable2Step`).
      `addSourceConfig` is timelocked via `OwnableWithTimelock` (ported from
      flare-smart-accounts onto `Ownable2Step`; queue/execute/cancel, max
      7 days, duration 0 disables); `removeSourceConfig` is deliberately
      immediate as the per-pathway kill switch. Verification logic is
      immutable.
  - `IFdcVerifierDVN` public interface (events, errors, getters) under
    `contracts/userInterfaces`.
  - Foundry + Soldeer project setup (solc 0.8.35, `via_ir`, EVM target
    `cancun`).
  - `solhint` configuration and lint scripts.
  - GitLab CI pipeline (lint, test, coverage, security scanners).
  - Test suite (`test/FdcVerifierDVN.t.sol`, 100% line coverage) covering the
    happy path, multi-source verification, source-config administration, fee
    forwarding, idempotent re-verify, every validation revert, and fuzzed
    header parsing.
