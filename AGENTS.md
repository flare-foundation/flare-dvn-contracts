# Flare DVN Contracts - Agents Guide

## Project Overview

LayerZero V2 DVN (Decentralized Verifier Network) smart contracts backed by
the FDC (Flare Data Connector). A DVN proves that a LayerZero packet was
genuinely emitted on the source chain; here that proof is an FDC
`EVMTransaction` attestation verified against the destination chain's `Relay`
Merkle root. Canonical FDC roots are signed by Flare's signing-policy voter
set (weighted data providers, checked against a threshold — not the network
validator set); a non-Flare `Relay` mirror keeps that authenticity
(permissionless relaying, signature-authenticated roots) but adds a liveness
dependency, trust in its initialization, and trust in its proxy admin, and
UUPS upgrades add governance to the trust model (see Trust model).
Flare-family chains can themselves be LayerZero endpoints.

`FdcVerifierDVN` is one UUPS proxy per destination chain. Its receive side
authenticates source `PacketSent` logs through FDC and records this DVN's
vote in `ReceiveUln302`; a later successful `commitVerification` passes the
packet to EndpointV2. Its send side implements `ILayerZeroDVN`
(`getFee` permissionless; `assignJob` callable only by allowlisted message
libraries, and both reject non-empty per-DVN options) with a
replaceable fee lib; while no fee lib is configured, jobs are accepted and
quoted at zero. Sources are configured per LayerZero endpoint id. Source
additions, pause-role changes, timelock-duration changes, and upgrades use
the owner timelock; source removal and the send/pricing wiring are immediate
owner operations. The off-chain worker lives in another repository; the
deployment tooling is in this one (`deployment/`).

## Tech Stack

- Solidity `^0.8.27`, compiled with solc 0.8.35
- Foundry (`forge`) for build, test, and coverage
- Soldeer for Solidity dependency management
- TypeScript for deployment helpers, run directly through `tsx`
- EVM target: Cancun
- Optimizer enabled with 200 runs and `via_ir = true`
- Package manager for Node tooling: `pnpm`

## Commands and Conventions

Follow `CONTRIBUTING.md` for setup, build/test/lint/coverage commands,
Solidity and TypeScript style, and commit conventions. Always include a
commit body explaining what changed and why. Agent-specific rules:

- Do **not** run `forge fmt`; Solidity is hand-formatted in the house style.
- Inline assembly must carry a
  `// solhint-disable-next-line no-inline-assembly` annotation.
- Legitimate new words (identifiers, EVM opcodes, project terms) go in the
  `words` list of `.vscode/cspell.json`; the CI `spellcheck` job is advisory.
- After changing any implementation, storage layout, or initializer, also
  run:

```bash
pnpm build:upgrade-info && pnpm validate-upgrade
```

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

### Testing conventions

- Tests live in `test/` and use `forge-std` `Test`; files are named
  `<ContractName>.t.sol`, test contracts `<ContractName>Test`.
- Test function naming: `testFeatureName` for success cases,
  `testFeatureNameRevertReason` for reverts, `testFuzz...` for fuzz tests.
- Mock external interfaces (`Relay`, `ReceiveUln302`) with plain contracts
  exposing matching signatures — the caller dispatches by selector at
  runtime.

### Deployment

```bash
pnpm deploy_dvn <network>     # coston2 | sepolia | base-sepolia | local
```

The `<network>` argument selects the `<NETWORK>_RPC_URL` to dial, but the
config actually deployed is chosen by the chain id behind that URL; the run
aborts when the two disagree, so an RPC URL pasted under the wrong key
cannot deploy another chain's stack and overwrite its address record.

