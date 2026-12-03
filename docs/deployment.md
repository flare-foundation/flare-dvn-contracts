# Deployment guide

How a stack is deployed to one chain, what the run refuses to do, and how
to recover when it stops partway. For what gets deployed and why, see
[the architecture](./specs/Architecture.md).

```bash
pnpm deploy_dvn <network>     # coston2 | sepolia | arbitrum-sepolia | flare | ethereum | local
pnpm deploy_dvn <chain>-staging   # that chain's staging stack
```

Arguments after `<network>` pass through to `forge script`, so a keystore
or hardware wallet works without leaving the wrapper:

```bash
pnpm deploy_dvn coston2 --account <name> --sender <address>
pnpm deploy_dvn coston2 --ledger --sender <address>
pnpm deploy_dvn coston2 --gcp --sender <address>
```

With a signer flag supplied, `DEPLOYER_PRIVATE_KEY` is neither required
nor used — and the address record is still written, because the wrapper
is not bypassed. The wrapper sources a repository-root `.env` if one
exists, before it looks for a signer flag, so `<CHAIN>_RPC_URL`
(dashes as underscores) and `DEPLOYER_PRIVATE_KEY` may come from there or
from the caller's own environment. What the signer flag changes is whether
`DEPLOYER_PRIVATE_KEY` is *required* and passed on to `forge` — not
whether it is read. Whatever signs, that account is the initial owner of
every proxy.

Two of those variables are signers in their own right. Forge binds
`ETH_KEYSTORE_ACCOUNT` to `--account` and `ETH_KEYSTORE` to `--keystore`, and
resolves a keystore ahead of `--gcp`, `--ledger` and every other signer — so a
leftover value outranks the flag on the command line, and says so only by
prompting for the password of an account nobody named. **Naming a non-keystore
signer while either variable is set is refused**, before `forge` runs.

A keystore *flag* beats **its own** variable — same field, so the flag simply
wins. But `--account` and `--keystore` are mutually exclusive in forge, so
naming one while the *other* variable is set is rejected by forge itself,
citing a flag you never typed. That combination is refused here too, where the
message can still say which variable caused it.

None of this can be worked around in the wrapper: `forge` loads `.env` itself,
after the wrapper has run, so anything unset here comes straight back. Remove
the variable from `.env` and re-run. `deployment/scripts/signer-preflight.sh`
holds the classification — every spelling forge accepts, and short clusters
parsed as forge parses them, so `-lv` is treated exactly like `--ledger` —
and `check-wrapper-flags.sh` exercises it directly.

The mock OFT used for end-to-end runs has its own wrapper, `pnpm deploy_myoft
<network> <owner>`, which shares this signer handling and the address recorder
but none of the DVN's checks — it deploys nothing the DVN depends on. The owner
argument is required because that account, and only it, can later call
`setPeer` on the token and `setConfig` for it on the endpoint. It takes the
same network names as `deploy_dvn`, so `<chain>-staging` records the token
beside that chain's staging stack.

Its `mint` is open to anyone, so a tester funds themselves rather than
waiting on whoever holds the owner's key. The constructor's supply goes to
the owner only as a starting balance. The per-call cap is not about who may
mint: minting the remaining headroom in one call would make every later
`_mint` revert, and an arriving packet is credited by minting, so the chain
could never receive again.

Both this and the explorer submission have tests outside Solidity, which
`forge test` cannot reach — `test/tooling/verify-contracts.test.ts` runs the
real submission script against a `forge` stub that records the arguments and
environment of every call. `pnpm test:tooling` runs them, as CI does.

`pnpm wire_myoft <network> <remote-network>` points one chain's token at
another's. Besides the peer, the libraries and the ULN config, it caps the
token's message size at 3,983 bytes, so a larger send reverts at the source.
The DVN doesn't need the cap: its proof carries neither the message nor the
options.

## What one run does

Reads `deployment/chain-config/<network>.json`, then deploys the fee lib
and the DVN with its fee-library and message-library wiring. Those two are
unconditional — a config without a `feeLib` block does not skip the fee
lib, it aborts the run. The rest happen **only if the config asks for
them**: applying `dstConfigs`, adding source configs and pause roles, then
arming the timelock and handing ownership to governance as the final phase
— several transactions, per contract, not one act.

