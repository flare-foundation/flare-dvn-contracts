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
initialization, and trust in its proxy admin, and UUPS upgrades add governance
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
Source additions, pause-role changes, timelock-duration changes, and upgrades
use the owner timelock, as do the send-side wiring, the destination and gas
pricing setters, and fee withdrawal; the removals that stop a route - and
`setPriceFeed`, whose zero is the fail-closed halt - are immediate owner
operations. The off-chain worker lives in another repository; the deployment
tooling is in this one (`deployment/`).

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

The `<network>` argument selects the `<NETWORK>_RPC_URL` to dial, but the
config actually deployed is chosen by the chain id behind that URL; the run
aborts when the two disagree, so an RPC URL pasted under the wrong key cannot
deploy another chain's stack and overwrite its address record.

Reads `deployment/chain-config/<network>.json` and runs `DeployDvnStack`: it
deploys the fee lib, applies `dstConfigs` to it, deploys the DVN with its
fee/message-library wiring, adds sources and pause roles, then arms the
timelock and hands ownership to governance in one step for the contracts
deployed — **each step only if the config asks for it**. A zero
`timelockDurationSeconds` leaves the timelock off; a zero `owner`, or one equal
to the deploying key, leaves the **deployer holding immediate control of every
proxy**. That is a legitimate testnet posture but must be declared, so a
pre-flight check rejects it unless the config sets **`"keepDeployerAsOwner":
true`** — which then warns instead, and itself rejects an `owner` naming anyone
else, since the handover would happen regardless and the flag would be a lie.
Only `local` declares it; `coston2`, `sepolia` and `base-sepolia` ship a bare
zero `owner`, so none of them deploys until it either names governance or
declares the flag. **No network is exempt from the config gates** — `local`
passes them by being a complete config, not by being special. Its one true
exemption is the canonical-signer check: nothing derived from a development key
is ever published, so local runs take any signer. It also rejects a Relay
predating the `feeExemptAddress` getter, which every `verifyPacket` reads:
without the check that stack deploys clean and then cannot verify anything
while it keeps selling jobs. The pre-flight also warns on
a zero timelock or empty pause-role sets, all before anything is deployed. A
rerun after an interrupted broadcast deploys a fresh fee lib and abandons the
earlier attempt's, so recovery carries no adoption machinery at all; only the
DVN's address is single-use. Rerun only after a confirmed pre-DVN failure:
resolve every submitted receipt first and check the predicted DVN address is
still codeless, since an in-flight DVN transaction could consume the salt while
the retry broadcasts. The abandoned fee lib is unreferenced but real - a live,
upgradeable, deployer-owned proxy that the failed run never recorded - so
inventory it from the broadcast receipts, and optionally disable it with
`setPriceFeed(0)` once its status is conclusive. Before anything is recorded,
`verify-deployment.ts` reads the chain back and compares what actually landed:
the pinned keyless-deployer and `Create3Factory` runtime hashes, proxy code and
ERC-1967 implementation slots, governance and timelock state, the DVN wiring
and message libs, and the complete enumerable source/destination configuration
against the chain config. A mismatch aborts and the recorder never runs — the
broadcast is final either way; only the curated record is gated. Reads default
to the latest block (`--slow` already waited out confirmations);
`VERIFY_BLOCK_TAG=finalized` buys reorg-proof reads at the cost of the chain's
finality delay. `pnpm verify_dvn <network>` re-runs it standalone. Deployed
addresses are then recorded in `deployment/deploys/<network>.json`, proxies and
their implementations separately — the latter under `<Contract>Implementation`,
for source verification and upgrade baselines. The wrapper loads `.env` when
present; `<NETWORK>_RPC_URL` (dashes as underscores) and `DEPLOYER_PRIVATE_KEY`
may also come from the environment. The initial owner of every proxy is the
account forge signs with. Arguments after `<network>` pass through to `forge
script`, so `pnpm deploy_dvn coston2 --account <name> --sender <address>` (or
`--ledger`) signs from a keystore or hardware wallet: `DEPLOYER_PRIVATE_KEY` is
then neither required nor used, and the address record is still written because
the wrapper is not bypassed. The one refused pass-through is `--resume`: it
replays the broadcast queue without re-simulating `run()`, skipping the
script's checks and producing nothing for the recorder - re-run instead, under
the receipt condition above. Broadcasts are serialized (`--slow`): each
transaction is sent only after its predecessor confirmed and succeeded, so an
on-chain revert stops the run there instead of letting later transactions land
against missing state. A receive-only chain still gets a fee lib with no
destination configs, so its outbound quotes fail closed instead of quoting
zero; allowlisting a send library while pricing nothing is rejected, since the
two settings contradict each other.

