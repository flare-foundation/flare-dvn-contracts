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

`FdcVerifierDVN` is one UUPS proxy per stack: a chain's production stack, and
its staging stack where one is deployed. Its receive side authenticates,
through FDC, the `JobAssigned` log its source-chain instance writes in
`assignJob`, and records this DVN's vote in `ReceiveUln302`; a later successful `commitVerification` passes the packet to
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

- Solidity `^0.8.35`, compiled with solc 0.8.35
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
- Before changing any implementation, storage layout or initializer, read
  [the development guide](docs/development.md): what may be appended where,
  how to ship a migration for state a new version adds, and how the frozen
  reference build gates storage-layout changes.
  After the change, also run:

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

When a dependency changed:

```bash
pnpm audit:deps          # no high or critical advisory left unaccepted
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
pnpm deploy_dvn <network>     # coston2 | sepolia | arbitrum-sepolia | flare | ethereum | local
pnpm deploy_dvn <chain>-staging   # that chain's staging stack
pnpm deploy_dvn <network> --implementation-only   # a new verifier implementation
pnpm prepare_dvn_upgrade <network>                # the owner's upgrade batch, rehearsed on a fork
```

The [deployment guide](docs/deployment.md) is the reference: what a run does,
the config schema, everything the run refuses and warns on, the two
meshes and their pins, the staging stack beside production on each chain,
post-broadcast verification, upgrading the verifier, recovery from an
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

1. Validates the attested response shape: attestation type is `EVMTransaction`,
   `listEvents` is set, exactly one requested and one returned log with
   matching index, transaction status is success, and the log is not removed.
2. Confirms the single event is `JobAssigned` and reads the packet header
   (exactly 81 bytes) and payload hash from it. The log holds only those and
   the job's confirmations, which `verifyPacket` does not read, so the
   proof's size does not depend on the message or the options.
3. Reads the packet header through LayerZero's own `PacketV1Codec`, straight
   from calldata, and checks the packet version and that the destination EID is
   this chain (`localEid`). Using their library rather than replicating the
   offsets keeps one definition of the wire format — the same one
   `ReceiveUln302` parses the header with.
4. Loads the `SrcConfig` for the header's source EID (must be configured)
   and checks the attestation source id, that the requested confirmations meet
   the config's floor (stronger proofs are accepted), and that the emitter is
   this DVN's proxy on that chain (`srcDvn`).
5. Verifies the FDC attestation leaf against the `Relay` Merkle root
   (`relay.verify`), only now, so a mirror's fee exemption checks only
   responses claiming one of this DVN's jobs; the Relay decides whether the
   claim is genuine. Authenticity follows the configured Relay: native
   Flare consensus, or the mirror trust described in the trust model. The
   call carries **no value**. `verifyPacket` is non-payable
   and computes no fee: every supported deployment charges this DVN nothing
   for protocol 200 — a mirror because it exempts this DVN, a home Relay
   because its fee is zero by construction and cannot be set. The
   fail-closed case is a mirror whose exemption lapses while its fee is
   nonzero: the Relay rejects the zero-value call rather than being paid.
   Paying Relay fees would first require a separately audited DVN upgrade.
   See [deployment](docs/deployment.md) for the check that enforces the
   exemption.
6. Requires the submission to create or **strengthen** this DVN's live ULN vote
   (no-downgrade guard; a redundant submission reverts with `AlreadyVerified`
   atomically — the gas is still spent), then calls
   `ReceiveUln302.verify(packetHeader, payloadHash, provenConfirmations)` —
   the proof's proven value, not the config floor.

The DVN moves no value at any point and needs no payable `receive` or
`fallback`.

### Send side

`SendUln302` calls `getFee`/`assignJob` on every DVN in an OApp's send config
during `quote()`/`send()`. `assignJob` is restricted to allowlisted message
libraries (set at initialization, then `addMessageLibs`/`removeMessageLibs`);
`getFee` is permissionless. Both reject non-empty per-DVN options.
`assignJob` logs `JobAssigned(packetHeader, payloadHash, confirmations)` from what the
library passes, and that log is what the destination proves. It does so only
inside the Endpoint send it describes: the implementation holds the chain's
`EndpointV2` (an immutable set by its constructor), asks it for the send in
progress, and requires the caller to be the sending OApp's selected library
and the job's sender, destination, header version and source chain to
match. The Endpoint vouches for sender and destination; the library is
trusted only for nonce, receiver and payload hash. Fees a
library accrues are collected with `withdrawFee(lib, to, amount)`.