A `<network>` is a chain, which deploys that chain's production stack, or
`<chain>-staging`, which deploys its staging stack. The whole name picks
the config and the address record; the chain picks which `<CHAIN>_RPC_URL`
to dial, so both stacks share one. The run aborts when the chain behind
that URL is not the one named, so an RPC URL pasted under the wrong key
cannot deploy another chain's stack over its address record.

## The chain config

One JSON file per network in `deployment/chain-config/`. Every key below is
required unless marked optional; an absent required key aborts the run at
parse time rather than defaulting.

| Key | Meaning |
|---|---|
| `relay` | the `Relay` this chain's DVN verifies against — canonical in home mode, a mirror otherwise |
| `receiveUln302` | LayerZero receive library this DVN votes through; the run and the verifier require it to report itself a receive library, which a registered send library does not |
| `endpointV2` | this chain's LayerZero `EndpointV2`, fixed in the DVN implementation's code. Take it from LayerZero's published deployments: the run requires it to equal the script's own per-chain pin (local is unpinned), and to have code, report `localEid`, have `receiveUln302` registered and answer `getSendContext` |
| `localEid` | this chain's LayerZero endpoint id |
| `owner` | governance; zero requires `keepDeployerAsOwner` |
| `timelockDurationSeconds` | 0 disables the delay (warns); capped at 7 days |
| `keepDeployerAsOwner` | optional bool; declares that the deploying key *is* governance |
| `pausers`, `unpausers` | optional address arrays; absent or empty both warn |
| `sendLibs` | optional; send libraries allowed to call `assignJob`. Absent or `[]` means receive-only |
| `srcConfigs[]` | optional; each entry needs `srcEid`, `fdcSourceId` (bytes32), `srcDvn` (this DVN's proxy on that source chain), `requiredConfirmations` (1-65,535) |
| `feeLib` | **required in practice** — the block may be omitted, but the run then aborts at `feeLib missing` when the DVN is deployed. Receive-only means a fee lib with empty `dstConfigs`, not an absent block |
| `feeLib.priceFeed` | LayerZero PriceFeed on this chain; onboard it per the runbook before pricing anything through it |
| `feeLib.srcNativeDecimals` | this chain's native decimals, 1–36 |
| `feeLib.verifyGasUnits`, `verifyCallDataSize` | destination verify leg, worst-case sized |
| `feeLib.rootRelayGasUnits`, `rootRelayCallDataSize` | root-relay leg |
| `feeLib.fdcHomeEid` | the one destination charged no root relay |
| `dstConfigs[]` | optional; `dstEid`, `fixedUsd` (1e18 scale, nonzero), `minFeeWei` (required, may be `"0"`) |

Large integers are JSON strings (`"300000000000000000"`); small ones are
numbers. An empty `dstConfigs` is legitimate — a receive-only chain — and
warns rather than aborting.

**A chain can only be a source if FDC can attest it** and an `fdcSourceId`
exists for it; the tracked configs use `testETH` (Sepolia), `testFLR`
(Coston2) and `testARB` (Arbitrum Sepolia), and `ETH` (Ethereum) and `FLR`
(Flare) on mainnet. A chain FDC cannot attest ships
`"sendLibs": []` and is receive-only: no DVN could verify a packet that left
it. Every tracked chain is a source today, but that is the shape a new chain
arrives in until FDC covers it. Enabling its send side takes three pieces:
a `sendLibs` entry and a `dstConfigs` entry per destination on the new
chain, and a `srcEid` source carrying its `fdcSourceId` on every chain
meant to receive from it. Allowlisting a send library without that last
piece would sell jobs for a route nothing can verify; leaving out
`dstConfigs` fails safe, since the quote reverts `UnknownDst`.

## Current readiness

`coston2`, `sepolia`, `arbitrum-sepolia`, `flare-staging` and
`ethereum-staging` are deployed and still run the first implementation,
which proves `PacketSent`. Their configs describe this build, which reaches
them through the migration in [operations](./operations.md):

- `flare-staging` and `ethereum-staging` are the mainnet mesh's staging
  stacks, at `0x6C15C9444fAcBEC835A55131bC68373d88a37e61` on both chains,
  which no production OApp should configure. Each chain's staging Safe owns
  both proxies behind a one-hour timelock and also holds the pause roles.
  `ethereum-staging` verifies against a mirror of Flare's Relay, which
  fee-exempts that address and the mesh's future production one.
- The three testnets send to and receive from one another. Sending *from*
  `arbitrum-sepolia` also needs FDC to attest `testARB` transactions, a
  pair FDC's fee registry accepts. `arbitrum-sepolia` names the same 3-of-9
  Safe as `sepolia`, which exists on Arbitrum Sepolia at the same address
  with the same owners.
- Both meshes have their canonical account. The mainnet mesh's
  `MAINNET_EXPECTED_DVN_PROXY` is still zero, so a production run there
  aborts.
- The testnet mesh is **activated** — `TESTNET_EXPECTED_DVN_PROXY` holds
  the address its canonical account reaches with the production salt — so
  its production runs land there or abort. The three testnets' records in
  `deployment/deploys/` are those runs, with the DVN at
  `0xd4841C8D77CC7565a0A362fCE32fdD3142d2B583` on all three.
- All three testnet configs name a governance multisig as `owner` and none
  declares `keepDeployerAsOwner`, so the run arms a one-hour timelock and
  then hands every proxy over as its last step. The duration is set while
  the deployer still owns the proxy and the delay is still zero, so it
  applies at once; every owner call after the transfer waits. The pauser and
  unpauser sets are empty, so there is no fast pause valve — the run warns
  about that.
- `local` describes no deployment: it expects an Anvil instance **forked
  from Coston2** — a bare Anvil has none of the external contracts the
  config names, since `local.json` carries Coston2's real Relay,
  ReceiveUln302 and PriceFeed. It earns its
  keep as the only end-to-end rehearsal of the wrapper and the TypeScript
  address recorder, neither of which `forge test` covers; it is not a full
  production rehearsal, being exempt from the canonical-signer check and
  always deploying at the staging salt, held to no pin.

## What the run refuses and warns on

These are staged rather than all pre-flight: the destination checks need
the fee lib, and the source and pause-role checks need the DVN. That
staging costs nothing on chain. `forge script` simulates the whole run and
only then broadcasts the transactions it collected, so a deterministic
config failure — wherever it sits — aborts during simulation and nothing is
sent. Failing early is cheaper and unambiguous, not the difference between
a clean abort and a half-deployed stack. Partial state comes from an
interrupted or reverting *broadcast*, which is a different problem covered
below.

Several of these read existing chain state. The mirror exemption is the one
that must have been **provisioned for the predicted DVN address**
beforehand. It runs after CREATE3 resolution, which on a chain without the
factory would place it first — but that placement is a collected
transaction like any other, so a simulation that then fails broadcasts
neither it nor anything else:

- **A signer other than the mesh's canonical account.** The DVN address
  derives from that account, so any other key would deploy a parallel
  stack at an address no other chain in the mesh agrees with. Local runs
  are exempt: nothing derived from a development key is ever published.
- **A governance configuration that could never hand over.** A zero
  `owner`, or one equal to the deploying key, leaves the deployer as owner
  of every proxy — still behind the timelock, which arms on its own
  condition. That is a legitimate testnet posture
  but must be *declared* with `"keepDeployerAsOwner": true`, which then
  warns instead — and itself rejects an `owner` naming anyone else, since
  the handover would happen regardless and the flag would be a lie.
- **A mirror Relay that has not fee-exempted this DVN.** `verifyPacket`
  sends no value, and payment safety needs no fee reads: home mode cannot
  hold a fee in either Relay generation, the delegated call forwards zero,
  and the updated Relay's code enforces its immediate predecessor link
  (home-only; none on mirrors). The chain beyond that link is reviewed
  deployment history, validated once at Relay migration review — a getter
  could not prove any of it anyway. The one mutable
  deployment state is the mirror exemption, so the pre-flight requires it
  for the DVN's **predicted** address (it applies before both native- and
  token-fee handling); a mirror predating `feeExemptAddress` cannot prove
  it and is rejected. `verify-deployment.ts` repeats the check against the
  address that actually landed, before the deployment is recorded.