**The DVN sits at its deterministic address, always; no other application
contract does** (the `Create3Factory` and the keyless CREATE2 deployer are
deterministic infrastructure).
It goes through flare-smart-contracts-v2's `Create3Factory`, at an
address fixed by a salt and the deploying account alone - so every chain
agrees (`local` aside: it takes any
signer, so its addresses are its own throwaways), even though `relay`,
`receiveUln302` and `localEid` differ. The DVN's address is the one that
matters: OApps configure it and `ReceiveUln302` keys votes by it. The fee
lib and the implementations are ordinary nonce deployments - nothing
external references their addresses (the DVN stores and calls its configured
fee lib; the public getter is how others discover it), and a single-use
fee-lib address would force a rerun after an
interrupted broadcast into adopting leftovers instead of deploying fresh. A
run that dies before the DVN lands therefore just reruns, under the
confirmed-failure condition above; one that dies
after it cannot, since the DVN's salt is consumed - recover by hand instead:
every remaining step is an ordinary owner call, and the deployer still holds
ownership because the handover comes last. The salts are constants in the
deploy script rather than config values, because their correctness *is*
being identical everywhere, and per-chain files are the one place that
cannot be enforced.

Three properties are worth understanding:

- **The deploying account is part of the address.** Salts are namespaced by
  `msg.sender`, because the salt is public in the deployment calldata: once one
  chain is deployed anyone can read it and claim the same address on a chain
  not yet reached. Namespacing makes that harmless, and makes it safe to
  publish an address in advance - but that account must sign every chain's
  deployment. **There are two meshes** - Flare with the mainnets, Coston2
  with the testnets - each at its own address, separated by its own
  deploying account: the factory namespaces the one production salt by
  `msg.sender`, so two accounts reach two addresses without a second salt to
  keep in sync. Which mesh a run belongs to follows from its chain id
  (`_isMainnetChain`, a list that must grow with `_network`'s); an unlisted
  chain reads as testnet, which fails closed because its signer and address
  then satisfy neither testnet constant. The script enforces the rest:
  `MAINNET_CANONICAL_DEPLOYER` / `TESTNET_CANONICAL_DEPLOYER` pin the account
  (zero, blocking every non-local run on that mesh, until it is chosen), and
  any other signer is refused. Pinning the DVN address -
  `MAINNET_EXPECTED_DVN_PROXY` / `TESTNET_EXPECTED_DVN_PROXY` - is the whole
  production activation for its mesh: which salt is live follows from that
  mesh's pin, zero rehearsing at the `.rehearsal` address and set deploying
  production, so there is no separate salt swap to forget. The pin must equal
  what that mesh's canonical account and the production salt predict - never
  the live one - so a pin computed from anything else aborts before anything
  deploys. The
  frozen deployer is then asked the same question on-chain, and the deploy's
  returned address is held against the pin, so a drift between the compiled
  derivation and the frozen runtime cannot land anywhere the pin does not
  say. Claim the address on every planned chain early rather than leaving
  the key on the critical path.
- **The address does not commit to the code**, unlike CREATE2. Verifying "the
  DVN is at 0xABC everywhere" still means checking code hashes per chain.
- **The chain of custody is three links**: the keyless CREATE2 deployer, at
  one address on every chain because it came from a pre-signed transaction,
  deploys the `Create3Factory` under a fixed salt, which in turn deploys the
  DVN proxy. Both fixed-address links are trusted by pinned code hash, never
  by address alone. The factory's hash is checked on every run, found or
  freshly deployed; the keyless deployer is consulted - and hash-checked -
  only on a chain where the factory is not yet present. There, counterfeit
  code at either address - a wrong RPC, a non-canonical fork - aborts the
  run, as does a missing keyless deployer; the remedy is to push its
  pre-signed transaction, not to deploy non-uniformly. The deployer
  answering wrongly mid-call - a revert, or anything but a 20-byte address
  back - also aborts. The factory's contract lives in
  flare-smart-contracts-v2, not here; its creation code is frozen in
  `Create3FactoryCode.sol`, a **staging freeze** from sc-v2 commit
  `a9852202` (a recompile must never move the address silently). When sc-v2
  freezes its canonical build and salt, re-freeze from that build and adopt
  its salt and address; every address minted from the staging freeze is
  disposable by definition.

Redeploying a stack on a chain that already has one needs a new salt, which
means bumping the version in the script deliberately. At that point that
chain's address no longer matches the others, so record it as an exception in
`deployment/deploys/`.

**`local` means Anvil forked from Coston2**, not bare Anvil. `local.json`
carries Coston2's real Relay, ReceiveUln302 and PriceFeed, so those addresses
only have code under `anvil --fork-url $COSTON2_RPC_URL`. Against a bare Anvil
the `signingPolicySetter` check fails, and it is the only end-to-end rehearsal
of the wrapper and the TypeScript address recorder, neither of which `forge
test` covers. A pure-mock local run would need a setup script deploying mocks
plus its own manifest; nothing needs that today.

A chain can only be a **source** if FDC can attest it and an `fdcSourceId`
exists for it; the tracked configs use `testETH` (Sepolia) and `testFLR`
(Coston2). `base-sepolia` therefore ships `"sendLibs": []` and is receive-only:
no source id for it exists, so no DVN could verify a packet that left it.
Should FDC gain a source for it, re-enabling the send side takes **both**
halves — restore its `sendLibs` entry *and* add `srcEid: 40245` sources
carrying the new `fdcSourceId` to every chain meant to receive from it.
Allowlisting a send library on its own would sell jobs for a route nothing can
verify.

Config gates fail a malformed manifest loudly rather than deploying a stack
wired to the wrong values: a duplicate-`dstEid` `dstConfigs` reverts, and a
destination's `fixedUsd` must be nonzero. Empty `dstConfigs` and a source-less
DVN are both allowed but warned — the first leaves outbound quotes failing
closed (valid for a receive-only chain), the second leaves inbound verification
off (valid for a send-only chain, or one adding sources later via
`addSourceConfig`).

Pre-deploy rule: **confirm `fdcHomeEid` against the chain it names.** The
script checks the local half — `Relay.signingPolicySetter()` is zero on a
mirror and set on the chain whose voter set signs the roots — so it rejects a
config claiming to be home on a mirror, or naming another chain while standing
on the home. It cannot check that a *remote* value is right: on a mirror chain
any endpoint id but the local one passes. A wrong one charges the genuinely
exempt destination for a relay that never happens, and silently exempts
whichever chain was named if anyone later prices it. So read the claimed home
chain directly first:

```bash
cast call <Relay> "signingPolicySetter()(address)" --rpc-url <RPC>  # non-zero
cast call <EndpointV2> "eid()(uint32)" --rpc-url <RPC>             # fdcHomeEid
```

For the tracked configs that chain is Coston2: its Relay returns
`0xA90Db6D10F856799b10ef2A77EBCbF460aC71e52`, and both testnet mirrors return
zero (checked 2026-07-30). One value per mesh, not per chain — every fee lib in
a Coston2-FDC mesh carries `40294`, including those on Sepolia and Base Sepolia
whose own endpoint ids differ.

Operational rule: a source config's `requiredConfirmations` is a security
floor. Before buying each proof, the worker must resolve the receiver's
**current effective** receive library and ULN config (OApps can change them at
any time), ensure the route uses the supported `ReceiveUln302`, and request at
least the greater of the source floor and the OApp's current `confirmations` —
gating on `needsVerification` against that value. The deploy-time warning
checks only the chain's default ULN config; onboarding checks do not replace
this job-time read. Requirements above 65,535 cannot be proven (FDC's field is
`uint16`). Both entry points reject them (`ConfirmationsExceedFdcMax`): the
send side for the sender's own demand, and `needsVerification` for the
receiver's — the two configs are independent and live on different chains, so
neither check covers the other.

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

1. Reads the Relay's fee exemption for this DVN and, when non-exempt, its
   configured FDC fee; `effectiveRelayFee` returns zero for an exempt DVN and
   `protocolFeeInWei` otherwise. `verifyPacket` requires `msg.value` to cover
   that effective fee and forwards exactly it to `relay.verify`. This verifier
   version requires the updated Relay's `feeExemptAddress` getter; it does not
   support a legacy Relay without that getter.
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
6. Loads the `SourceConfig` for the header's source EID (must be configured)
   and checks the attestation source id, that the requested confirmations meet
   the config's floor (stronger proofs are accepted), and the `PacketSent`
   emitter.
7. Requires the submission to create or **strengthen** this DVN's live ULN vote
   (no-downgrade guard; a redundant submission reverts with `AlreadyVerified`
   atomically, rolling the Relay fee back with it — the gas is still spent),
   then calls `ReceiveUln302.verify(packetHeader, payloadHash,
   provenConfirmations)` — the proof's proven value, not the config floor.
8. Refunds any `msg.value` above the effective Relay fee to the original caller
   as the final external action. A failed refund reverts the Relay payment and
   ULN vote atomically. Because the DVN forwards the exact fee, it needs no
   payable `receive` or `fallback` for Relay refunds.

### Send side

`SendUln302` calls `getFee`/`assignJob` on every DVN in an OApp's send config
during `quote()`/`send()`. `assignJob` is restricted to allowlisted message
libraries (set at initialization; `addMessageLibs`/`removeMessageLibs`
afterwards). Pricing is delegated to a fee lib, set at initialization and
replaceable via `setFeeLib` but never clearable: a zero would quote every job
at zero, so both the initializer and the setter reject it, and the deploy
script refuses a missing `feeLib` on every network. A configured lib that
*returns* zero is refused too (`ZeroFeeQuoted`), since a valid quote always
carries `fixedUsd`. Fees a message library accrues to this DVN are collected
with `withdrawFee(lib, to, amount)` (owner-only).

`FdcDVNFeeLib` is initialized with its global pricing fields
(`IIFdcDVNFeeLib.FeeLibConfig`: source decimals, PriceFeed, the gas inputs for
both priced transactions, and `fdcHomeEid`); destinations are configured
separately (`setDstConfig`). Every field except the decimals and `fdcHomeEid`
keeps an owner setter validating identically to initialization — those two are
deployment identity, so correcting either means a new fee lib and a
`setFeeLib`. It quotes `fee = verifyFee + rootRelayFee + fixedUsd *
10^srcNativeDecimals * ratioDenominator / (1e18 * srcNativeUsd)` in
source-native wei, rounding its division up (the PriceFeed's internal math
floors); `IFdcDVNFeeLib` documents each field.

The gas inputs are **global, not per destination** — the same `verifyPacket`
and root relay run wherever the packet lands, so only the destination's own gas
price and calldata rate differ. `DstConfig` therefore holds `fixedUsd` alone,
which must be nonzero: it is the only margin over modelled gas cost, and its
presence is what marks a destination configured at all.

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
  lives in Governance. `setPriceFeed` is immediate on purpose — its zero
  argument is the fail-closed incident lever — while the destination and gas
  setters traverse the timelock, since a mistyped value mis-prices a route
  with every gate still passing. The deploy script aligns owner and timelock
  for the fee lib it deploys.
- **Every input is pushed by LayerZero's price updater** — destination gas
  price, calldata rate, cross-chain price ratio, and the source native USD
  price. Nothing is read live from chain state, no FTSO feed is read, and no
  price store is deployed; `setPrice` and `setNativeTokenPriceUSD` emit no
  event, so staleness is detectable **only off-chain** — monitor the updater
  per destination and compare quotes against verification receipts. An updater
  compromise therefore moves our fee directly. Fail closed with
  `setPriceFeed(0)`, which is the only global halt — `setFeeLib` cannot be
  cleared. A chain that is never an FDC source simply has no dst configs, so
  its outbound quotes revert.
- The gas inputs have no default: `verifyGasUnits`/`verifyCallDataSize` and
  `rootRelayGasUnits`/`rootRelayCallDataSize` must all be measured. The tracked
  configs currently carry **placeholders** inherited from earlier
  per-destination values. `testVerifyPacketGasFitsTheConfiguredBudget` pins the
  verify leg under the configured 450,000 and logs what it actually costs —
  roughly half that, against a mock Relay — so retune it against a real
  destination during the testnet rollout. The root-relay pair has never been
  measured at all.
- **Packet-size ceiling (worker-enforced)**: verification cost — FDC proof,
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

The split is by direction, not by contract: **anything that expands capability,
extends trust or can mis-price a route waits; anything that withdraws one is
immediate.** That is what makes the delays affordable — every incident lever is
on the immediate side, so governance can always stop a route at once, it just
cannot adjust one at once.

- `onlyOwnerWithTimelock`: `addSourceConfig` (adding a source can weaken
  verification), `addMessageLibs` (an allowed library assigns jobs and is a
  `withdrawFee` target), `setFeeLib` (replaces pricing wholesale),
  `setDstConfig`, `setVerifyGas` and `setRootRelayGas` (a mistyped value
  mis-prices or bricks a route while every gate still passes), pause-role
  management, `withdrawFee` (value extraction), `setTimelockDuration` (max 7
  days), and `upgradeToAndCall` on both contracts. With a nonzero duration the
  owner's call only queues (`CallTimelocked`), anyone executes it after its ETA
  (`executeTimelockedCall`), and the owner can cancel; with duration zero it
  executes immediately. Lowering a nonzero duration itself traverses the
  current timelock.
- Immediate `onlyOwner`: `removeSourceConfig`, `removeMessageLibs` and
  `removeDstConfig` (the incident levers), `setPriceFeed` — whose zero argument
  is the documented quote-wide halt — `cancelTimelockedCall`, and
  `transferOwnership` — one step and immediate, so the pre-flight's owner
  checks are the only guard against a wrong address.

Deploy is unaffected: the duration starts at zero and is armed last, so a run
that applies destination configs still executes them immediately.
- `pause`/`unpause` are immediate and role-gated; only `verifyPacket` is
  pause-guarded (it blocks before the Relay fee is spent; stop the send side
  granularly via `removeMessageLibs`). Production must provision nonzero pauser
  and unpauser sets — the tracked testnet configs are empty, which leaves no
  fast pause valve. A compromised pauser controls receive-side liveness and a
  compromised unpauser can defeat an emergency pause; **both remedies are
  equally timelocked**, so the duration chosen for `setTimelockDuration` (max 7
  days) is also the worst-case window for either. The timelock on removal is
  deliberate: it is what keeps the pause valve alive when the owner key itself
  is compromised.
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

`pause()` (any pauser) is the fastest halt: it stops new `verifyPacket` calls
before any Relay fee is spent and without waiting for the timelock. It neither
revokes votes already written to `ReceiveUln302` nor stops the send side.

`removeSourceConfig` likewise stops only **new** votes. Votes live in LayerZero
storage (`hashLookup[headerHash][payloadHash][dvn]`), and `commitVerification`
consumes them without consulting this DVN again. So: a stored vote remains
committable after removal; a public removal can be front-run by one last
`verifyPacket` (coordinate privately/atomically where possible); and old votes
are not bound to a config generation — remove + re-add does not invalidate
them. A complete response therefore also rotates the affected OApps' current
receive-ULN/DVN configuration, coordinated with the OApp owners. Use `nilify`
for packets already committed to the Endpoint but not yet executed;
nilification does not neutralize an unconsumed stored vote (a later successful
commit can overwrite the NIL hash), so pair it with the rotation above.

**Cancel queued timelocked calls before removing a source.** Queued calls are
keyed only by calldata hash, with no expiry, proposer, or config generation.
Removing a source does not cancel a queued `addSourceConfig`; anyone can
execute it once its ETA passes, with no fresh approval or delay (execution
emits `TimelockedCallExecuted`). Enumerate outstanding queues from
`CallTimelocked` events, cancel every entry relevant to the affected EID, and
only then remove. A failed execution attempt restores the deleted queue entry,
so a stale entry stays live until explicitly cancelled. The same hygiene
applies outside incidents: cancel all outstanding queued calls before a new
owner accepts ownership; cancel superseded `setTimelockDuration` queues as soon
as a replacement is queued; and keep an authoritative off-chain index of
outstanding queues reconstructed from `CallTimelocked`,
`TimelockedCallCanceled`, and `TimelockedCallExecuted` events.

**Fee-lib pricing incidents.** If LayerZero's PriceFeed goes stale, hostile, or
misconfigured for a destination (detectable only off-chain), fail closed with
`setPriceFeed(0)`: all quotes revert, the send side halts, verification is
unaffected.

Understand the blast radius before pulling that lever, because it is total.
`SendUlnBase` sums DVN fees in a bare loop with no `try`/`catch`, so **any**
revert from `getFee`/`assignJob` fails the OApp's whole `quote()`/`send()`.
Listing this DVN as *optional* provides no insulation: `optionalDVNThreshold`
is consulted only at commit time, never at pricing time, so a 1-of-3-optional
OApp that could tolerate this DVN being down still cannot send at all. The same
applies to `UnknownDestination`, `PriceFeedNotSet`,
`ConfirmationsExceedFdcMax`, `UnsupportedOptions` and `InvalidSrcUsdPrice`.
Affected OApps can only escape by changing their on-chain send config.

Clearing the DVN's fee lib is not available as a response: `setFeeLib(0)`
reverts, because an unset fee lib would quote every job at zero. There is no
graceful mitigation short of `setPriceFeed(0)`, which halts every quote on the
chain, and no on-chain signal to trigger it: the PriceFeed carries no
timestamp, so detection has to come from off-chain monitoring of LayerZero's
price updater.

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
voter set — but only *conditional on the mirror running the real `Relay` code*.
Three additions therefore apply to a mirror: **liveness** (roots and
signing-policy updates must keep being relayed), **initialization** (a wrong
genesis signing policy is never self-correcting, since each new policy is
authenticated against the active one), and **whoever can replace its code**.
The Sepolia and Base Sepolia mirrors are direct deployments today, not proxies,
so that third one is a property of any future redeployment rather than a live
admin: check it per chain before onboarding, because behind a proxy the admin
can replace `verify` wholesale.

An OApp that lists only this DVN makes it a single point of failure:
`commitVerification` needs no second attestation, so any forged verification —
a dishonest voter majority, a compromised mirror `Relay`, a compromised
`addSourceConfig`, or a malicious upgrade — commits arbitrary inbound packets
for that OApp. Recommend OApps pair this DVN with at least one independent DVN
in `requiredDVNs`.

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
could be pinned per source in `SourceConfig` and checked in `verifyPacket` (a
few lines; appending to a mapping-value struct is layout-safe, so there is no
deploy deadline). The costs are that a stale pin after a LayerZero library
migration takes that route down for the length of the `addSourceConfig`
timelock, and that OApps using a non-default send library would stop verifying.
This is also not a deviation from the ecosystem: LayerZero's own reference DVN
does no on-chain source verification at all — its `execute()` checks a signer
quorum over arbitrary calldata and never parses a packet — so no DVN enforces
this on-chain; we could only because the attested log is parsed in the
contract. **Reopen if** this DVN is ever presented as independent of LayerZero
infrastructure, because the pin is what would make that claim literally true.

**Upgradeability is part of the trust model.** The verifier is a UUPS proxy, so
verification authenticity trusts Flare's signing-policy voter set (+
relayer/mirror) **and** governance's ability to replace the verifier logic —
bounded to a governance-only, publicly-visible upgrade that is delayed whenever
a nonzero timelock duration is configured. This is a deliberate trade of
"authenticity depends only on Flare consensus" for a stable, upgradeable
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
   atomically — Relay fee included — so an active vote can never be downgraded.
2. A successful `commitVerification` deletes votes for the DVNs in the
   effective receive-ULN config used for that commit. Normally that includes
   this DVN, clearing its live-vote guard so re-verification becomes possible
   when the Endpoint lifecycle permits it (e.g. the `nilify` recovery flow). If
   an OApp reconfigures and commits without this DVN, the old vote survives and
   an equal-or-weaker resubmission stays blocked.
3. The DVN keeps no separate verification record; `Verified` events (keyed by
   `keccak256(abi.encode(headerHash, payloadHash))`) are the historical trace.
4. `needsVerification(headerHash, payloadHash, minConfirmations)` (a free
   `eth_call`) reads only the live vote. It does not check pause state, source
   configuration, proof/header validity, or Endpoint lifecycle — an
   already-committed, not-yet-nilified packet also reads `true`. Before buying
   a proof the worker must additionally confirm that verification is not
   paused, the source is still configured, and the packet is still verifiable
   in the Endpoint lifecycle.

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
