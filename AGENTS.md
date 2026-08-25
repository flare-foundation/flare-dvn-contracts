# Flare DVN Contracts - Agents Guide

## Project Overview

LayerZero V2 DVN (Decentralized Verifier Network) smart contracts backed by the
FDC (Flare Data Connector). A DVN proves that a LayerZero packet was genuinely
emitted on the source chain; here that proof is an FDC `EVMTransaction`
attestation verified against the destination chain's `Relay` Merkle root.
Canonical FDC roots are signed by Flare's signing-policy voter set (weighted
data providers, checked against a threshold — not the network validator set); a
non-Flare `Relay` mirror keeps that authenticity (permissionless relaying,
signature-authenticated roots) but adds a liveness dependency, trust in its
initialization, and trust in its per-chain UUPS upgrade owner (not a
ProxyAdmin - the intended Relay authorizes upgrades through its own owner
timelock), and our own UUPS upgrades add governance
to the trust model (see Trust model). Flare-family chains can themselves be
LayerZero endpoints.

`FdcVerifierDVN` is one UUPS proxy per chain. Its receive side authenticates
source `PacketSent` logs through FDC and records this DVN's vote in
`ReceiveUln302`; a later successful `commitVerification` passes the packet to
EndpointV2. Its send side implements `ILayerZeroDVN` (`getFee` permissionless;
`assignJob` callable only by allowlisted message libraries, and both reject
non-empty per-DVN options) with a replaceable but never-clearable fee lib,
which also may not quote zero. Sources are configured per LayerZero endpoint id
and enumerable on-chain (`getConfiguredSrcEids`) - sources are the trust
surface, so what the DVN accepts is a readable fact, not an event replay.
Source additions, pause-role changes (except unpauser removal),
timelock-duration changes, and upgrades
use the owner timelock, as do the send-side wiring, the pricing setters
(including `setPriceFeed`), the receive-library pointer and fee withdrawal;
the removals that stop a route, and `removeUnpausers`, are the immediate
owner operations. The
off-chain worker lives in another repository; the deployment tooling is in
this one (`deployment/`).

## Tech Stack

- Solidity `^0.8.27`, compiled with solc 0.8.35
- Foundry (`forge`) for build, test, and coverage
- Soldeer for Solidity dependency management
- TypeScript for deployment helpers, run directly through `tsx`
- EVM target: Cancun
- Optimizer enabled with 200 runs and `via_ir = true`
- Package manager for Node tooling: `pnpm`

## Commands and Conventions

Follow `CONTRIBUTING.md` for setup, build/test/lint/coverage commands, Solidity
and TypeScript style, and commit conventions. Always include a commit body
explaining what changed and why. Agent-specific rules:

- Do **not** run `forge fmt`; Solidity is hand-formatted in the house style.
- Inline assembly must carry a `// solhint-disable-next-line
  no-inline-assembly` annotation.
- Aim for **zero solhint ordering warnings**, but keep an order that reads
  better where the two conflict — a lever next to the function it reverses, a
  getter beside its setter. When leaving one, say which and why rather than
  reordering into a worse layout.
- Legitimate new words (identifiers, EVM opcodes, project terms) go in the
  `words` list of `.vscode/cspell.json`; the CI `spellcheck` job is advisory.
- After changing any implementation, storage layout, or initializer, also run:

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
- Mock external interfaces with plain contracts exposing matching signatures —
  the caller dispatches by selector at runtime. Judge it case by case: a
  contract earns its keep for a stateful dependency many tests exercise
  (`Relay`, `ReceiveUln302`, the fee lib), and there it should carry
  per-condition hooks rather than one global switch, so each guard can be
  reached in isolation. For a one-off return `vm.mockCall` is equally fine and
  smaller. Prefer whichever leaves less to read, not whichever matches the
  files already there.

### Deployment

```bash
pnpm deploy_dvn <network>     # coston2 | sepolia | base-sepolia | local
```

The [deployment guide](docs/deployment.md) is the reference: what a run does,
the config schema, everything the pre-flight refuses and warns on, the two
meshes and their pins, post-broadcast verification, recovery from an
interrupted run, `Relay` onboarding, and the order production activation has
to happen in. Read it before changing `DeployDvnStack` or the wrapper.

Three properties constrain the script itself, and breaking any of them moves
an address that other chains have already agreed on:

- **Only the DVN proxy is deterministic**, through CREATE3; the fee lib and
  both implementations are ordinary nonce deployments on purpose.
- **Salts are constants in the script, never config**, and they are
  namespaced by the deploying account. Redeploying onto a chain that already
  carries a stack means bumping the version in code, deliberately.
- **The address does not commit to the code**, unlike CREATE2, so verifying
  "the DVN is at 0xABC everywhere" is still a per-chain code-hash check.