Reads `deployment/chain-config/<network>.json` and runs `DeployDvnStack`: it
optionally deploys (or reuses, via `store.address`/`feeLib.address`) the
price store and fee lib, applies `dstConfigs` to a newly deployed fee lib,
deploys the DVN with its fee/message-library wiring, adds sources and pause
roles, then arms the timelock and starts the two-step ownership transfer for
the contracts created by that run — **each step only if the config asks for
it**. A zero `timelockDurationSeconds` leaves the timelock off, and a zero
`owner` skips the transfer entirely, so the **deployer keeps immediate
control of every proxy** until someone calls `transferOwnership` by hand —
recoverable, but nothing reports that it was missed. Every tracked config
currently ships both as zero, so a pre-flight check rejects a zero owner
outside `local` and warns on a zero timelock or empty pause-role sets, before
anything is deployed. Reused contracts are validated (code + wiring-critical
getters) but keep their existing governance and are not reconfigured. Deployed
and reused addresses are recorded in `deployment/deploys/<network>.json`,
proxies and their implementations separately — the latter under
`<Contract>Implementation`, for source verification and upgrade baselines. A
reused proxy records no implementation, since this run did not deploy one. The
wrapper loads `.env` when present; `<NETWORK>_RPC_URL` (dashes as
underscores) and `DEPLOYER_PRIVATE_KEY` may also come from the environment.
The initial owner of every proxy is the account forge signs with, so a
keystore or hardware wallet works in place of a raw key. `local` targets
Anvil. A receive-only chain still gets a fee lib with no destination
configs, so its outbound quotes fail closed instead of quoting zero.

A chain can only be a **source** if FDC can attest it and an `fdcSourceId`
exists for it; the tracked configs use `testETH` (Sepolia) and `testFLR`
(Coston2). `base-sepolia` therefore ships `"sendLibs": []` and is
receive-only: no source id for it exists, so no DVN could verify a packet
that left it. Should FDC gain a source for it, re-enabling the send side
takes **both** halves — restore its `sendLibs` entry *and* add
`srcEid: 40245` sources carrying the new `fdcSourceId` to every chain meant
to receive from it. Allowlisting a send library on its own would sell jobs
for a route nothing can verify.

Config gates fail a malformed manifest loudly rather than deploying a stack
wired to the wrong values: a duplicate-`dstEid` `dstConfigs` reverts, and
when the store is the fee lib's USD source its `feedId` must equal the fee
lib's `srcNativeFeedId`. Empty `dstConfigs` and a source-less DVN are both
allowed but warned — the first leaves outbound quotes failing closed (valid
for a receive-only chain), the second leaves inbound verification off
(valid for a send-only chain, or one adding sources later via
`addSourceConfig`).