- **An `fdcHomeEid` contradicting the local Relay's role**, checked
  against `signingPolicySetter`: set on the chain whose voter set signs
  roots, zero on a mirror. Only the *local* half is checkable — on a mirror
  any endpoint id but its own passes — so confirm the remote value by hand
  before deploying, against the chain it names:

  ```bash
  cast call <Relay> "signingPolicySetter()(address)" --rpc-url <RPC>  # non-zero
  cast call <EndpointV2> "eid()(uint32)" --rpc-url <RPC>              # fdcHomeEid
  ```

  A wrong value charges the genuinely exempt destination for a relay that
  never happens, and silently exempts whichever chain was named if anyone
  later prices it. For the tracked configs that chain is Coston2, whose
  Relay returns `0xA90Db6D10F856799b10ef2A77EBCbF460aC71e52` while the
  Sepolia and Arbitrum Sepolia mirrors return zero (checked 2026-09-29). It
  is one value per mesh, not per chain: every fee lib in a Coston2-FDC mesh
  carries `40294`, including those on Sepolia and Arbitrum Sepolia whose
  own endpoint ids differ.
- **A counterfeit CREATE3 factory**, checked by pinned runtime code hash
  rather than by address alone. The keyless CREATE2 deployer is hash-checked
  only when the factory is absent and has to be placed; on a chain that
  already has the factory, the post-broadcast verifier is what re-checks
  the keyless address.