**[The fee model](docs/specs/FeeModel.md) is the reference** for the quote
itself: the two gas legs, the `minFeeWei` floor, the `fixedUsd` margin, every
condition that fails a quote closed, and what the worker is assumed to do.
How deep a proof has to be is a security question rather than a pricing one,
so it sits with the probe in
[the message lifecycle](docs/specs/MessageLifecycle.md).

What constrains changes here:

- **Pricing can be replaced but never cleared.** Both the initializer and
  `setFeeLib` reject a zero address, and the deploy script refuses a missing
  `feeLib` block, so every proxy always has a pricing hook. Only nonzero is
  enforced — a hook that cannot price fails at quote time — and a lib that
  *returns* zero is refused too (`ZeroFeeQuoted`), since a valid quote always
  carries `fixedUsd`.
- **Two fee-lib fields are deployment identity**, not configuration:
  `srcNativeDecimals` and `fdcHomeEid` have no setters, so correcting either
  means a new fee lib and a `setFeeLib`. Every other field keeps an owner
  setter validating identically to initialization.
- **`srcNativeDecimals` scales only the USD term.** Set it wrong and that
  term mis-scales by orders of magnitude while the gas legs stay correct —
  the PriceFeed's price ratio already converts destination cost into
  source-native wei.
- **Both the fee and the ratio are checked on each leg.** The OP-stack model
  prices the L1 leg from Ethereum's entry, so it can return a nonzero fee
  alongside a zero ratio when the destination's own entry was never pushed.
  The denominator is read from the same call rather than hardcoded to 1e20,
  since it is owner-settable on the feed.
- **The gas inputs have no default** and must be measured on the PriceFeed's
  convention — including the 21,000 transaction overhead, excluding calldata
  gas, which it prices from the paired size input.
  `testWorstCaseVerifyGasFitsTheConfiguredBudget` and
  `testWorstCaseProofFitsTheCallDataBudget` assert both budgets at the
  deepest supported Merkle proof - the one thing in a proof that varies -
  against `FaithfulRelay`, which does the production Merkle walk and
  exemption-aware fee read.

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

### Governance

One-step ownership (`OwnableUpgradeable`) with renunciation disabled: a
transfer is atomic, immediate, and unrecoverable if the target is wrong — a
deliberate trade, with the deploy pre-flight's owner checks as the only
guard. `DeployDvnStack` deploys with the deployer as owner and configures
the stack, then does two independent things last: it arms the timelock if
the config gives a nonzero duration, and transfers ownership only if the
config names someone other than the deployer. `keepDeployerAsOwner` skips
the transfer, not the arming. Because both come last, the duration is zero
while the run applies its configs, so those execute immediately.

`OwnableWithTimelock` (adapted from flare-smart-accounts) gates the
security-sensitive calls. **Which calls sit on which side, and why the two
asymmetries exist, is in the [trust model](docs/specs/TrustModel.md)** —
read the modifier on the function rather than any slogan, since the split
has deliberate exceptions in both directions.

What matters when changing the code:

- A timelocked call **queues** with a nonzero duration (`CallTimelocked`),
  is executed by anyone after its ETA (`executeTimelockedCall`), and can be
  cancelled by the owner; with duration zero it executes immediately.
  Lowering a nonzero duration itself traverses the current timelock.