## Project Structure

```text
contracts/
  dvn/                the DVN verifier + pricing hook and their proxies,
                      split implementation/ + interface/ (II* internal
                      interfaces)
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
carry the events, errors, and user-facing function signatures. Domain-specific
governance functions are declared in internal `II` interfaces (`is I...`) under
the domain's `interface/` folder — inherited Ownable, timelock, and UUPS
functions remain on their base contracts. Every interface-implementing function
carries an `@inheritdoc` naming its declaring interface. Tests reference errors
through the interface, e.g. `IFdcVerifierDVN.WrongSourceId.selector`.

## Architecture

### Verification flow

`verifyPacket(IEVMTransaction.Proof)` performs, in order:

1. Calls `relay.verify` with **no value**. `verifyPacket` is non-payable and
   computes no fee: every supported deployment charges this DVN nothing for
   protocol 200 — a mirror because it exempts this DVN, a home Relay because
   its fee is zero by construction and cannot be set. The fail-closed case
   is a mirror whose exemption lapses while its fee is nonzero: the Relay
   rejects the zero-value call rather than being paid. Paying Relay fees
   would first require a separately audited DVN upgrade. See
   [deployment](docs/deployment.md) for the check that enforces the
   exemption.
2. Verifies the FDC attestation leaf against the `Relay` Merkle root
   (`relay.verify`). Authenticity follows the configured Relay: native Flare
   consensus, or the mirror trust described in the trust model.
3. Validates the attested response shape: attestation type is `EVMTransaction`,
   `listEvents` is set, exactly one requested and one returned log with
   matching index, transaction status is success, and the log is not removed.
4. Confirms the single event is `PacketSent`.
5. Reads the packet header through LayerZero's own `PacketV1Codec`, straight
   from calldata, and checks the packet version and that the destination EID is
   this chain (`localEid`). Using their library rather than replicating the
   offsets keeps one definition of the wire format — the same one
   `ReceiveUln302` parses the header with.
6. Loads the `SrcConfig` for the header's source EID (must be configured)
   and checks the attestation source id, that the requested confirmations meet
   the config's floor (stronger proofs are accepted), and the `PacketSent`
   emitter.
7. Requires the submission to create or **strengthen** this DVN's live ULN vote
   (no-downgrade guard; a redundant submission reverts with `AlreadyVerified`
   atomically — the gas is still spent), then calls
   `ReceiveUln302.verify(packetHeader, payloadHash, provenConfirmations)` —
   the proof's proven value, not the config floor.

The DVN moves no value at any point and needs no payable `receive` or
`fallback`.

### Send side

`SendUln302` calls `getFee`/`assignJob` on every DVN in an OApp's send config
during `quote()`/`send()`. `assignJob` is restricted to allowlisted message
libraries (set at initialization; `addMessageLibs`/`removeMessageLibs`
afterwards). Pricing is delegated to a fee lib, set at initialization and
replaceable via `setFeeLib` but never clearable, so every proxy keeps a pricing
hook configured: both the initializer and the setter reject a zero address, and
the deploy script refuses a missing `feeLib` on every network. Only nonzero is
enforced - a hook that cannot price fails at quote time. A configured lib that
*returns* zero is refused too (`ZeroFeeQuoted`), since a valid quote always
carries `fixedUsd`. Fees a message library accrues to this DVN are collected
with `withdrawFee(lib, to, amount)` (owner, timelocked).

`FdcDVNFeeLib` is initialized with its global pricing fields
(`IIFdcDVNFeeLib.FeeLibConfig`: source decimals, PriceFeed, the gas inputs for
both priced transactions, and `fdcHomeEid`); destinations are configured
separately (`setDstConfigs`). Every field except the decimals and `fdcHomeEid`
keeps an owner setter validating identically to initialization — those two are
deployment identity, so correcting either means a new fee lib and a
`setFeeLib`. It quotes `fee = max(verifyFee + rootRelayFee, minFeeWei) +
fixedUsd * 10^srcNativeDecimals * ratioDenominator / (1e18 * srcNativeUsd)`
in source-native wei - the floor guards the summed gas legs, before the USD
term is added - rounding the USD division up (the PriceFeed's internal math
floors); `IFdcDVNFeeLib` documents each field.

The gas inputs are **global, not per destination**, sized for the supported
worst case: the same `verifyPacket` and root relay run wherever the packet
lands, so the destination's own gas price and calldata rate are the main
variable - though actual gas also moves with the Relay and ULN
implementations and the chain's execution rules, so revalidate when a target
changes. `DstConfig` holds `fixedUsd` and `minFeeWei`,
packed into one slot. `fixedUsd` must be nonzero: it is the only margin over
modelled gas cost, and its presence is what marks a destination configured at
all. `minFeeWei` may be zero, but the config key is required, so a floorless
destination declares that explicitly.

- The gas legs come live from **LayerZero's on-chain `PriceFeed`**
  (`setPriceFeed`) — the same contract LayerZero's own DVN and executor fee
  libs quote from, maintained by LayerZero's price updaters. The two
  destination transactions are estimated separately because L2-style fee models
  charge per-transaction overhead. An unconfigured destination can return a
  zero fee and price ratio instead of reverting; `getFee` rejects a zero fee or
  ratio **on each leg**, and a zero shared denominator (`InvalidGasQuote`), so
  missing pricing is never quoted as free. Both the fee and the ratio are
  needed: the OP-stack model prices the L1 leg from Ethereum's entry, so it can
  return a nonzero fee alongside a zero ratio when the destination's own entry
  was never pushed.
- The **root-relay leg** covers pushing one FDC Merkle root to the
  destination's mirror `Relay`, dominated by signing-policy signature
  verification and so tracking destination gas price. Skipped for the one
  destination equal to `fdcHomeEid` — the chain whose canonical `Relay` already
  holds this deployment's FDC roots, so nothing is relayed to it. That is a
  config field, not a constant: the exempt chain follows whichever FDC instance
  the mesh reads (Coston2 at `40294` for the tracked configs, Flare at `30295`
  for a mainnet mesh), and it is **not** the chain the fee lib sits on — a
  Sepolia fee lib in the Coston2 mesh carries `40294` while its own eid is
  `40161`. The deploy script cross-checks it against
  `Relay.signingPolicySetter()`, which is zero on a mirror and set on the chain
  whose voter set signs the roots. **Known margin:** one root serves every
  packet in its ~90s voting round and the worker batches per round, so charging
  per packet over-recovers as volume grows; lower `rootRelayGasUnits` to
  amortize.
- A per-destination **`minFeeWei` floor** on the summed gas legs, in
  source-native wei, with the converted `fixedUsd` added on top - so a
  collapsed gas model (a dropped or unset PriceFeed entry, a zero L1 data
  leg) is caught without the margin being absorbed into covering gas, and
  the total never falls below `minFeeWei` plus the margin. Zero means no
  floor, and the config key is required - a floorless destination says zero
  out loud. It needs retuning when the native token's value drifts, which is
  why the margin itself stays USD-denominated.
- The **USD leg** converts `fixedUsd` at the PriceFeed's own
  `nativeTokenPriceUSD`, scaled by its `priceRatioDenominator` — read from the
  same call rather than hardcoded to 1e20, since it is owner-settable there.
  `srcNativeDecimals` is load-bearing only here — set it wrong and this term
  mis-scales by orders of magnitude while the gas legs stay right. **A zero
  price reverts (`InvalidSrcUsdPrice`), and that is the only detectable
  failure**, because no PriceFeed value carries a timestamp.
- The fee lib is a UUPS proxy with a stable consumer address; upgrade handling
  lives in Governance. `setPriceFeed` traverses the timelock like the
  destination and gas setters: installing a feed points every quote at a
  contract this repo cannot verify, and a mistyped value mis-prices a route
  with every gate still passing. The deploy script aligns owner and timelock
  for the fee lib it deploys.
- **The live price data is pushed into LayerZero's PriceFeed** — destination
  gas price, calldata rate, cross-chain price ratio, and the source native USD
  price — by an approved updater or by the feed's owner, which passes the
  updater check too. The rest of the model is owner-only: the ratio
  denominator, the per-destination fee model, the compression settings and the
  updater set, and the PriceFeed itself is upgradeable, so monitor those
  alongside the pushed values. No destination-chain or oracle value is fetched
  at quote time — the fee lib reads the feed's stored snapshots live, but
  nothing behind them; no FTSO feed is read and no price store is deployed.
  None of the PriceFeed's price, updater, denominator, model or compression
  setters emits an event, and its updater mapping is not enumerable, so
  staleness is detectable **only off-chain**, and only by
  polling getters and reading owner/updater calldata — monitor per
  destination and compare quotes against verification receipts. An updater
  compromise therefore moves our fee directly. Clearing the feed fails
  closed but is timelocked, so the immediate halts are `removeMessageLibs`
  for the whole send side and `removeDstConfigs` for a single route;
  `setFeeLib` cannot be cleared at all. A chain that is never an FDC source
  simply has no dst configs, so its outbound quotes revert.
- The gas inputs have no default: `verifyGasUnits`/`verifyCallDataSize` and
  `rootRelayGasUnits`/`rootRelayCallDataSize` must all be measured, both gas
  values on the PriceFeed's convention — **including** the 21,000 transaction
  overhead and **excluding** calldata gas, which it prices from the paired
  size input. `testWorstCaseVerifyGasFitsTheConfiguredBudget` measures the
  verify leg at the declared packet ceiling against `FaithfulRelay` - which
  does the production Merkle walk and exemption-aware fee read, unlike
  `MockRelay`, whose bookkeeping writes would swamp the number - and asserts
  both the budget and at least 50% headroom;
  `testWorstCaseProofFitsTheCallDataBudget` does the same for the calldata
  size. The testnet configs carry values derived from those measurements and
  from Coston2's own 9-voter signing policy. A mainnet mesh needs its own:
  the root-relay pair scales with the signature count its policy requires,
  and the verify leg must be re-measured against real destination receipts, where
  `gasUnits` is `gasUsed` minus the transaction's calldata gas.
- **Packet-size ceiling (worker-enforced)** — the *packet*, not the
  application message: an encoded packet adds 113 bytes of header and guid,
  so an OApp's `maxMessageSize` must satisfy `maxMessageSize + 113 <=
  ceiling`. Verification cost — FDC proof,
  calldata, memory, hashing, and destination gas — grows with packet size, but
  the DVN quote is fixed and the `getFee` interface has no message-size input.
  So the worker must refuse packets above a maximum supported size **before**
  purchasing the FDC proof (an on-chain reject at `verifyPacket` would not
  refund the already-bought proof), `verifyCallDataSize` and `verifyGasUnits`
  must be priced against that worst-case size, and the DVN must not be
  advertised to OApps whose configured `maxMessageSize` exceeds the ceiling.
  Enforcement lives in the off-chain worker, not these contracts.
- The source native's decimals are fixed at proxy initialization
  (`srcNativeDecimals`, 1..36) and scale only the fixed USD term; the gas term
  needs no decimals handling because the PriceFeed's price ratio already
  converts destination cost into source-native wei.

The confirmation ceiling and the options ban are enforced **twice**, once in
the DVN and once in the fee lib, and the duplication is deliberate. Both are
statements about what the DVN can deliver rather than what a job costs, so they
belong in the contract that cannot be swapped out — a fee lib author reasoning
about pricing has no cause to remember FDC's `uint16` field, and `assignJob` is
where the money is taken. The lib carries its own copies because its `getFee`
is separately callable, and a direct quote owes the same answer a quote through
the DVN would give. Going through the DVN, the lib's copies are unreachable;
the errors share their selectors, so a test must call the lib directly to prove
them.

### Worker requirements

Operational rule: a source config's `requiredConfirmations` is a security
floor. Before buying each proof, the worker must resolve the receiver's
**current effective** receive library and ULN config (OApps can change them at
any time), determine whether the supported `ReceiveUln302` is the route's
current *or* an unexpired grace library - the Endpoint accepts either, and the
vote commits under whichever library it goes through, so read the ULN config
from that library - and prove at least the **greatest of three** values: the
`confirmations` assigned with the job on the source chain
(`AssignJobParam.confirmations`, from the *sender's* send-side ULN config -
capture it when the job is taken, since it cannot be reconstructed later from
mutable config), this DVN's source-config floor, and the receiver's current
effective receive-ULN `confirmations`. Gate `needsVerification` on the same
target. Proving only the destination's requirement would commit a packet at
less depth than the sender paid for. Note what that maximum is and is not: the
chain enforces the last two — the source floor in `verifyPacket`, the
receiver's value at commit — while the send-side value is source-chain
calldata that never reaches the destination, so it binds this worker and
nothing else. `verifyPacket` is permissionless, so a third party can submit a
shallower proof and have the packet committed at any depth the receive config
accepts; no destination-chain check can prevent that without a second
attestation of our own source-side state. The deploy-time warning checks only
the chain's default ULN config; onboarding checks do not replace this job-time
read. Requirements above 65,535 cannot be proven (FDC's field is `uint16`).
Both entry points reject them (`ConfirmationsExceedFdcMax`): the send side for
the sender's own demand, and `needsVerification` for the receiver's — the two
configs are independent and live on different chains, so neither check covers
the other.

### Governance

The contracts use one-step ownership (`OwnableUpgradeable`) with renunciation
disabled: a transfer is atomic and immediate, and unrecoverable if the target
is wrong — a deliberate trade, with the deploy pre-flight's owner checks as
the guard. For newly deployed proxies, `DeployDvnStack` uses the deployer as
temporary owner, configures the stack, and then — **only when the config
supplies a nonzero duration and owner** — arms the timelock and hands
ownership over as its final act. A zero `owner`, or one
equal to the deploying key, is rejected unless the config declares
`keepDeployerAsOwner` — so a stack either names real governance or says out
loud that the deploying key keeps it; a zero duration only warns.
`OwnableWithTimelock` (adapted from flare-smart-accounts) gates the
security-sensitive calls:

The split is by direction, not by contract, as a *tendency*: anything that
expands capability, extends trust or can mis-price a route tends to wait, while
incident levers stay immediate — so governance can always stop a route at once,
it just cannot adjust one at once. Read the exact lists below rather than the
slogan, because there are deliberate exceptions in both directions: pauser
removal and `withdrawFee` are timelocked though they withdraw capability,
while `transferOwnership` and `removeUnpausers` are immediate — the former
though it moves the trusted role, the latter because delaying it would
shield a compromised unpauser.

- `onlyOwnerWithTimelock`: `setSrcConfigs` (adding a source can weaken
  verification), `addMessageLibs` (an allowed library assigns jobs and is a
  `withdrawFee` target), `setFeeLib` (replaces pricing wholesale),
  `setDstConfigs`, `setVerifyGas`, `setRootRelayGas` and `setPriceFeed` (a
  mistyped value mis-prices or bricks a route while every gate still
  passes), `setReceiveUln302` (it moves where every future vote lands),
  `addPausers`, `removePausers` and `addUnpausers`,
  `withdrawFee` (value extraction), `setTimelockDuration` (max 7
  days), and `upgradeToAndCall` on both contracts. With a nonzero duration the
  owner's call only queues (`CallTimelocked`), anyone executes it after its ETA
  (`executeTimelockedCall`), and the owner can cancel; with duration zero it
  executes immediately. Lowering a nonzero duration itself traverses the
  current timelock.
- Immediate `onlyOwner`: `removeSrcConfigs`, `removeMessageLibs` and
  `removeDstConfigs` (the incident levers), `removeUnpausers` (the remedy
  against a compromised unpauser), `cancelTimelockedCall`, and
  `transferOwnership` — one step and immediate, so the pre-flight's owner
  checks are the only guard against a wrong address.

Deploy is unaffected: the duration starts at zero and is armed last, so a run
that applies destination configs still executes them immediately.
- `pause`/`unpause` are immediate and role-gated, and guard **both**
  `verifyPacket` and `assignJob`: the pause is a mesh-wide kill switch, so a
  paused instance stops taking on obligations as well as verifying. `getFee`
  and the `needsVerification` probe are guarded too, so a quote or probe
  while paused fails instead of
  advertising a paused route - it is not a promise the later send will
  succeed, since the allowlist, pricing and pause state can all change in
  between. For a price while paused, read the fee lib directly. Production
  must provision nonzero pauser
  and unpauser sets — the tracked testnet configs are empty, which leaves no
  fast pause valve. A compromised pauser now controls both directions'
  liveness on its chain, including every outbound OApp that lists this DVN
  (LayerZero's fee loop has no `try`/`catch`), and a
  compromised unpauser can defeat an emergency pause. The remedies differ
  on purpose: **pauser removal is timelocked** — under an owner-key
  compromise the delay keeps the pause valve alive — so the
  `setTimelockDuration` choice (max 7 days) is the worst-case window for a
  hostile pauser; **unpauser removal is immediate**, since abusing it only
  keeps the system paused, while delaying it would shield a compromised
  unpauser for the whole window.
- Every proxy initializes with timelock duration zero; production configuration
  must set a nonzero duration explicitly. The tracked testnet configs use zero,
  so upgrades there execute immediately.

Storage in both implementations must be preserved across upgrades: append only
to sequential storage, append only within each existing ERC-7201 namespace
schema, and give any new namespaced module a unique derived slot. The rule
binds once an implementation is live: the enumerable eid sets were appended
last, before any deployment, and `test/SequentialStorageLayout.t.sol` pins
every slot and offset - the sets' two slots each included - so a later
change has to be deliberate. The blocking
CI job `validate-upgrade` currently runs the OpenZeppelin validator **without a
reference build**: it checks present-version hazards (constructor/initializer,
unsafe operations, UUPS shape) but does not yet diff storage against a deployed
implementation. The constructor waiver suppresses the validator's constructor
check, so the `testImplementationCannotBeInitialized` tests — not the validator
— guard `_disableInitializers()`. The validator reads the annotated ERC-7201
namespace schemas; `test/StorageNamespaces.t.sol` separately asserts the
hand-derived timelock and pause slots are correct, pairwise distinct, and
collision-free with the proxy slots, and pins every field's slot and offset
inside both.

**Populating state a new version adds.** A proxy upgrade runs no constructor
and cannot re-run `initialize`, so an appended field reads zero until something
writes it. Ship the migration in the new implementation under
`reinitializer(N)` and pass it as `upgradeToAndCall` data, so the
implementation swap and the write land in one transaction. Four things are easy
to get wrong, and `test/utils/FdcVerifierUpgradeMock.sol` is the worked
example:

- **Do not gate it `onlyOwner`.** A timelocked `upgradeToAndCall` is replayed
  by `executeTimelockedCall` as a proxy self-call, so `msg.sender` inside the
  migration the proxy delegates into is the proxy itself. Guard `owner() ||
  address(this)`.
- **The guard is mandatory, not defensive.** An upgrade executed without
  migration data leaves the reinitializer version unspent, so the function
  stays callable by anyone and the caller picks the value.
  `testMigrationReinitializerRejectsStranger` pins this.
- **Annotate it `@custom:oz-upgrades-validate-as-initializer`.** The validator
  skips a reinitializer by default and says so on every run, so an unannotated
  migration goes unchecked.
- **Idempotence is not a substitute** unless the migration derives what it
  writes from existing state. A caller-supplied value cannot be idempotent, and
  a hand-rolled `require(field == 0)` breaks when zero is the intended value.

**At the first deployment, capture the reference build before anything else.**
Copy `artifacts-upgrades/build-info` for the deployed implementations into a
tracked, version-named directory: CI artifacts expire in a day and
`artifacts-upgrades/` is untracked, so the window closes with the broadcast and
reference validation becomes impossible for every later upgrade. Then add it to
the gate, per contract:

```sh
npx openzeppelin-upgrades-core validate artifacts-upgrades/build-info \
  --contract contracts/dvn/implementation/FdcDVNFeeLib.sol:FdcDVNFeeLib \
  --referenceBuildInfoDirs deployment/build-info-v1 \
  --reference build-info-v1:FdcDVNFeeLib \
  --requireReference