- **A repeated `srcEid` in `srcConfigs` or `dstEid` in `dstConfigs`.** Both
  setters upsert, so a duplicate would silently leave the last entry in
  force rather than failing.
- **Contradictory config**, such as allowlisting a send library while
  pricing no destinations.

Beyond those, it *warns* rather than aborts. One warning is per source:
a `requiredConfirmations` below what the destination's **default** ULN
config asks for, which is a floor worth raising rather than an error — the
job-time requirement is the receiver's effective config, not the default.
The rest are whole-config postures, each legitimate during bring-up and
none of which should reach production unnoticed:
`keepDeployerAsOwner`, a zero timelock duration, empty pause-role sets, an
empty `dstConfigs` (nothing can be quoted), no send libraries (the DVN
cannot sell jobs), and no sources (it can still sell jobs but cannot
verify inbound packets — valid for a send-only chain, or one adding
sources later through `setSrcConfigs`).

**Production must provision nonempty pauser and unpauser sets.** The
deployed testnet configs have neither, so those stacks have no fast pause
valve at all. Note what the timelock duration then costs: pauser removal
is timelocked, so whatever duration is configured is also the worst-case
window during which a hostile pauser cannot be removed.

## Determinism and the two meshes

The DVN proxy goes through a CREATE3 factory, so its address depends only
on the deploying account and a salt. Two meshes are planned, each with
its own canonical account and its own pinned address: Flare with the
mainnets, Coston2 with the testnets. Which mesh a run belongs to follows
from its chain id.

**Each chain can carry two stacks**, production and staging, side by side
for good. Both derive from the mesh's canonical account and differ only in
salt, so a staging DVN never shares production's address, and deploying
one never touches the other.

**Only the DVN proxy is deterministic.** Every chain agrees on it even
though `relay`, `receiveUln302` and `localEid` differ, and it is the
address OApps configure and `ReceiveUln302` keys votes by. The fee lib and
both implementations are ordinary nonce deployments on purpose: nothing
external references them, and a single-use fee-lib address would force a
re-run after an interrupted broadcast to adopt leftovers instead of
deploying fresh.

**Salts are namespaced by the deploying account**, because the salt is
public in the deployment calldata: once one chain is deployed, anyone can
read it and claim the same address on a chain not yet reached. Namespacing
makes that harmless, and makes it safe to publish an address in advance —
at the cost that the canonical account must sign every chain's deployment.
It is also what lets one production salt serve both meshes: two accounts
reach two addresses with no second salt to keep in sync.

