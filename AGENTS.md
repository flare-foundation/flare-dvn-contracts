# Flare DVN Contracts - Agents Guide

This document provides guidance for AI agents working in the
`flare-dvn-contracts` repository.

## Project Overview

LayerZero V2 DVN (Decentralized Verifier Network) smart contracts backed by
Flare's FDC (Flare Data Connector). A DVN proves that a LayerZero packet was
genuinely emitted on the source chain; here that proof reduces to a Flare FDC
`EVMTransaction` attestation checked against the destination chain's `Relay`
Merkle root, so cross-chain messages are secured by the Flare validator set.
Flare sits in the middle as the attestation layer; it is never endpoint A or B.

`FdcVerifierDVN` (`contracts/implementation/FdcVerifierDVN.sol`) is deployed once per chain
and serves both DVN roles. On the send side it implements `ILayerZeroDVN`:
the send library (`SendUln302`) calls `getFee`/`assignJob` when an OApp
quotes/sends; `assignJob` is restricted to allowlisted message libraries
(`addMessageLibs`/`removeMessageLibs`), and pricing is delegated to an owner-set fee lib
(`setFeeLib`, `IFdcDVNFeeLib`); while none is configured, jobs are accepted
and quoted at zero. On the receive side the off-chain worker proves a source
`PacketSent` log with FDC, then calls `verifyPacket`. The contract checks
that proof against the FDC Merkle root held by the `Relay` on this chain
(Flare's native `Relay`, or a relayed mirror on a non-Flare chain), confirms
the packet came from a configured source chain and its Endpoint, then hands
it to LayerZero's `ReceiveUln302` for delivery.

Supported source chains are configured per LayerZero endpoint id
(`addSourceConfig`/`removeSourceConfig`), so one contract per destination
chain covers all inbound pathways. The owner (governance multisig, two-step +
timelock) manages the per-source configs, the send-side wiring (fee lib,
message-library allowlist, fee withdrawal), and the timelock. The verifier is
a **UUPS-upgradeable** implementation behind a proxy: the verification logic
can be replaced by governance, but only through the same timelocked path as
config changes (see the trust model below).

The off-chain worker lives in another repository; the deployment tooling is
in this one (`deployment/`).

## Tech Stack

- Solidity `^0.8.27`, compiled with solc 0.8.35
- Foundry (`forge`) for build, test, and coverage
- Soldeer for Solidity dependency management
- TypeScript for deployment helpers, run directly through `tsx`
- EVM target: Cancun
- Optimizer enabled with 200 runs and `via_ir = true`
- Package manager for Node tooling: `pnpm`

## Commands

### Setup

```bash
forge soldeer install     # install Solidity dependencies (./dependencies)
pnpm install              # install Node tooling (solhint, eslint, prettier, tsx)
```

### Build and Test

```bash
forge build
forge test
forge test --match-contract <ContractName>     # e.g. FdcVerifierDVNTest
forge test --match-test <testName>              # e.g. testVerifyPacketSuccess
forge test -vvv --match-test <testName>
pnpm coverage    # forge coverage; skips the ULN integration suite (its real
                 # EndpointV2 cannot compile without via_ir, which coverage
                 # disables)
```

Verbosity can be increased with `-v`, `-vv`, `-vvv`, `-vvvv`, or `-vvvvv`.

### Lint, Format, and Type-Check

```bash
pnpm lint-sol            # solhint on contracts + tests + deployment
pnpm lint-sol-contracts  # lint only contracts/
pnpm lint-sol-test       # lint only test/
pnpm lint-sol-deployment # lint only deployment/
pnpm lint:check          # ESLint on TypeScript (fix: pnpm lint:fix)
pnpm format:check        # Prettier on TypeScript (fix: pnpm format:fix)
pnpm typecheck           # tsc --noEmit
pnpm spellcheck          # cspell on contracts, tests, deployment, and docs
```

New words that are legitimate (identifiers, EVM opcodes, project terms) go
in the `words` list of `.vscode/cspell.json`. In CI the `spellcheck` job is
advisory (`allow_failure`), so a stray word surfaces in the pipeline without
blocking a merge.

### Deployment

```bash
pnpm deploy_dvn <network>     # coston2 | sepolia | base-sepolia | local
```

Reads `deployment/chain-config/<network>.json`, deploys `FdcVerifierDVN` with
the deployer as owner, adds the source configs, allowlists the send libraries,
arms the timelock if `timelockDurationSeconds > 0`, then nominates
chain-config's `owner` (governance must call `acceptOwnership`). Deployed
addresses are recorded in `deployment/deploys/<network>.json`. Requires an env
file with `<NETWORK>_RPC_URL` (dashes as underscores) and
`DEPLOYER_PRIVATE_KEY` — see the tracked env template. The `local` network is
an anvil dry-run target.

Operational rule: a source config's `requiredConfirmations` is a security
floor, not an exact value — a proof may request more, and the proven value is
what `ReceiveUln302` records. To serve an OApp whose receive-ULN
`confirmations` exceed the floor, the worker must request at least that many
confirmations in the FDC proof (gating on
`needsVerification(headerHash, payloadHash, minConfirmations)`); otherwise
that OApp's `commitVerification` stays at `LZ_ULN_Verifying`. The deploy
script warns when the floor is below the chain's *default* ULN config, but
OApps with custom configs cannot be enumerated on-chain — check this when
onboarding each OApp. The upper end is capped by FDC: its
`requiredConfirmations` field is `uint16`, so an OApp requiring more than
65,535 confirmations can never be proven — the send side rejects such a quote
or job up front (`ConfirmationsExceedFdcMax`) rather than let the worker buy a
doomed proof.

### Required Checks

After every change, run the checks that match the touched area before
considering work complete.

For Solidity or deployment-script changes:

```bash
pnpm lint-sol            # no lint errors (warnings are acceptable)
forge build              # compilation succeeds
forge test               # all tests pass
```

For TypeScript changes:

```bash
pnpm lint:check
pnpm format:check
pnpm typecheck
```

## Project Structure

```text
contracts/
  implementation/          contract implementations:
    FdcVerifierDVN.sol       the DVN verifier (UUPS)
    FdcVerifierDVNProxy.sol  the ERC1967/UUPS proxy (the address OApps configure)
    FdcDVNFeeLib.sol         the pricing hook (push oracle + FTSO)
  interface/               internal interfaces (II* prefix): the owner-gated
                           governance surface, e.g. IIFdcVerifierDVN
  userInterfaces/          public interfaces (I* prefix), e.g. IFdcVerifierDVN
  utils/                   shared base contracts, split implementation/ + interface/
                           (OwnableWithTimelock, PausableWithRoles, IIPausableWithRoles)
test/                      Foundry tests (<ContractName>.t.sol)
  utils/                   mocks (Relay, ReceiveUln302, OApp, payable FTSO)
  vendor/                  test-only vendored code (OpenZeppelin v4 Ownable,
                           scope-remapped for the pinned LayerZero contracts
                           so integration tests compile the real
                           EndpointV2/ReceiveUln302)
deployment/
  chain-config/            per-network deploy parameters (JSON)
  deploys/                 deployed contract addresses per network
  scripts/                 forge deploy script, bash wrapper, TS helpers
foundry.toml               Foundry + Soldeer config
remappings.txt             dependency import remappings
soldeer.lock               pinned Solidity dependencies
.solhint.json              Solidity linter config
.gitlab-ci.yml             CI pipeline (lint, typecheck, test, coverage, upgrade-safety)
```

Public interfaces live in `contracts/userInterfaces/` with an `I` prefix and
carry the events, errors, and user-facing function signatures. Owner-gated
(governance) functions live in an internal `II` interface (`is I...`) under
`contracts/interface/` — or `contracts/utils/interface/` for shared base
contracts — so `contract FdcVerifierDVN is IIFdcVerifierDVN`. Every
interface-implementing function carries an `@inheritdoc` naming its declaring
interface. Tests reference errors through the interface, e.g.
`IFdcVerifierDVN.WrongSourceId.selector`.

## Architecture

`FdcVerifierDVN` answers exactly one question: does this FDC proof prove that
this exact LayerZero packet was emitted by a configured source chain's
Endpoint, to this chain, with at least that source's required confirmations?
If yes, it forwards to `ReceiveUln302`. The send side is pure job acceptance (and,
later, fee accounting); actual attestation work happens off-chain.

### Verification flow

`verifyPacket(IEVMTransaction.Proof)` performs, in order:

1. Reads the `Relay` fee (`protocolFeeInWei`) and requires `msg.value` covers
   it; `verifyPacket` is `payable` and forwards the value to `relay.verify`, so
   a future non-zero protocol fee cannot brick verification.
2. Verifies the FDC attestation leaf against the `Relay` Merkle root
   (`relay.verify`). Trust reduces to the Flare validator set that finalized the
   root.
3. Validates the attested response shape: attestation type is `EVMTransaction`,
   `listEvents` is set, exactly one requested and one returned log with matching
   index, transaction status is success, and the log is not removed.
4. Confirms the single event is `PacketSent`.
5. Decodes the LayerZero packet header (PacketV1Codec layout) and checks packet
   version and that the destination EID is this chain (`localEid`).
6. Loads the `SourceConfig` for the header's source EID (must be configured) and
   checks the attestation source id, that the requested confirmations meet the
   config's floor (stronger proofs are accepted), and the `PacketSent` emitter.
7. Requires the submission to create or **strengthen** this DVN's live ULN
   vote (no-downgrade guard; a redundant submission reverts with
   `AlreadyVerified`, refunding the Relay fee), records the packet key in
   `hasEverVerified`, then calls
   `ReceiveUln302.verify(packetHeader, payloadHash, provenConfirmations)` —
   the proof's proven value, not the config floor.

### Send side

`SendUln302` calls `getFee`/`assignJob` on every DVN in an OApp's send config
during `quote()`/`send()`. `assignJob` is restricted to allowlisted message
libraries (`addMessageLibs`/`removeMessageLibs`, owner-set). Pricing is delegated to an owner-set
fee lib (`setFeeLib`) implementing `IFdcDVNFeeLib.getFee`, so the pricing
model can evolve without redeploying the DVN; while no fee lib is configured,
jobs are accepted and quoted at zero. Fees that a message library accrues to
this DVN are collected with `withdrawFee(lib, to, amount)` (owner-only),
which calls the library's `withdrawFee`.

`FdcDVNFeeLib` is the pricing implementation (one instance per chain,
following dvn-demo's `docs/gas-oracle-design.md`):

- `fee = max((gasUnits * dstGasPrice + relayFeeWei) * dstUsd / srcUsd * multiplier,
  floorUsd / srcUsd)`, quoted in source-chain native wei; per-destination
  config (`setDstConfig`: gas units, multiplier bps, USD floor, max price
  age, optional FTSO feed id, destination Relay protocol fee). `relayFeeWei`
  mirrors the destination Relay's `protocolFeeInWei` (zero while it charges
  none — every current pathway) and is owner config, not an updater push:
  it is governance-set on the destination and rarely changes, so when it
  does, the response is a `setDstConfig` update.
- Native USD prices come live from FTSO (feed id configured; Flare chains,
  resolved via the ContractRegistry and read through `IFtsoV2`, a view
  projection of the production payable interface — sound for zero-fee core
  feeds, reverts fail-safe if a feed fee is ever set; see `IFtsoV2`) or from
  updater-pushed values (chains without FTSO). Destination gas prices are
  always pushed by the updater role (`addUpdaters`/`removeUpdaters`) — the
  off-chain price bot, which can only push prices.
- Every push carries an `observedAt` timestamp — when the bot actually read
  the market, not when the transaction landed. A push is rejected when the
  observation is in the future, already older than the destination's
  `maxPriceAge` (gas/dst-USD; the global src-USD has no per-push age bound,
  its staleness binds at quote time), or not strictly newer than the stored
  observation — so a mempool-delayed or reordered older observation (e.g.
  from a second updater key) can never overwrite a newer one.
- **Ratio-coherence onboarding invariant:** the quote uses `dstUsd / srcUsd`,
  which is only coherent when both USD legs are from the same market moment.
  A production destination should price **both** the source and destination
  native USD from FTSO **core (block-latency) feeds**. FTSOv2 maintains those
  on one low-latency cadence — a ~90s anchor voting round with per-block
  FastUpdater deltas on top — so reading both in a single quote yields values
  at most block-latency (seconds) apart, bounding the ratio skew (the shipped
  Flare deployment does this). This does **not** extend to an arbitrary custom
  feed (its update cadence need not track the core cadence) or a mix of FTSO
  and pushed. If either leg is
  updater-pushed, the two can briefly reflect different moments during a
  market move (one leg updated, the other not yet), skewing the ratio until
  both catch up. Pushes are individually fresh and monotonic (`observedAt`),
  but cross-leg coherence is not enforced on-chain, so a pushed-USD
  destination accepts a bounded skew and should run a tight push cadence with
  narrow bounds. An atomic per-destination USD snapshot would enforce
  coherence on-chain; it is deferred while the shipped deployment prices USD
  from core feeds. Deploy/preflight tooling should assert both configured feed
  ids are core feeds.
- Quotes revert on stale inputs (`maxPriceAge`, measured from `observedAt`,
  so a long-pending push cannot masquerade as fresh) or unconfigured
  destinations — a dead updater fails safe instead of quoting mispriced
  fees; a chain that is never an FDC source (Base) simply has no dst
  configs, so all its send-side quotes revert.
- Optional owner-set sanity bounds (`setGasPriceBounds`,
  `setDstNativeUsdBounds`, `setSrcNativeUsdBounds`) cap each updater-pushed
  value to a `[min, max]` band — defence in depth against a compromised or
  buggy updater key (the key can otherwise only cause bounded, event-visible
  mispricing, killable via `removeUpdaters`). Bands are enforced both at push time
  **and re-checked inside `getFee`** against the *current* band, so tightening
  bounds during incident recovery (after revoking the updater) rejects an
  already-stored out-of-range value immediately instead of serving it until it
  goes stale. FTSO-read prices come from a trusted oracle and are never bounded.
- **Bounds are optional today; set sane bands in production.** Unset bands
  `(0, 0)` still impose no constraint, so a destination priced entirely from
  pushed values with no bands could be driven to a near-zero quote by a
  compromised updater (low gas/dst-USD, high src-USD). Production destinations
  using pushed values must be configured with meaningful non-zero bands on
  every pushed input; the deploy tooling should set them. (Making a full
  `min>0 && max>0` band mandatory on-chain is a deferred hardening decision.)
- `gasUnits` starts as a conservative placeholder (450k) and should be
  replaced with measured verifyPacket + commitVerification gas during the
  testnet rollout.
- **Packet-size ceiling (worker-enforced)**: verification cost — FDC proof,
  calldata, memory, hashing, and destination `verifyPacket` +
  `commitVerification` gas — grows with packet size, but the DVN quote is
  fixed and the `getFee` interface has no message-size input. So the worker
  must refuse packets above a maximum supported size **before** purchasing the
  FDC proof (an on-chain reject at `verifyPacket` would not refund the
  already-bought proof), `gasUnits` must be priced against that worst-case
  size, and the DVN must not be advertised to OApps whose configured
  `maxMessageSize` exceeds the ceiling. Enforcement lives in the off-chain
  worker, not these contracts.
- **Native decimals are explicit** (source and destination need not match):
  the source native's decimals are fixed at construction (`srcNativeDecimals`)
  and each destination's in its config (`dstNativeDecimals`), both 1..36. The
  gas cost scales by `10^srcDecimals / 10^dstDecimals` and the USD floor by
  `10^srcDecimals`. All chains supported today (Flare, Ethereum/Sepolia, Base)
  are 18-decimal, where the factor is 1 and the math is the plain USD ratio;
  a different-decimal native is handled correctly rather than mispriced. Set
  the decimals honestly per chain at onboarding.

### Governance

The owner is a governance multisig, set via `initialize`'s `_initialOwner`.
Ownership transfer is two-step (`Ownable2StepUpgradeable`), and
`OwnableWithTimelock` (adapted from flare-smart-accounts) timelocks the
security-sensitive admin calls:

- `addSourceConfig` is `onlyOwnerWithTimelock` — adding a source can weaken
  verification, so with a non-zero timelock duration the owner's call only
  queues (`CallTimelocked`), anyone executes it after the delay
  (`executeTimelockedCall`), and the owner can cancel.
- `upgradeToAndCall` is `onlyOwnerWithTimelock` too — the verifier is a UUPS
  proxy, and an implementation upgrade goes through the same queue/delay/execute
  path, so the verification logic can only be replaced by governance after a
  public delay.
- `removeSourceConfig` is plain `onlyOwner` and deliberately immediate — it
  blocks **new** votes for a pathway and must act instantly in an incident.
  It is not a complete kill switch on its own (see Incident response below).
- `setTimelockDuration` (max 7 days) is itself timelocked; duration 0 turns
  the timelock off (testnet mode). Deployments start at 0; governance sets a
  non-zero duration for mainnet.
- The pause switch (`PausableWithRoles`, also adapted from flare-smart-accounts)
  is the fast circuit breaker for the receive side: `pause`/`unpause` are
  **immediate** and role-gated — a pauser halts `verifyPacket` at once, an
  unpauser lifts it — while managing the pauser/unpauser sets
  (`addPausers`/`removePausers`/`addUnpausers`/`removeUnpausers`) is
  `onlyOwnerWithTimelock`. Pausing blocks `verifyPacket` before the Relay fee is
  spent; the send side is unaffected (stop it granularly via `removeMessageLibs`).

The verifier is upgradeable, so the verification logic is **not** immutable —
but it is mutable only by governance and only after the timelock delay (see
the trust model). Storage is append-only across upgrades: never reorder or
remove existing state, add new state only at the end. A CI job
(`validate-upgrade`) runs the OpenZeppelin upgrade-safety validator over the
compiled implementation and blocks on failure. Pre-deployment it checks the
present-version properties (constructor/initializer hazards, unsafe operations,
UUPS shape); once the first implementation is deployed it also gains a
`--requireReference` storage-layout diff against the frozen deployed build-info.
The ERC-7201 namespaced slots (the timelock and the pause state) are invisible
to storage-layout tooling, so `test/StorageNamespaces.t.sol` separately asserts
each accessor slot derives from its documented id, is pairwise distinct, and
does not collide with the proxy slots.

### Incident response

The fastest, broadest halt is the **pause switch**: any pauser can `pause()` to
block all new `verifyPacket` calls at once — before any Relay fee is spent and
without waiting for the timelock — to stop the bleeding while a fix or a
targeted `removeSourceConfig` is prepared; an unpauser lifts it. Pause only
stops **new** votes; it does not revoke a vote already written to
`ReceiveUln302`, so it complements the rotation steps below rather than
replacing them.

`removeSourceConfig` stops the DVN from casting **new** votes for a source, but
it does not revoke a vote already written to `ReceiveUln302`. Votes live in
LayerZero storage under `hashLookup[headerHash][payloadHash][dvn]`, and
`commitVerification` consumes a stored vote without consulting this DVN again.
So after a removal:

- Any vote already stored for an affected packet can still be committed, and
  EndpointV2 will record the message despite the removal.
- A public `removeSourceConfig` transaction can be front-run by one last
  `verifyPacket`. Coordinate the removal privately/atomically where possible
  (e.g. via the multisig's private mempool path) so an attacker cannot slip in
  a final vote.
- Old votes are not bound to a config generation: removing and later re-adding
  an EID with a stronger policy does not invalidate votes cast under the old
  config.

A complete incident response therefore also requires **rotating the affected
OApps' current receive-ULN/DVN configuration**, because `commitVerification`
reads that current config — coordinate this with the OApp owners. Use `nilify`
for payloads that have **already** been committed, but note nilification alone
does not neutralize an unconsumed stored vote: an attacker can still commit and
overwrite the NIL payload, so it must be paired with the ULN/source rotation
above.

**Cancel queued timelocked calls before removing a source.** The timelock
stores only `keccak256(calldata) -> ETA`, with no expiry and no owner or
config generation. A matured (or still-pending) `addSourceConfig(eid, …)` —
even one scheduled by a previous owner — can be executed by **anyone**
immediately after a `removeSourceConfig(eid)` and silently resurrect the
source with no fresh delay or approval. Likewise, superseded `setTimelockDuration`
calls can be executed later in an arbitrary order. So during an incident:
enumerate outstanding queued calls from `CallTimelocked` events,
`cancelTimelockedCall` every entry relevant to the affected EID, and only then
remove. Note a failed execution attempt restores the deleted queue entry (EVM
atomicity), so a stale entry stays live until it is explicitly cancelled.

The same hygiene applies outside incidents:

- **On every ownership rotation**, enumerate and cancel all outstanding queued
  calls before (or immediately after) the transfer — queued calls carry no
  proposer identity, so the new owner otherwise inherits executable proposals
  it never approved.
- **Cancel superseded `setTimelockDuration` queues** as soon as a replacement
  is queued; matured duplicates can otherwise be executed later in an
  arbitrary order by anyone.
- **Keep an authoritative off-chain index of outstanding queued calls**,
  reconstructed from `CallTimelocked`, `TimelockedCallCanceled`, and
  `TimelockedCallExecuted` events, so enumeration during an incident is a
  lookup rather than an archive scan.

**Fee-lib price-source recovery (FTSO -> pushed).** Updaters can keep
refreshing dormant pushed prices while a token is in FTSO mode, so a
compromised updater can pre-position a malicious pushed value that activates
the moment the feed id is switched to pushed mode; bounds only protect that
switch if they are configured. Recover in this order, atomically where the
multisig allows batching:

1. revoke the compromised updater (`removeUpdaters([key])`);
2. install (or verify) complete non-zero bounds for every pushed input and
   read them back;
3. push a fresh valid price with a trusted updater key;
4. only then switch the feed id to pushed mode (`setSrcNativeFeedId(0)` or a
   zero `dstNativeFeedId` in the destination config).

Note `removeDstConfig` deletes a destination's config and clears its pushed
price values but deliberately **retains its bounds and its price observation
high-water marks**: a re-added EID is constrained by the old bands until reset,
and a delayed older observation in flight during the removal is still rejected
as non-monotonic (removal cannot reopen the "older can't overwrite newer" door).

### Trust model

On a Flare destination, `relay` is Flare's native `Relay` and the FDC Merkle
root is canonical. On a non-Flare destination, `relay` is a mirror `Relay` fed
by an off-chain relayer; the relayer and whoever controls the mirror's update
key are trusted in addition to the Flare validator set. The contract never
trusts data decoded off-chain — it re-derives the header and payload hash from
the FDC-attested event, so a faulty off-chain decode can only cause a revert,
never a false verification.

**Upgradeability is part of the trust model.** The verifier is a UUPS proxy,
so verification authenticity trusts the Flare validator set (+ relayer/mirror)
**and** governance's ability to replace the verifier logic — bounded to a
governance-only, timelocked, publicly-visible upgrade (`upgradeToAndCall` is
`onlyOwnerWithTimelock`), never a silent or instant change. This is a
deliberate trade of "authenticity depends only on Flare consensus" for a
stable, upgradeable address that OApps don't have to migrate off after a fix;
it holds only under the permanent-trusted-governance model. The upgrade delay
lives in the (mutable) implementation — an upgrade that already passed the
timelock could in principle ship an implementation without it, but such an
implementation could already forge, so the first malicious upgrade is the
decisive event either way.

### Duplicate handling (live-vote guard; probe with `needsVerification`)

`verifyPacket` guards on the DVN's **live** `ReceiveUln302` vote
(`hashLookup[headerHash][payloadHash][dvn]`): a submission must either create
the vote or strengthen it (more proven confirmations). A redundant or weaker
submission reverts with `AlreadyVerified`, which rolls back the whole
transaction — including the Relay fee — instead of paying for a no-op, and
guarantees an active vote can never be downgraded.

Re-verification stays possible exactly when it is needed, because the guard
reads live state: `commitVerification` deletes the DVN vote, so after a commit
(and in the `nilify` recovery flow, which re-verifies the same packet)
`submitted` is false and a fresh submission passes. A permanent on-chain lock
would brick that path — which is why the guard is the live vote, not a flag.

`hasEverVerified[keccak256(abi.encode(keccak256(packetHeader), payloadHash))]`
is set on every successful verification and never cleared. It is a permanent
historical record ("was this ever seen"), **not** a dedup signal — it stays
`true` after the vote has been consumed.

The worker's probe is `needsVerification(headerHash, payloadHash,
minConfirmations)` (a free `eth_call`): it mirrors the guard, returning `true`
when no active vote exists **or** the active vote is weaker than what the
serviced OApp's receive-ULN requires. Two caveats: it knows nothing of
Endpoint delivery state (an already-committed, not-nilified packet also reads
`true`), and nothing of source configs (a removed source reads `true` but
`verifyPacket` would revert) — so before buying an FDC proof the worker must
also check the Endpoint lifecycle and that the source is still configured.

## Code Conventions

### Solidity

- Use Solidity `^0.8.27` (compiled with solc 0.8.35, EVM target Cancun, `via_ir`).
- Use named imports only, for example:

```solidity
import {IRelay} from "flare-periphery/src/flare/IRelay.sol";
```

- Contracts and libraries use `PascalCase`.
- Functions and variables use `camelCase`.
- Function parameters are prefixed with `_`.
- Constants use `UPPER_CASE_WITH_UNDERSCORES`.
- Use custom errors instead of revert strings, for example
  `require(msg.value >= relayFee, InsufficientRelayFee(relayFee, msg.value));`.
- Use NatSpec (`/// @notice`, `/// @dev`) on public interfaces and complex logic.

Formatting style:

- Maximum Solidity line length: 119 characters. Double quotes.
- Function parameters go each on their own line.
- Visibility and mutability go together on their own indented line after the
  parameter list (e.g. `external view`, `internal pure`); `returns` goes on the
  next line.
- Opening brace goes on its own line after visibility.

Example:

```solidity
function doSomething(
    uint256 _value,
    address _target
)
    external view
    returns (uint256)
{
    ...
}
```

- Solidity is linted with `solhint` and hand-formatted in this style. **Prettier
  is not used for Solidity** — it formats only the TypeScript under
  `deployment/`. Do **not** run `forge fmt`; its style differs from the house
  style.
- Inline assembly must carry a `// solhint-disable-next-line no-inline-assembly`
  annotation.

### TypeScript

- Deployment helpers only, under `deployment/scripts/`; run directly through
  `tsx` (no build step).
- ES modules syntax; strict `tsconfig` (`noUncheckedIndexedAccess`,
  `exactOptionalPropertyTypes`, `noEmit`).
- Linted with ESLint (`pnpm lint:check`), formatted with Prettier
  (`pnpm format:check`).

### Testing

- Tests live in `test/` and use `forge-std` `Test`.
- Test files are named `<ContractName>.t.sol`; test contracts `<ContractName>Test`.
- Use `setUp()` for initialization.
- Test function naming:
  - `testFeatureName` for success cases.
  - `testFeatureNameRevertReason` for reverts.
  - `testFuzz...` for fuzz tests.
- Mock external interfaces (`Relay`, `ReceiveUln302`) with plain contracts
  exposing matching signatures — the caller dispatches by selector at runtime.
- Use `vm.expectRevert`, `vm.expectEmit`, `vm.deal`, `assertEq`, and `assertTrue`.

## External Dependencies

Dependencies are managed through Soldeer (`foundry.toml [dependencies]`).

- `flare-periphery`: Flare FDC `IEVMTransaction` and `IRelay` interfaces
- `@layerzerolabs-lz-evm-messagelib-v2`: LayerZero `IReceiveUlnE2` (the
  `ReceiveUln302.verify` interface the DVN forwards to) and `ILayerZeroDVN`
  (the send-side `getFee`/`assignJob` interface)
- `@layerzerolabs-lz-evm-protocol-v2`: LayerZero `ISendLib` (fee withdrawal)
- `@openzeppelin-contracts`: `Ownable2Step`
- `forge-std`: Foundry test utilities

## Commits

Follow [Conventional Commits](https://www.conventionalcommits.org/en/v1.0.0/). Do
not add `Co-authored-by` lines.

Always include a commit body explaining what changed and why.

| Type | When to use |
| ---- | ----------- |
| `feat` | Adding new features or functionality |
| `fix` | Fixing a bug |
| `refactor` | Restructuring code without changing behavior |
| `test` | Adding or updating tests |
| `docs` | Documentation changes |
| `chore` | Maintenance tasks, dependencies, tooling |
| `ci` | CI/CD pipeline changes |