Operational rule: a source config's `requiredConfirmations` is a security
floor. Before buying each proof, the worker must resolve the receiver's
**current effective** receive library and ULN config (OApps can change them
at any time), ensure the route uses the supported `ReceiveUln302`, and
request at least the greater of the source floor and the OApp's current
`confirmations` — gating on `needsVerification` against that value. The
deploy-time warning checks only the chain's default ULN config; onboarding
checks do not replace this job-time read. Requirements above 65,535 cannot be
proven (FDC's field is `uint16`). Both entry points reject them
(`ConfirmationsExceedFdcMax`): the send side for the sender's own demand, and
`needsVerification` for the receiver's — the two configs are independent and
live on different chains, so neither check covers the other.

## Project Structure

```text
contracts/
  dvn/                the DVN verifier + pricing hook and their proxies,
                      split implementation/ + interface/ (II* internal
                      interfaces)
  ftso/               FTSO price plumbing for chains without FTSO
                      (FtsoV2PriceStore + proxy), same split
  userInterfaces/     public interfaces (I* prefix), e.g. IFdcVerifierDVN
  utils/              shared base contracts (OwnableWithTimelock,
                      PausableWithRoles), same split
test/                 Foundry tests; mocks in test/utils/
  vendor/             test-only vendored code (OpenZeppelin v4 Ownable,
                      scope-remapped for the pinned LayerZero contracts so
                      integration tests compile the real
                      EndpointV2/ReceiveUln302)
deployment/           chain-config JSON, deploy script + wrapper, TS helpers,
                      recorded deploys
```

Public interfaces live in `contracts/userInterfaces/` with an `I` prefix and
carry the events, errors, and user-facing function signatures.
Domain-specific governance functions are declared in internal `II` interfaces
(`is I...`) under the domain's `interface/` folder — inherited Ownable,
timelock, and UUPS functions remain on their base contracts. Every
interface-implementing function carries an `@inheritdoc` naming its declaring
interface. Tests reference errors through the interface, e.g.
`IFdcVerifierDVN.WrongSourceId.selector`.

## Architecture

### Verification flow

`verifyPacket(IEVMTransaction.Proof)` performs, in order:

1. Reads the `Relay` fee (`protocolFeeInWei`) and requires `msg.value` covers
   it; `verifyPacket` is `payable` and forwards the value to `relay.verify`,
   so a future non-zero protocol fee cannot brick verification.
2. Verifies the FDC attestation leaf against the `Relay` Merkle root
   (`relay.verify`). Authenticity follows the configured Relay: native Flare
   consensus, or the mirror trust described in the trust model.
3. Validates the attested response shape: attestation type is
   `EVMTransaction`, `listEvents` is set, exactly one requested and one
   returned log with matching index, transaction status is success, and the
   log is not removed.
4. Confirms the single event is `PacketSent`.
5. Reads the packet header through LayerZero's own `PacketV1Codec`, straight
   from calldata, and checks the packet version and that the destination EID
   is this chain (`localEid`). Using their library rather than replicating the
   offsets keeps one definition of the wire format — the same one
   `ReceiveUln302` parses the header with.
6. Loads the `SourceConfig` for the header's source EID (must be configured)
   and checks the attestation source id, that the requested confirmations
   meet the config's floor (stronger proofs are accepted), and the
   `PacketSent` emitter.
7. Requires the submission to create or **strengthen** this DVN's live ULN
   vote (no-downgrade guard; a redundant submission reverts with
   `AlreadyVerified` atomically, rolling the Relay fee back with it — the gas
   is still spent), then calls
   `ReceiveUln302.verify(packetHeader, payloadHash, provenConfirmations)` —
   the proof's proven value, not the config floor.

### Send side

`SendUln302` calls `getFee`/`assignJob` on every DVN in an OApp's send config
during `quote()`/`send()`. `assignJob` is restricted to allowlisted message
libraries (set at initialization; `addMessageLibs`/`removeMessageLibs`
afterwards). Pricing is delegated to a fee lib (set at initialization;
replaceable via `setFeeLib`); while none is configured, jobs are accepted and
quoted at zero — the deploy script therefore refuses a missing `feeLib` on
every network except the local dev chain. Fees a message library accrues to
this DVN are collected with `withdrawFee(lib, to, amount)` (owner-only).

`FdcDVNFeeLib` is initialized with its global pricing fields
(`IIFdcDVNFeeLib.FeeLibConfig`: source decimals, PriceFeed, USD source, feed
id, staleness tolerance); destinations are configured separately
(`setDstConfig`), and every field except the decimals keeps an owner setter
validating identically to initialization. It quotes
`fee = (verifyFee + commitFee) * gasPremiumBps / 10000
+ fixedUsd * 10^srcNativeDecimals / srcUsd` in source-native wei, rounding
both of its divisions up (the PriceFeed's internal math floors);
`IFdcDVNFeeLib` documents each field. The commit leg uses measured constants
(`COMMIT_GAS_UNITS` = 150k, `COMMIT_CALL_DATA_SIZE` = 200) and therefore
requires the ULN DVN-count ceiling below.

- The gas legs come live from **LayerZero's on-chain `PriceFeed`**
  (`setPriceFeed`) — the same contract LayerZero's own DVN and executor fee
  libs quote from, maintained by LayerZero's price updaters. The two
  destination transactions are estimated separately because L2-style fee
  models charge per-transaction overhead. An unconfigured destination can
  return a zero fee and price ratio instead of reverting; `getFee` rejects a
  zero fee, ratio, or denominator (`InvalidGasQuote`), so missing pricing is
  never quoted as free.
- The USD leg is read **only when the destination's `fixedUsd` is nonzero**,
  through the FtsoV2 `getFeedByIdInWei` signature declared `view` in
  `IFtsoV2PriceStore`: the STATICCALL succeeds when the selected feed path
  performs no state write or fee transfer (core fast-update feeds are
  expected to be fee-free) and otherwise fails closed. With `ftsoV2Source`
  unset (Flare chains, the default) the real FtsoV2 resolves via the
  ContractRegistry; on chains without FTSO it points at the
  `FtsoV2PriceStore`, and the fee lib's `srcNativeFeedId` must equal the
  store's `feedId` — coordinate a feed rename across every consumer
  (`setSrcNativeFeedId`), since a mismatch halts nonzero-`fixedUsd` quotes.
  A zero, stale, or future-dated USD price reverts the quote; size
  `maxSrcUsdAgeSeconds` to the selected feed's actual cadence (block latency
  applies only to core fast-update feeds; the store adds anchor round +
  finalization + mirroring + publication latency). **Every tracked config
  ships `86400` — a deliberately loose testnet value, not a sized one.** A
  day-old rate still passes the freshness gate, and `fixedUsd` is the only
  term covering the Relay fee, FDC fee and margin, so on a real network it
  must be tightened per feed before the first deploy.
- **`FtsoV2PriceStore`** (chains without FTSO): `publishPrices` is
  permissionless — it accepts the configured anchor feed after checking a
  finished, strictly-newer round, turnout, and value, then verifying the
  paid Relay proof (`nonReentrant`; all cheap checks precede the paid call).
  Round timestamps derive from the Relay's `stateData()`, never
  deployer-supplied — a wrong schedule could serve old rounds as fresh.
  Values normalize to 1e18; consumer freshness is measured from the
  canonical round-end timestamp, never the publication block. Publishers add
  no trust; a non-Flare mirror adds a liveness dependency and initialization
  trust. Attach
  exactly the Relay fee: all `msg.value` is forwarded and excess is not
  refunded. Reads reject wrong feed ids and unpublished state, so a
  misconfigured consumer fails loudly.
- The fee lib and store are UUPS proxies with stable consumer/publisher
  addresses; upgrade handling lives in Governance. Pricing and store setters
  are immediate on purpose — `setMaxSrcUsdAgeSeconds` and `setPriceFeed(0)`
  are incident levers; `setFeedId` is a same-feed rename only (price and round
  watermark are kept). A relay change is a store upgrade — the mirror
  `Relay` is planned to sit behind a proxy. The deploy script aligns owner
  and timelock only for contracts it deploys; a reused store or fee lib
  needs its own governance/timelock preflight. On Flare deployments keep
  `ftsoV2Source` unset (live FtsoV2); anywhere else the deploy rejects a fee
  lib with neither a store nor an explicit `ftsoV2Source`, because the
  registry fallback has no code there.
- **There is no updater role and no pushed price.** Pricing performs two
  live PriceFeed estimates and, when `fixedUsd` is nonzero, one USD-source
  read. Price-updater, FtsoV2, or publisher failures affect pricing only —
  but on non-Flare chains the Relay mirror is shared with packet
  verification, so mirror failure or compromise hits both. PriceFeed entries
  carry no timestamp and `setPrice` emits no event, so staleness is
  detectable only off-chain: monitor the updater per destination and compare
  quotes against verification receipts. Fail closed with `setPriceFeed(0)` —
  **never** `setFeeLib(0)`, which accepts jobs quoted at zero. A broken USD
  source already fails via `maxSrcUsdAgeSeconds`. A chain that is never an FDC
  source simply has no dst configs, so its outbound quotes revert.
- `gasUnits` has no default: every destination config must supply a measured
  value (no tracked config sets `dstConfigs` yet, so measure during the
  testnet rollout); re-measure the commit constants only if the pinned
  LayerZero contracts change.
- **Packet-size ceiling (worker-enforced)**: verification cost — FDC proof,
  calldata, memory, hashing, and destination gas — grows with packet size,
  but the DVN quote is fixed and the `getFee` interface has no message-size
  input. So the worker must refuse packets above a maximum supported size
  **before** purchasing the FDC proof (an on-chain reject at `verifyPacket`
  would not refund the already-bought proof), `callDataSize` and `gasUnits`
  must be priced against that worst-case size, and the DVN must not be
  advertised to OApps whose configured `maxMessageSize` exceeds the ceiling.
  Enforcement lives in the off-chain worker, not these contracts.
- **ULN DVN-count ceiling (worker-enforced)**: the fixed 150k commit budget
  is measured for up to 8 total required+optional ULN DVNs (worst measured
  ~144k, at 5 required + 3 optional; `test/CommitVerificationGas.t.sol`).
  `getFee` cannot see the receiver's config, and OApps can change it after
  onboarding, so enforce the ceiling at onboarding AND before every proof
  purchase by reading the receiver's effective receive-ULN config; reject
  larger routes, or measure them and raise `COMMIT_GAS_UNITS` first.
- The source native's decimals are fixed at proxy initialization
  (`srcNativeDecimals`, 1..36) and scale only the fixed USD term; the gas
  term needs no decimals handling because the PriceFeed's price ratio
  already converts destination cost into source-native wei.

### Governance

The contracts use two-step ownership (`Ownable2StepUpgradeable`) with
renunciation disabled. For newly deployed proxies, `DeployDvnStack` uses the
deployer as temporary owner, configures the stack, and then — **only when the
config supplies a nonzero duration and owner** — arms the timelock and
nominates governance, which must call `acceptOwnership`. With the zeros the
tracked configs ship, neither happens and the deployer stays owner.
`OwnableWithTimelock` (adapted from flare-smart-accounts) gates the
security-sensitive calls:

- `onlyOwnerWithTimelock`: `addSourceConfig` (adding a source can weaken
  verification), pause-role management, `setTimelockDuration` (max 7 days),
  and `upgradeToAndCall` on all three contracts. With a nonzero duration the
  owner's call only queues (`CallTimelocked`), anyone executes it after its
  ETA (`executeTimelockedCall`), and the owner can cancel; with duration
  zero it executes immediately. Lowering a nonzero duration itself traverses
  the current timelock.
- Immediate `onlyOwner`: `removeSourceConfig` (incident lever), message-lib
  and fee-lib wiring, fee withdrawal, and all pricing and store setters.
- `pause`/`unpause` are immediate and role-gated; only `verifyPacket` is
  pause-guarded (it blocks before the Relay fee is spent; stop the send side
  granularly via `removeMessageLibs`). Production must provision nonzero
  pauser and unpauser sets — the tracked testnet configs are empty, which
  leaves no fast pause valve. A compromised pauser controls receive-side
  liveness and a compromised unpauser can defeat an emergency pause; **both
  remedies are equally timelocked**, so the duration chosen for
  `setTimelockDuration` (max 7 days) is also the worst-case window for either.
  The timelock on removal is deliberate: it is what keeps the pause valve alive
  when the owner key itself is compromised.
- Every proxy initializes with timelock duration zero; production
  configuration must set a nonzero duration explicitly. The tracked testnet
  configs use zero, so upgrades there execute immediately.

Storage in all three implementations must be preserved across upgrades:
append only to sequential storage, append only within each existing ERC-7201
namespace schema, and give any new namespaced module a unique derived slot.
The blocking CI job `validate-upgrade` currently runs the OpenZeppelin
validator **without a reference build**: it checks present-version hazards
(constructor/initializer, unsafe operations, UUPS shape) but does not yet
diff storage against a deployed implementation. After the first deployment,
freeze its build-info and explicitly add `--requireReference` validation
against every implementation version still live on any chain. The
constructor waiver suppresses the validator's constructor check, so the
`testImplementationCannotBeInitialized` tests — not the validator — guard
`_disableInitializers()`. The validator reads the annotated ERC-7201
namespace schemas; `test/StorageNamespaces.t.sol` separately asserts the
hand-derived timelock and pause slots are correct, pairwise distinct, and
collision-free with the proxy slots.

### Incident response

`pause()` (any pauser) is the fastest halt: it stops new `verifyPacket`
calls before any Relay fee is spent and without waiting for the timelock. It
neither revokes votes already written to `ReceiveUln302` nor stops the send
side.

`removeSourceConfig` likewise stops only **new** votes. Votes live in
LayerZero storage (`hashLookup[headerHash][payloadHash][dvn]`), and
`commitVerification` consumes them without consulting this DVN again. So: a
stored vote remains committable after removal; a public removal can be
front-run by one last `verifyPacket` (coordinate privately/atomically where
possible); and old votes are not bound to a config generation — remove +
re-add does not invalidate them. A complete response therefore also rotates
the affected OApps' current receive-ULN/DVN configuration, coordinated with
the OApp owners. Use `nilify` for packets already committed to the Endpoint
but not yet executed; nilification does not neutralize an unconsumed stored
vote (a later successful commit can overwrite the NIL hash), so pair it with
the rotation above.

**Cancel queued timelocked calls before removing a source.** Queued calls
are keyed only by calldata hash, with no expiry, proposer, or config
generation. Removing a source does not cancel a queued `addSourceConfig`;
anyone can execute it once its ETA passes, with no fresh approval or delay
(execution emits `TimelockedCallExecuted`). Enumerate outstanding queues
from `CallTimelocked` events, cancel every entry relevant to the affected
EID, and only then remove. A failed execution attempt restores the deleted
queue entry, so a stale entry stays live until explicitly cancelled. The
same hygiene applies outside incidents: cancel all outstanding queued calls
before a new owner accepts ownership; cancel superseded
`setTimelockDuration` queues as soon as a replacement is queued; and keep an
authoritative off-chain index of outstanding queues reconstructed from
`CallTimelocked`, `TimelockedCallCanceled`, and `TimelockedCallExecuted`
events.

**Fee-lib pricing incidents.** If LayerZero's PriceFeed goes stale, hostile,
or misconfigured for a destination (detectable only off-chain), fail closed
with `setPriceFeed(0)`: all quotes revert, the send side halts, verification
is unaffected.

Understand the blast radius before pulling that lever, because it is total.
`SendUlnBase` sums DVN fees in a bare loop with no `try`/`catch`, so **any**
revert from `getFee`/`assignJob` fails the OApp's whole `quote()`/`send()`.
Listing this DVN as *optional* provides no insulation: `optionalDVNThreshold`
is consulted only at commit time, never at pricing time, so a 1-of-3-optional
OApp that could tolerate this DVN being down still cannot send at all. The
same applies to `UnknownDestination`, `PriceFeedNotSet`,
`ConfirmationsExceedFdcMax`, `UnsupportedOptions` and a stale USD source.
Affected OApps can only escape by changing their on-chain send config.

**Never** respond by clearing the DVN's fee lib —
`setFeeLib(0)` makes the DVN accept jobs quoted at zero. If the USD source
breaks on a chain without FTSO (e.g. a price-store publisher outage), quotes
already fail safe via `maxSrcUsdAgeSeconds`; the temporary mitigation is
raising the tolerance (`setMaxSrcUsdAgeSeconds`) to accept older proven prices
while the publisher recovers.

### Trust model

The authenticating set is Flare's **signing-policy voter set** — registered
data providers weighted by stake and delegation, checked against a normalized
weight threshold. It overlaps the validator set but is not identical to it, so
reason about voters, not validators.

On a Flare destination, `relay` is Flare's native `Relay` and the FDC Merkle
root is canonical — verification authenticity reduces to that voter set. On a
non-Flare destination, `relay` is a mirror `Relay`: relaying signed roots to it
is permissionless and each accepted root is authenticated by the same
signatures meeting the weight threshold, so authenticity still reduces to the
voter set — but only *conditional on the mirror running the real `Relay`
code*. Three additions therefore apply to a mirror: **liveness** (roots and
signing-policy updates must keep being relayed), **initialization** (a wrong
genesis signing policy is never self-correcting, since each new policy is
authenticated against the active one), and **its proxy admin** (the mirror is
planned to sit behind a proxy, and that admin can replace `verify`
wholesale).

An OApp that lists only this DVN makes it a single point of failure:
`commitVerification` needs no second attestation, so any forged verification
— a dishonest voter majority, a compromised mirror `Relay`, a compromised
`addSourceConfig`, or a malicious upgrade — commits arbitrary inbound packets
for that OApp. Recommend OApps pair this DVN with at least one independent DVN
in `requiredDVNs`.

The contract never trusts data decoded off-chain —
it re-derives the header and payload hash from the FDC-attested event, so a
faulty off-chain decode can only cause a revert, never a false verification.
One standing assumption: the attested `PacketSent` event's `sendLibrary`
field is not validated — the verifier checks the configured source Endpoint
as emitter and therefore trusts that Endpoint's send-library registration
governance.

**Upgradeability is part of the trust model.** The verifier is a UUPS proxy,
so verification authenticity trusts the Flare validator set (+
relayer/mirror) **and** governance's ability to replace the verifier logic —
bounded to a governance-only, publicly-visible upgrade that is delayed
whenever a nonzero timelock duration is configured. This is a deliberate
trade of "authenticity depends only on Flare consensus" for a stable,
upgradeable address that OApps don't have to migrate off after a fix; it
holds only under the permanent-trusted-governance model. The upgrade delay
lives in the (mutable) implementation — an upgrade that already passed the
timelock could in principle ship an implementation without it, but such an
implementation could already forge, so the first malicious upgrade is the
decisive event either way.

### Duplicate handling (live-vote guard; probe with `needsVerification`)

Four facts govern duplicates:

1. `verifyPacket` guards on the DVN's **live** `ReceiveUln302` vote
   (`hashLookup[headerHash][payloadHash][dvn]`): a submission must create or
   strengthen it. A redundant or weaker submission reverts
   (`AlreadyVerified`) atomically — Relay fee included — so an active vote
   can never be downgraded.
2. A successful `commitVerification` deletes votes for the DVNs in the
   effective receive-ULN config used for that commit. Normally that includes
   this DVN, clearing its live-vote guard so re-verification becomes possible
   when the Endpoint lifecycle permits it (e.g. the `nilify` recovery flow).
   If an OApp reconfigures and commits without
   this DVN, the old vote survives and an equal-or-weaker resubmission stays
   blocked.
3. The DVN keeps no separate verification record; `Verified` events (keyed
   by `keccak256(abi.encode(headerHash, payloadHash))`) are the historical
   trace.
4. `needsVerification(headerHash, payloadHash, minConfirmations)` (a free
   `eth_call`) reads only the live vote. It does not check pause state,
   source configuration, proof/header validity, or Endpoint lifecycle — an
   already-committed, not-yet-nilified packet also reads `true`. Before
   buying a proof the worker must additionally confirm that verification is
   not paused, the source is still configured, and the packet is still
   verifiable in the Endpoint lifecycle.

## External Dependencies

Managed through Soldeer (`foundry.toml [dependencies]`); imports are
authoritative for the exact symbols used.

- `flare-periphery` — FDC, FTSO, and Relay interfaces plus the
  ContractRegistry library
- `@layerzerolabs-lz-evm-messagelib-v2` — DVN/ULN interfaces, the PriceFeed
  interface, and ULN config types (integration tests compile the real
  `ReceiveUln302`)
- `@layerzerolabs-lz-evm-protocol-v2` — `ISendLib` and the EndpointV2
  machinery exercised by integration tests
- `@openzeppelin-contracts` / `@openzeppelin-contracts-upgradeable` —
  two-step upgradeable ownership, ERC1967/UUPS proxies, `Math`,
  `EnumerableSet`, `ReentrancyGuardTransient`
- `forge-std` — Foundry test utilities