The salts themselves are **constants in the deploy script, never config**,
because their correctness *is* being identical everywhere and a per-chain
file is the one place that cannot enforce it. Redeploying onto a chain that
already carries a stack therefore means bumping the version in code,
deliberately — and that chain's address then stops matching the others, so
record it as an exception in `deployment/deploys/`, and relax the `srcDvn`
checks below for the sources that name it.

**The address does not commit to the code**, unlike CREATE2. "The DVN is at
0xABC everywhere" still has to be checked per chain, by code hash.

An **unsupported** chain id never gets that far: `_network()` rejects it
before mesh selection, so onboarding a chain means updating `_network()`
and `_isMainnetChain()` together. Adding it to only the former makes it a
testnet-mesh chain, where its signer and pin satisfy neither constant and
the run aborts — wrong, but loudly. Its `EndpointV2` needs a pin too, in
`_requirePinnedEndpoint` and in `verify-deployment.ts`'s `ENDPOINT_V2_PINS`;
both refuse a chain without one.

Each mesh has two constants in `DeployDvnStack.s.sol` — its account
(`MAINNET_CANONICAL_DEPLOYER` / `TESTNET_CANONICAL_DEPLOYER`) and its pin
(`MAINNET_EXPECTED_DVN_PROXY` / `TESTNET_EXPECTED_DVN_PROXY`) — and they
gate in order. A **zero canonical account blocks non-local runs outright**
— no signer can equal it, so the run aborts before any mode question
arises. Once a mesh has an account, the network name picks the stack. A
`-staging` network deploys at the staging salt, and nothing it deploys is
held to the pin, before activation and after it alike. A plain network
deploys at the production salt and **needs the pin**: while it is zero the
run aborts, and setting it activates that mesh's production stacks. The
pin constant itself is checked against the mesh's account on every
non-local run, staging included: a wrong pin is a broken constant, fixed in
code rather than deployed around.

Both meshes have an account. The testnet mesh is activated; the mainnet
mesh's pin is still zero, so its production runs abort.

On a production run the pin is checked three times, and a pin computed
from anything else — the staging salt included — fails the first of them:
the script predicts the address from the canonical account and the
**production** salt and requires it to equal the pin; it then asks the
frozen factory the same question on-chain, so a drift between the compiled
derivation and the deployed runtime cannot pass; and finally the address
`create3.deploy` returns is held against the pin again.

Claim the address on every planned chain early. Leaving it undone keeps the
canonical key on the critical path of every future onboarding.

The factory itself is placed, when absent, through the keyless CREATE2
deployer at `0x4e59b448...`, from creation code frozen in
`deployment/scripts/Create3FactoryCode.sol`. Its contract lives in
flare-smart-contracts-v2, and those bytes are that repository's canonical
`deployment/create3/Create3Factory.initcode.hex` adopted verbatim; this repo
only carries the frozen copy and the pins. They are compiled metadata-free
there, so the initcode hash depends on the factory source, the solc version
and the optimizer alone rather than on remappings or transitive source
hashes — which is what lets a chain onboarded years later still reach the
same address. Re-freezing is a deliberate, versioned act in that
repository, never a side effect of a compiler bump here.

Which salt a run uses follows from its network name alone:
`_setDeploymentMode` marks a `-staging` network, and `local`, as staging,
and `_dvnSalt` reads that. `_effectiveDvnPin` hides the pin from staging
runs, so the frozen-factory and landing checks skip them, while
`_requireProductionPin` refuses a production run on a mesh without one.

## After the broadcast

Broadcasts are serialized (`--slow`): each transaction is sent only after
its predecessor confirmed and succeeded, so an on-chain revert stops the
run instead of letting later transactions land against missing state.

Gas limits come from the chain (`--skip-simulation`): forge asks the node to
estimate each transaction just before sending it, plus its usual 30%. forge's
own simulation prices gas by the EVM rules the contracts are compiled for,
and a chain that has since repriced state outruns it — Sepolia now charges
about 2.4 times as much for a new storage slot and 7.6 times as much for
deployed code. The flag skips only that per-transaction simulation; `run()`
still executes in full before anything is sent. All three wrappers pass it.
Without that simulation, the broadcast record does not list the contracts
the CREATE3 factory deploys. `verify_contracts` therefore reads the DVN
proxy's constructor arguments from the factory call and from the factory's
`ContractDeployed` event.