- The queue is keyed by calldata hash alone — no proposer, no expiry, no
  config generation — so re-queuing identical calldata resets its ETA, and
  the entry survives an ownership transfer. The
  [runbook](docs/operations.md#timelock-hygiene) covers what that means
  operationally.
- `pause`/`unpause` are immediate and role-gated, and guard **four** entry
  points: `verifyPacket`, `assignJob`, `getFee` and the `needsVerification`
  probe. A paused instance therefore stops taking on obligations as well as
  verifying, and neither quotes nor advertises a route it cannot serve. For
  a price while paused, read the fee lib directly.
- Every proxy initializes with duration zero; production must set one
  explicitly. The deployed testnet and staging configs use one hour.

### Incident response

The [operator runbook](docs/operations.md) is the reference: which lever is
fastest, what each one does and does not undo, why pausing is a mesh-wide
action, and the queue hygiene that has to precede removing a source.

Two consequences matter when changing code rather than operating it:

- **Any revert from `getFee` or `assignJob` fails the OApp's whole
  `quote()`/`send()`.** `SendUlnBase` sums DVN fees in a bare loop with no
  `try`/`catch`, and being listed as an optional DVN does not help, since
  `optionalDVNThreshold` is consulted only at commit. So every new revert
  added to either entry point is a liveness decision for every OApp that
  lists this DVN.
- **A stored vote outlives the config that allowed it.** Votes live in
  LayerZero storage (`hashLookup[headerHash][payloadHash][dvn]`) and
  `commitVerification` consumes them without consulting this DVN again, so
  `removeSrcConfigs` stops only new votes and remove-then-re-add does not
  invalidate old ones.

### Trust model

**[The trust model](docs/specs/TrustModel.md) is the canonical treatment** —
the signing-policy voter set that authenticates roots, home versus mirror
mode and what each adds, the per-chain Relay upgrade owner as the strongest
role in the model, why a logged job stands for a real send only as far as
the allowlisted source send library is honest, and why this repo's own
upgradeability - on the source chain as well as the destination - is part of
the trust surface.

Two things follow for changes made here:

- **An OApp whose effective receive quorum can be satisfied by this DVN's
  vote alone makes us a single point of failure.** Any forged verification —
  a dishonest voter majority, a compromised mirror `Relay`, a compromised
  `setSrcConfigs`, or a malicious upgrade or allowlist entry on the
  destination or on the packet's source chain — then commits arbitrary
  inbound packets for it. State that consequence to integrators; do not prescribe
  their config.
- **The upgrade delay is not a veto.** It lives in the mutable
  implementation, so an upgrade that already passed the timelock could ship
  one without it. That grants no new power — an implementation able to do
  that could already forge verification — but the first malicious upgrade is
  the decisive event either way, not the delay.
- **The message-library allowlist is authenticity-critical.** A library on
  a source instance's allowlist can make it log a job with any nonce,
  receiver and payload hash for the sends it is selected for, and every
  destination votes for what it logs. `addMessageLibs` is a trust extension,
  not only a fee setting, which is why it is timelocked - and removing a
  library revokes none of the jobs it already logged.

### Duplicate handling

`verifyPacket` guards on this DVN's **live** `ReceiveUln302` vote
(`hashLookup[headerHash][payloadHash][dvn]`): a submission must create or
strengthen it, so a redundant or weaker one reverts atomically with
`AlreadyVerified` and an active vote can never be downgraded. A successful
`commitVerification` deletes the votes of the DVNs in the config it
resolved, which normally clears that guard and makes re-verification
possible again — but if an OApp reconfigures and commits without this DVN,
the old vote survives and an equal-or-weaker resubmission stays blocked.

The DVN keeps no separate verification record. `Verified` events, keyed by
`keccak256(abi.encode(headerHash, payloadHash))` and carrying the proven
confirmation count, are the historical trace — and whether a vote was
initial or replaced a live one is **not decidable from one event**, since a
commit may have cleared the prior vote in between.

The `needsVerification` probe and everything a worker must check around it
are in [the message lifecycle](docs/specs/MessageLifecycle.md).

## External Dependencies

Managed through Soldeer (`foundry.toml [dependencies]`); imports are
authoritative for the exact symbols used.

- `flare-periphery` — FDC and Relay interfaces
- `@layerzerolabs-lz-evm-messagelib-v2` — DVN/ULN interfaces, the PriceFeed
  interface, and ULN config types (integration tests compile the real
  `ReceiveUln302`, and deploy `SendUln302` from the package's compiled
  artifact, since its source needs `solidity-bytes-utils`)
- `@layerzerolabs-lz-evm-protocol-v2` — `ILayerZeroEndpointV2`, which
  `assignJob` reads on every job, `ISendLib`, `PacketV1Codec`, and the
  EndpointV2 machinery exercised by integration tests
- `@openzeppelin-contracts` / `@openzeppelin-contracts-upgradeable` —
  upgradeable ownership, ERC1967/UUPS proxies, `Math`, `EnumerableSet`
- `forge-std` — Foundry test utilities