```

The reference directory's basename becomes the `--reference` prefix and must
differ from `build-info`, or the run fails on a duplicate short name. Rehearsed
against a snapshot of a build that was never deployed: an unchanged candidate
passes, and both a sequential reorder and a reorder inside the `PauseState`
namespace fail by name (`Deleted 'pausers'` / `Inserted 'pausers'`).

### Incident response

`pause()` (any pauser) is the fastest halt: on the receive side it stops new
`verifyPacket` calls before any destination gas is spent and reverts the
`needsVerification` probe; on the send side it stops `getFee` quotes and new
`assignJob` sales. All without waiting for the timelock. It does not revoke
votes already written to `ReceiveUln302`, and
it does not cancel or refund jobs already sold - those stay paid obligations.
**Pause the whole mesh, not one chain.** A DVN instance sells jobs leaving its
chain and verifies packets arriving at it - different packets - so pausing one
chain neither stops the jobs other chains are selling into it nor is implied by
them. The invariant is operational: fan out to every instance and alert until
all report paused, because nothing on-chain enforces it and the rollout is not
atomic.

**A send-only stop does not use the pause.** `removeDstConfigs` (one route) and
`removeMessageLibs` (the chain) are immediate and owner-held, with timelocked
re-adds; `setPriceFeed(0)` still fails every quote closed but is timelocked
since `280fa2a`, so it is a planned stop rather than a brake. All three leave
verification running, which is usually what you want - the packets an instance
verifies are not the ones it sells.

`removeSrcConfigs` likewise stops only **new** votes. Votes live in
LayerZero storage (`hashLookup[headerHash][payloadHash][dvn]`), and
`commitVerification` consumes them without consulting this DVN again. So: a
stored vote remains committable after removal; a public removal can be
front-run by one last
`verifyPacket` (coordinate privately/atomically where possible); and old votes
are not bound to a config generation — remove + re-add does not invalidate
them. A complete response therefore also rotates the affected OApps' current
receive-ULN/DVN configuration, coordinated with the OApp owners — and the
current library alone is not enough, since an unexpired grace library stays
valid under its own ULN config and a route can still commit through it, so
expire or remove it too, or harden every receive library still valid for that
pathway. Use `nilify`
for packets already committed to the Endpoint but not yet executed;
nilification does not neutralize an unconsumed stored vote (a later successful
commit can overwrite the NIL hash), so pair it with the rotation above.

**Cancel queued timelocked calls before removing a source.** Queued calls are
keyed only by calldata hash, with no expiry, proposer, or config generation.
Removing a source does not cancel a queued `setSrcConfigs`; anyone can
execute it once its ETA passes, with no fresh approval or delay (execution
emits `TimelockedCallExecuted`). Enumerate outstanding queues from
`CallTimelocked` events, cancel every entry relevant to the affected EID, and
only then remove. A failed execution attempt restores the deleted queue entry,
so a stale entry stays live until explicitly cancelled. The same hygiene
applies outside incidents: cancel all outstanding queued calls before
governance is transferred (one atomic step - there is no acceptance to wait
for); cancel superseded `setTimelockDuration` queues as soon
as a replacement is queued; and keep an authoritative off-chain index of
outstanding queues reconstructed from `CallTimelocked`,
`TimelockedCallCanceled`, and `TimelockedCallExecuted` events.

**Fee-lib pricing incidents.** If LayerZero's PriceFeed goes stale, hostile, or
misconfigured for a destination (detectable only off-chain), `setPriceFeed(0)`
fails closed - all quotes revert, the send side halts, verification is
unaffected - but it is timelocked, so it is a decision rather than a brake. The
immediate stops are `removeMessageLibs` for the whole send side and
`removeDstConfigs` for one route.

Understand the blast radius before pulling any of them, because it is total.
`SendUlnBase` sums DVN fees in a bare loop with no `try`/`catch`, so **any**
revert from `getFee`/`assignJob` fails the OApp's whole `quote()`/`send()`.
Listing this DVN as *optional* provides no insulation: `optionalDVNThreshold`
is consulted only at commit time, never at pricing time, so a 1-of-3-optional
OApp that could tolerate this DVN being down still cannot send at all. The same
applies to `UnknownDst`, `PriceFeedNotSet`,
`ConfirmationsExceedFdcMax`, `UnsupportedOptions` and `InvalidSrcUsdPrice`.
Affected OApps can only escape by changing their on-chain send config.

Clearing the DVN's fee lib is not available as a response: `setFeeLib(0)`
reverts, so every proxy keeps a pricing hook configured (only nonzero is
enforced; a hook that cannot price fails at quote time). The only graceful
mitigation is `removeDstConfigs` for a single route, and there is no on-chain
signal to trigger it: the PriceFeed carries no timestamp, so detection has to
come from off-chain monitoring of LayerZero's price updater.

### Trust model

The authenticating set is Flare's **signing-policy voter set** — registered
data providers weighted by stake and delegation, checked against a normalized
weight threshold. It overlaps the validator set but is not identical to it, so
reason about voters, not validators.

The mode that matters is set by `signingPolicySetter`, not by which chain the
Relay sits on. In **setter/home** mode the Relay holds roots natively and
additionally trusts that setter, which installs each policy directly. In
**mirror** mode roots are relayed in - by anyone, each authenticated by
the same signatures against the same threshold, so the relayer is a liveness
dependency rather than an authenticity one — and two further conditions apply:
**initialization** (genesis policy, source chain id, schedule and finalization
window all correct; a wrong genesis policy is not self-correcting through
ordinary relay) and **liveness** (roots and policy updates must keep arriving).
A Flare-family chain that is not the mesh's FDC home also runs a mirror.

Under the intended Relay, **both modes are UUPS proxies whose upgrade goes
through the Relay's own owner timelock** — the same `OwnableWithTimelock`
this repo uses — so each deployment's per-chain owner (a multisig) can
replace `verify` and therefore forge or reject proofs, the strongest role
in the model. The delay makes a queued upgrade visible rather than
preventing it. That same owner also governs protocol fees, the collector,
the optional ERC-20 `feeToken` and fee exemptions, on mirrors only — home
mode rejects them all. Check
that owner per chain before onboarding. `docs/specs/TrustModel.md` is the
canonical treatment.

An OApp whose *effective* receive config admits a valid quorum using this
DVN's vote and no independent DVN's - as the only required DVN with no
independent optional vote also required, or an optional-only set with
threshold 1, or an overlap resolving to us alone -
makes it a single point of failure: any forged verification —
a dishonest voter majority, a compromised mirror `Relay`, a compromised
`setSrcConfigs`, or a malicious upgrade — commits arbitrary inbound packets
for that OApp. A second independent DVN in `requiredDVNs` is what removes
that concentration, but whether to run one is the OApp's own risk decision -
state the consequence to integrators, do not prescribe their config.

The contract never trusts data decoded off-chain — it re-derives the header and
payload hash from the FDC-attested event, so a faulty off-chain decode can only
cause a revert, never a false verification.

**One accepted risk, stated in full: a packet's `sender` is only as honest as
the source send library.** `EndpointV2` emits `PacketSent(encodedPayload,
options, sendLibrary)` with `encodedPayload` taken verbatim from whichever send
library the *sending* app is configured to use; the Endpoint does not check
that those bytes match the packet it asked for (`EndpointV2.sol`, the `emit`
directly after `ISendLib(...).send`). A library registered on that Endpoint can
therefore emit a header naming any `sender` — including another OApp's trusted
peer — for a message that OApp never sent. The log is genuine, FDC attests it
honestly, and this verifier votes for it. The victim cannot prevent it by
configuration, since the attacker routes through their own app and their own
library. The precondition is not attacker-controlled: the Endpoint owner must
register a malicious library, or an already-registered one must be compromised.

**Accepted rather than fixed, deliberately.** An Endpoint-owner compromise
opens cheaper doors than this one — swapping a destination's default receive
library bypasses DVNs entirely for OApps on default configs — and the available
fix carries a liveness risk likelier than the attack it prevents. That fix: the
third event field is Endpoint-written and unforgeable, so the expected library
could be pinned per source in `SrcConfig` and checked in `verifyPacket` (a
few lines; appending to a mapping-value struct is layout-safe, so there is no
deploy deadline). The costs are that a stale pin after a LayerZero library
migration takes that route down for the length of the `setSrcConfigs`
timelock, and that OApps using a non-default send library would stop verifying.
This is also not a deviation from the common design: LayerZero's own reference
DVN does no on-chain source verification at all — its `execute()` checks a
signer quorum over arbitrary calldata and never parses a packet — so it could
not make this check even in principle. That is an observation about that
implementation, not a survey of every DVN; we can make it only because the
attested log is parsed in the contract. **Reopen if** the assumption becomes
unacceptable to an integrator - but note the pin would not make this DVN
independent of LayerZero: the Endpoint, the receive library and their
governance remain dependencies either way.

**Upgradeability is part of the trust model.** The verifier is a UUPS proxy, so
verification authenticity trusts Flare's signing-policy voter set, the
`Relay`'s implementation and its per-chain upgrade owner in **either** mode -
plus, in mirror mode, that Relay's initialization, with the root relayer a
liveness dependency only, since relaying is permissionless and roots carry
their own signatures - **and** governance's ability to replace the verifier
logic — bounded to a governance-only, publicly-visible upgrade that is delayed
whenever a nonzero timelock duration is configured. This is a deliberate trade
of "authenticity depends only on Flare consensus" for a stable, upgradeable
address that OApps don't have to migrate off after a fix; it holds only under
the permanent-trusted-governance model. The upgrade delay lives in the
(mutable) implementation — an upgrade that already passed the timelock could in
principle ship an implementation without it, but such an implementation could
already forge, so the first malicious upgrade is the decisive event either way.

### Duplicate handling (live-vote guard; probe with `needsVerification`)

Four facts govern duplicates:

1. `verifyPacket` guards on the DVN's **live** `ReceiveUln302` vote
   (`hashLookup[headerHash][payloadHash][dvn]`): a submission must create or
   strengthen it. A redundant or weaker submission reverts (`AlreadyVerified`)
   atomically, so an active vote can never be downgraded.
2. A successful `commitVerification` deletes votes for the DVNs in the
   effective receive-ULN config used for that commit. Normally that includes
   this DVN, clearing its live-vote guard so re-verification becomes possible
   when the Endpoint lifecycle permits it (e.g. the `nilify` recovery flow). If
   an OApp reconfigures and commits without this DVN, the old vote survives and
   an equal-or-weaker resubmission stays blocked.
3. The DVN keeps no separate verification record; `Verified` events (keyed by
   `keccak256(abi.encode(headerHash, payloadHash))`, carrying the proven
   confirmation count — each vote's strength) are the historical trace.
   Whether a vote was initial or replaced a live one is not decidable from
   one event alone: a commit may have cleared the prior vote in between.
4. `needsVerification(headerHash, payloadHash, minConfirmations)` (a free
   `eth_call`) reads only the live vote, and reverts while the DVN is
   paused — treat that revert as a hard stop, not an error to retry. It does
   not check source configuration, proof/header validity, or Endpoint
   lifecycle — an
   already-committed, not-yet-nilified packet reads `true` whenever that
   commit consumed this DVN's vote, which is the normal case but not the only
   one (point 2). Before buying a proof the worker must additionally confirm
   the source is still configured and the packet is still verifiable in the
   Endpoint lifecycle; a pause can also land between a successful probe and
   the submission, where `verifyPacket` still reverts.

## External Dependencies

Managed through Soldeer (`foundry.toml [dependencies]`); imports are
authoritative for the exact symbols used.

- `flare-periphery` — FDC and Relay interfaces
- `@layerzerolabs-lz-evm-messagelib-v2` — DVN/ULN interfaces, the PriceFeed
  interface, and ULN config types (integration tests compile the real
  `ReceiveUln302`)
- `@layerzerolabs-lz-evm-protocol-v2` — `ISendLib` and the EndpointV2 machinery
  exercised by integration tests
- `@openzeppelin-contracts` / `@openzeppelin-contracts-upgradeable` —
  upgradeable ownership, ERC1967/UUPS proxies, `Math`, `EnumerableSet`
- `forge-std` — Foundry test utilities