Before anything is recorded, `verify-deployment.ts` reads the chain back
and checks what actually landed:

- the chain id behind the RPC, and `endpointV2` against the script's
  per-chain pin;
- **runtime code hashes** against pins, for the keyless CREATE2 deployer
  and the CREATE3 factory — the two fixed-address links;
- for the application proxies and implementations, that code is
  **present**, that each ERC-1967 slot points at this run's implementation,
  and that each implementation **is one of the frozen reference builds**
  under `deployment/build-info-v*/` — compared with each immutable checked
  by name (`__self` against the implementation's own address, the
  verifier's `endpoint` against `endpointV2`) and then masked on both
  sides, since a raw codehash can never match, and
  solc's metadata stripped, since a remapping moves it without changing a
  byte that runs (see `deployment/reference-builds.md`);
- that the DVN implementation holds an `endpoint`: the configs name each
  source's DVN, which a build without one would take for its Endpoint. A
  chain still running such a build fails here, and its sources' emitters
  are not compared; verify it from the last revision before `srcEndpointV2`
  became `srcDvn`, whose verifier and configs still describe that build;
- the DVN's `endpoint` read through the proxy, that Endpoint's eid, that it
  registers `receiveUln302`, and that its `getSendContext` answers;
- that `receiveUln302` is a receive library;
- that each source's `srcDvn` is this chain's own DVN proxy, except on
  `local`: a mesh shares one address, so any other names another stack's
  logs, staging's for instance. The deploy script requires the same
  wherever the mesh pin is active;
- owner and timelock state, the DVN's wiring and message libraries, and
  the complete enumerable source and destination configuration. With
  `VERIFY_SENDS_CLOSED=1`, the message libraries must be none, as during a
  migration that closes sends.

A mismatch exits nonzero and the recorder never runs: the broadcast is
final either way, so the gate protects only the curated record.

That reference-build match ties the deployed bytecode to a recorded
compilation and commit. Tying it to *reviewed source* in public is the
separate step `pnpm verify_contracts <network>` performs — source
verification on each explorer.

Each explorer is asked before it is submitted to, so a re-run publishes
only what is missing. An explorer that already holds source for an
address is left alone, which is what lets the command be re-run freely:
the record is re-checked far more often than it changes, and a run with
nothing to publish finishes in seconds instead of paying Blockscout's
spacing per contract. An explorer that will not answer — throttled, or
unreachable — is submitted to rather than assumed empty.

The exception is a partial match, which explorers attach to a new deployment
by themselves, matching it against source verified elsewhere — for a proxy,
possibly someone else's. When the deployed code is byte for byte what this
tree builds, metadata included, only a submission from this tree could
replace it, and only if forge submits that build's inputs exactly. So the run
first asks forge what it would send (`--show-standard-json-input`) and
compares its remappings, and its source files by content hash, with the
build's own metadata, resubmitting only when they agree. Here they currently do not: the build
passes remappings with their contexts expanded to absolute paths, and the
submission passes them unexpanded. Such partial matches are kept, and the run
names them.

Otherwise the partial match is left as it is, and the run ends by naming the
contract. Either the artifacts are stale — forge's cache can keep artifacts
that a fresh build would change, and `forge build --force` rebuilds them — or
the tree has moved on since the deploy, and only the commit that deployed can
do better.
The same summary covers constructor arguments that had to be guessed
because the recorded initcode is another build's.

```bash
pnpm verify_dvn <network>                             # re-run verification
VERIFY_BLOCK_TAG=finalized pnpm verify_dvn <network>  # reorg-proof, slower
VERIFY_SENDS_CLOSED=1 pnpm verify_dvn <network>       # mid-migration, no library allowlisted
```

A re-run checks the addresses in `deployment/deploys/<network>.json`, and
reads `<CHAIN>_RPC_URL` from the environment: unlike the wrappers, it does
not load `.env`. The wrapper's own check passes `--forge-output` instead, so
the gate before the record checks the run it just made, from the gitignored
`forge-deploy-output.txt`. It refuses that file unless it holds exactly one
run, on this network, with one address per name.

Addresses then land in `deployment/deploys/<network>.json`, proxies and
implementations separately.

## Upgrading the verifier

Two commands prepare an upgrade of a deployed stack's verifier; the owner
then queues it, and anyone executes it once the timelock has passed. When
the new version changes what `verifyPacket` accepts, the order across
chains matters as well: the operations guide covers it
[with sends closed](./operations.md#when-an-upgrade-changes-what-verifypacket-accepts)
and [with sends open](./operations.md#upgrading-with-sends-open).

```bash
pnpm deploy_dvn <network> --implementation-only   # the new implementation
pnpm prepare_dvn_upgrade <network>                # the owner's Safe batch, rehearsed on a fork
pnpm verify_dvn <network>                         # once both calls have executed
```

`--implementation-only` deploys an `FdcVerifierDVN` with the config's
`endpointV2`, after the same pin and Endpoint checks a full run makes. Any
account may sign it: an implementation is a nonce deployment, and nothing
points at it until the owner upgrades. Before recording it, the wrapper
checks it alone: its code must be a frozen reference build holding the
configured `endpoint`, and the Endpoint and `receiveUln302` checks repeat.
The record then names it in place of the old implementation, so
`pnpm verify_dvn` fails on the ERC-1967 slot until the upgrade executes.

`prepare_dvn_upgrade` reads the proxy and the new implementation from the
record, and first repeats the implementation-only check on that address. It
then builds the owner's calls: `upgradeToAndCall` to that implementation
and, for the sources whose `srcDvn` on chain is another address,
`setSrcConfigs` with their rows from the config. Upgrading from the first
version needs both: it stored each source's Endpoint where later versions
read `srcDvn`. It refuses:

- a config whose sources differ from the chain's in anything but `srcDvn`;
- a `srcDvn` other than the proxy, except on `local`;
- an implementation that holds another endpoint, or that the proxy already
  runs.

It then rehearses the calls on a fork of the chain: queued as the owner,
executed by another account once the timelock has passed, the upgrade
first, and read back to check that every source holds its config and that
nothing else moved. It signs nothing. The calls go to
`deployment/upgrades/<network>.json` as a Safe Transaction Builder batch,
with the checksum Transaction Builder verifies on import, and the run
prints the `executeTimelockedCall` calls that follow, in the order to send
them. Git ignores `deployment/upgrades/`. A run deletes the network's
earlier batch first, and the batch reaches that path only once it carries
its checksum, so a failed or interrupted run leaves none behind. Run only one `prepare_dvn_upgrade` per
network at a time in a given checkout: runs share those paths, and each
reads the chain's sources, so two overlapping runs can publish either one's
batch. An upgrade that needs migration data is not covered: the upgrade
call carries none.

The checksum covers every field except the batch's name, and not the order
of keys. A batch whose transactions or other fields were edited by hand
imports with a warning that it changed since it was saved; `pnpm exec tsx
deployment/scripts/checksum-safe-batch.ts <batch>` gives it a checksum
again, so check its calls before running that.

## Recovering from an interrupted run

**`--resume` is refused.** It replays the signed queue without
re-simulating, so none of the checks above re-run and the recorder gets
nothing, after transactions may already have landed.

Re-run instead — but only after a **confirmed pre-DVN failure**: resolve
every submitted receipt first, and check the predicted DVN address is
still codeless. An in-flight DVN transaction could otherwise consume the
salt while the retry broadcasts.

A re-run deploys a **fresh fee lib**, so inventory every confirmed creation
from the broadcast receipts rather than assuming what is out there. A run
can stop anywhere: the CREATE3 factory may have been placed on a chain that
lacked it, a fee-lib implementation or its proxy may have landed, and a DVN
implementation may exist even though the CREATE3 proxy that would use it
never deployed. An orphaned fee-lib proxy is unreferenced but real —
upgradeable and
deployer-owned, and its timelock was never armed, so clearing its price
feed is immediate rather than delayed. The unreferenced implementations
hold no canonical state or authority and cannot be initialized directly.
The factory is the exception to all of this: it is shared infrastructure,
and the retry reuses the one already placed.

If the run died **after** the DVN landed, re-running is not an option,
because the salt is spent. Finish by hand — but do not assume where it
stopped. Four groups of transactions follow the DVN: source configs, the
pauser set and the unpauser set — each a single batch call, so each either
lands whole or not at all — and then governance finalization, which is up
to four serialized calls (arm and transfer, per contract) and is the only
group that can be interrupted part-way. A run can therefore stop with no
sources, with pausers but no unpausers, or with the fee lib handed over and
the DVN not.

Resolve every submitted receipt first, then read the chain rather than the
config's intent: the enumerable source and destination sets, both role
sets, and each proxy's `owner()` and timelock duration. Apply only what is
missing, finishing with the timelock and ownership per proxy, since each
transfer ends the deployer's ability to act on that contract. Every
remaining step is an ordinary owner call while the deployer still holds
it.

## Onboarding a `Relay`

Before pointing a DVN at any `Relay`, record and verify — the script's ABI
and role probes establish neither provenance nor governance state:

- the proxy's implementation address, with verified source or a runtime
  hash matching a known build;
- its **per-chain UUPS upgrade owner** — a multisig — and its configured
  timelock duration, which is what delays an upgrade of `verify`;
- `sourceChainId`, and the home-or-mirror role via `signingPolicySetter`;
- any calls already queued on that owner timelock, since they execute
  once their delay passes — that same owner governs the protocol fee, the
  fee collector, the optional ERC-20 `feeToken` and our fee exemption, all
  **on mirrors only**, since home mode rejects them at initialization and
  in the setters alike;
- `oldRelay` and `startingVotingRoundIdForInitialRewardEpochId`. The
  chain behind them — each boundary's deployment form, code provenance,
  and fee state — is validated once, at Relay migration review, where that
  invariant belongs; DVN onboarding only records which reviewed Relay this
  chain points at. See Relay migrations in the [operator
  runbook](./operations.md);
- the protocol fee, this DVN's exemption, the fee-collection address, and
  `feeToken` (with its token-denominated fee schedule) — all on **mirrors
  only**. Home mode rejects each at initialization
  and in the setters alike, and needs none of them: its fee is structurally
  zero. **On a mirror the DVN's own address must already be fee-exempt
  before it verifies there**, and stays exempt for as long as it does:
  `verifyPacket` sends no value, so a mirror that has not exempted it and
  posts a nonzero protocol-200 fee is dark from block one. Exempt it even
  where that fee is zero today: the fee is governable and the exemption is
  the invariant. The
  DVN proxy address is deterministic, so the
  exemption can be seeded when the Relay is deployed, ahead of the DVN
  itself;
- an `isFinalized(200, votingRound)` returning true for a round **at or
  after** this Relay's own cutover boundary. An older round can be answered
  entirely by the predecessor, which proves nothing about the new Relay
  serving new rounds.

## Before the first production deployment

**No mainnet production deployment has happened yet.** The testnet mesh is
activated and its chains run at its pin. Note the order — a zero canonical
account blocks every non-local run outright, while a zero *pin* blocks only
production runs once a mesh has an account; staging needs no pin.

Activation is the last thing done, in this order:

1. Adopt flare-smart-contracts-v2's canonical `Create3Factory` freeze —
   its initcode, salt and address. **Done.**
2. Choose each mesh's canonical deploying account — a key-custody
   decision, and the account every address in that mesh derives from.
   **Done for both meshes.**
3. Compute each mesh's DVN address from its account and the production
   salt, and set both pins. Done for the testnet mesh; the mainnet pin is
   still zero.
4. Finalize and review each chain configuration, and complete the `Relay`
   onboarding checklist above for every chain — including every predecessor
   Relay. A UUPS predecessor's upgrade owner should match its successor's;
   an immutable one has no owner to match, so validate its runtime and any
   embedded authority instead.
5. Deploy, and publish the resulting addresses in
   `deployment/deploys/<network>.json`.
6. **Immediately** capture and freeze the build-info for every deployed
   implementation; it cannot be reconstructed later, and every future
   upgrade validates against it.

Steps 1–4 must all precede the first production broadcast: once any chain
carries the DVN at its pin, the factory bytes, the salt and the account
can never change without moving every address.
