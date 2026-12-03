# Operator runbook

Running a deployed stack: what to watch, which lever to pull, and the
hygiene that keeps governance from surprising you. For deploying in the
first place see [the deployment guide](./deployment.md).

## What to monitor

Nothing in pricing detects staleness on-chain: the prices, the source-native
USD value and the Arbitrum gas extensions are pushed snapshots carrying no
timestamp, written by an approved updater or by the owner, which always
passes that check; the denominator, model mappings, compression percentage
and updater set are owner-only — and the PriceFeed itself is upgradeable. So
these are off-chain obligations, not alerts the contracts can raise:

- **Quotes against realized costs.** The essential backstop — an
  under-quote is otherwise absorbed silently by the operator. Earlier
  signals exist and are worth having too: PriceFeed updater activity and
  cadence, the stored feed values themselves, independent gas/price
  benchmarks, and sudden deltas between consecutive quotes.
- **Root-relay liveness on every mirror chain**, and against the Relay's
  finalization cutoff. A stored root never expires, so a pause over a
  round whose root already landed is pure delay — but an *unfinalized*
  message that misses the cutoff can never be stored, which turns waiting
  packets into loss. Watch the gap between the rounds you still need and
  `lastInitializedRewardEpoch`.
- **The `Relay` each DVN reads.** Its per-chain upgrade owner can replace
  `verify` outright, so treat an upgrade there as a P0 event on par with
  one of our own — see [the trust model](./specs/TrustModel.md).
- **Any predecessor `Relay`**, on terms set by its deployment form. A UUPS
  predecessor has an implementation and an upgrade owner to watch, and the
  Relay does not enforce that predecessor and successor share that owner, so
  watch for the equivalence diverging. An immutable one has neither: confirm
  once that the deployed runtime is the reviewed one, then watch its
  configuration and any embedded authority. Either way its **posted**
  `protocolFeeInWei` belongs on the list, because it has to be zero — we
  forward none — see Relay migrations below.
- **The LayerZero receive library each route resolves to.** Our votes go
  into the one `ReceiveUln302` the DVN is configured with — one pointer for
  every source and every OApp — while LayerZero resolves libraries per
  `(receiver, srcEid)`. An OApp, or the Endpoint owner for anyone on the
  chain default, can move a route away at any time, and our votes keep
  landing in the old library with nothing reverting. Watching the chain
  default is not enough, since an OApp can set its own library per
  `(receiver, srcEid)`: poll the effective current-and-grace library for
  every serviced pathway, and watch all four selection events —
  `DefaultReceiveLibrarySet`, `DefaultReceiveLibraryTimeoutSet`,
  `ReceiveLibrarySet` and `ReceiveLibraryTimeoutSet`, the last two being
  the per-OApp ones. Note what the response
  is *not*: `setReceiveUln302` moves every route at once, so it answers a
  chain-wide migration, never one OApp's private move — see below.
- **The LayerZero `PriceFeed`**: it is upgradeable, and its owner controls
  the price-ratio denominator, the per-destination model mappings, the
  Arbitrum compression setting and the updater set — none of which any
  updater can touch — while itself passing the updater check, so it can
  write the prices directly too. Watch the implementation, owner and updater
  set alongside the prices. **None of its price, updater, denominator,
  model or compression setters emits an event**, and its updater mapping is
  not enumerable, so this means polling the getters and inspecting owner and
  updater calldata. Subscribing to its events shows only ownership transfer
  and proxy upgrades - never a setter.
- **This DVN's fee exemption on every mirror**. The `Relay`'s governance
  cannot forge a verification, but revoking the exemption breaks the
  invariant this DVN is deployed under, and stops verification outright on
  any mirror whose protocol-200 fee is nonzero. The exemption is evaluated
  before either fee mode, and without it both fail closed: in native mode
  `verifyPacket` sends no value and cannot pay; in `feeToken` mode the
  Relay pulls the fee via `safeTransferFrom`, which fails on the DVN's
  absent allowance. Recovery is restoring the exemption on the Relay;
  paying the fee is not a supported workaround — the DVN cannot attach
  value, and adding fee handling would require a separately audited
  upgrade. A zero-fee mirror survives the revocation, but only
  until someone raises the fee. Alert on the exemption, the fee, and
  `feeToken` rather than discovering a change through a failing
  `verifyPacket`.
- **The `Relay`'s own timelock queue**: `CallTimelocked`,
  `TimelockedCallExecuted`, `TimelockedCallCanceled` and
  `TimelockDurationSet`, plus its owner. A queued `Relay` upgrade is
  visible for the length of its delay, and that window is the only warning
  before `verify` can be replaced — pausing here is immediate and does not
  wait for any timelock.
- **Config-change events on our own contracts**: `SrcConfigSet` /
  `SrcConfigRemoved`, `DstConfigSet` / `DstConfigRemoved`, `FeeLibSet`,
  `PriceFeedSet`, `VerifyGasSet`, `RootRelayGasSet`, `TimelockDurationSet`,
  `FeeWithdrawn`, `ReceiveUln302Set`, the message-library and pause-role
  events, and `Upgraded`.
  Any of these you did not authorize is an incident. Only the timelocked
  ones should also match a queue entry — the route-stopping removals,
  `removeUnpausers` and pause are immediate by design and never pass
  through the queue at all; pauser removal does queue.
- **Queued timelocked calls.** Keep an authoritative off-chain index
  reconstructed from `CallTimelocked`, `TimelockedCallCanceled` and
  `TimelockedCallExecuted`. Queued calls have no expiry and no proposer,
  and `CallTimelocked` is an upsert: re-queuing identical calldata resets
  the ETA, so the latest event per call hash determines its live state.
- **`OwnershipTransferred`.** Governance transfer is one atomic step, so
  treat this as a P0 alert rather than something with a review window.
- **Pause-role membership**: grants and pauser revocations are timelocked
  and therefore visible in advance; unpauser removal is immediate, the
  remedy against a compromised unpauser.
- **Our own contract state**, read back directly rather than inferred from
  those events: the implementation behind each proxy, the owner, and the
  timelock duration.
- **Paused state per chain**, so a pause is never discovered by noticing
  that verification stopped.
- **Worker health**: backlog, proof-purchase failures, and proof retention.
  A silent worker looks identical to a quiet mesh.
- **Money on both sides**: accrued fees in each source chain's send
  library (they are pulled, not pushed), and the destination-chain gas
  balance the worker spends from.

## Incident levers, fastest first

| Lever | Who | Effect | Delay |
|---|---|---|---|
| `pause()` | any pauser | stops new `verifyPacket` before any destination gas is spent, both send-side entry points (`getFee`, `assignJob`), and the `needsVerification` probe | none |
| `removeMessageLibs` | owner | those libraries can no longer sell jobs — the whole send side, if you remove them all. Jobs they already logged stay provable: for a compromised library, also `removeSrcConfigs` this chain on every destination, and know that re-adding it re-admits them | none |
| `removeUnpausers` | owner | a compromised unpauser can no longer undo a pause; restoring one (`addUnpausers`) is timelocked | none |
| `removeDstConfigs` | owner | that destination stops quoting | none |
| `removeSrcConfigs` | owner | stops **new** votes from that source | none |
| `cancelTimelockedCall` | owner | drops a queued call | none |

Every incident lever above is immediate by design. Restoration is *not*:
only role-gated `unpause` restores service without a delay. Re-adding a
source, a destination or a message library is timelocked, and so is
`setPriceFeed`, so every halt here is much faster to perform than to
undo — prefer the reversible lever when both would work, and expect the
timelock duration to be your recovery time.

**Know the blast radius before pulling a send-side lever.** `SendUlnBase`
sums DVN fees in a bare loop with no `try`/`catch`, so a `getFee` revert
fails the OApp's entire `quote()` and an `assignJob` revert its entire
`send()` — not just the portion involving this DVN. `removeDstConfigs`
makes both revert. `removeMessageLibs` makes only `assignJob` revert:
`getFee` does not check the allowlist, so quotes keep succeeding for sends
that will revert.

Being listed as an *optional* DVN buys an OApp no insulation from this:
`optionalDVNThreshold` is consulted at commit time, never at pricing time,
so a one-of-three-optional OApp that could tolerate this DVN being down
still cannot send at all. The affected OApps' only escape is changing their
own on-chain send config.

## Pausing is a mesh-wide action

`pause()` covers both directions on the instance it is called on, and that
instance's two directions concern **different packets**: it sells jobs for
packets leaving its chain and verifies packets arriving at it. So pausing
one chain neither stops the jobs other chains are selling *into* it, nor is
implied by them.

Incidents themselves can be chain-local — one Relay, one receive library,
one PriceFeed, one bad deployment. What is not chain-local is the response:
**by policy, any incident serious enough to reach for this pause is paused
across the whole mesh**, even when first observed on a single chain. That is
a decision, not a property of the failure, which is why the fan-out below is
a runbook obligation rather than something the contracts arrange.

Three consequences, none of which the contract can enforce:

- **Fan out to every instance, and alert until all report paused.** A
  partial mesh pause is a P0 in itself: retry the chains that failed.
- **The rollout is not atomic.** Between the first pause transaction and the
  last, some chains still sell while others no longer verify. No ordering
  removes that window, because each instance controls both directions.
- **Jobs already sold stay sold.** A pause stops new assignments; it does
  not cancel or refund the ones already paid for.

Recovery is deliberately coarse. `unpause` resumes both directions at once,
so draining a backlog *before* reopening sales means `removeMessageLibs`,
then unpause, then a **timelocked** `addMessageLibs` to reopen. That path is
accepted as exceptional; if it stops being exceptional, the answer is a
second pause bit for the send side, which is an upgrade rather than a
config change.

**Stopping only the send side does not need the pause**, and should not use
it — that is what the owner levers are for:

| Want | Lever | Who | Speed |
|---|---|---|---|
| Stop one route selling | `removeDstConfigs` | owner | immediate; re-add timelocked |
| Stop the whole chain selling | `removeMessageLibs` | owner | immediate; re-add timelocked |
| Stop all quoting on a chain, deliberately | `setPriceFeed(0)` | owner | **timelocked** to clear and to restore |
| Stop everything, everywhere | `pause()` on every instance | pausers | immediate per chain |

`setPriceFeed(0)` still fails closed — every quote reverts and verification
is untouched — but since it went under the timelock it is a planned stop,
not an incident lever. Verification keeps running under all three
send-side options, which is the point: an instance's inbound work is
unrelated to the jobs it sells.

## What a halt does *not* undo

`pause()` and `removeSrcConfigs` stop new votes; `pause()` also stops new
sales. Neither reaches votes already
written: they live in LayerZero storage, and `commitVerification` consumes
them without consulting this DVN again. Therefore:

- A stored vote remains committable after the source is removed.
- A public removal can be front-run by one last `verifyPacket`;
  coordinate privately or atomically where possible.
- Votes are not bound to a config generation — remove and re-add does not
  invalidate them.

A complete response also rotates the affected OApps' current receive-ULN
and DVN configuration, coordinated with those OApp owners — and rotating
the *current* library is not enough on its own. An unexpired grace library
stays valid under its own ULN config, so a route can still commit through
it: expire or remove the grace library too, or harden the configuration of
every receive library still valid for that pathway.

For packets already committed to the Endpoint but not yet executed, use
`nilify` — but note nilification does not neutralize an unconsumed stored
vote, since a later successful commit can overwrite the NIL hash. Pair it
with the rotation.

## Timelock hygiene

**Cancel queued calls before removing a source.** Queued calls are keyed
only by calldata hash: removing a source does not cancel a queued
`setSrcConfigs`, and anyone can execute that call once its ETA passes,
with no fresh approval. Enumerate outstanding queues, cancel every entry
relevant to the affected endpoint id, and only then remove. A batched call
counts as one entry covering every eid in it, so cancelling to protect one
source drops the whole batch — re-queue the rest.

A failed execution attempt restores the deleted queue entry, so a stale
entry stays live until explicitly cancelled.

Re-queuing identical calldata does not error: the queue is an upsert keyed
by calldata hash, so the pending ETA resets — a matured call's included.
Only the owner queues, and no normal workflow queues the same call twice
before the first executes, so treat an unexplained re-queue of a pending
call as an incident rather than noise.

The same hygiene applies outside incidents: cancel a superseded
`setTimelockDuration` as soon as its replacement is queued.

**Before transferring ownership**, drain the queue — entries carry no
proposer and are not cleared by the transfer, so whatever survives stays
executable under the new owner: anyone can execute the exact queued
operation, carrying its original owner authorization.

1. Reconstruct the outstanding queue by processing `CallTimelocked`,
   `TimelockedCallExecuted` and `TimelockedCallCanceled` chronologically
   per call hash; an entry is outstanding iff its latest event is
   `CallTimelocked`.
2. Cancel each one while the old owner still controls the proxy.
3. Verify each exact calldata's lookup is gone
   (`getExecuteTimelockedCallTimestamp` reverts).
4. Only then transfer.

This protects an orderly rotation, not recovery from a compromised owner:
a hostile key can re-queue between the cancellation and the transfer, and
a matured call can be executed by anyone before it is cancelled.

## Upgrades

Both contracts are UUPS implementations behind ERC-1967 proxies.
`upgradeToAndCall` is timelocked, so
with a nonzero duration an upgrade is queued, waits out the delay, and is
then executed with the exact same calldata — the queue is keyed by its
hash, and execution after the ETA is permissionless. **With a zero
duration it executes immediately**, which is the bring-up posture, not a
production one.

The procedure, in order:

1. **At the first production deployment, capture and freeze the build-info
   for every implementation.** The reference cannot be reconstructed later,
   and without it the validator has nothing to compare against. Store it
   somewhere durable — CI artifacts expire.
2. **Validate the candidate against every implementation version still
   live on any chain**, not just the newest. Chains upgrade at different
   times, so more than one predecessor can be in service at once.
3. **Check the storage rules hold**: append only to sequential storage,
   append only within an existing ERC-7201 namespace, and give any new
   namespaced module its own derived slot. The rules, and how to ship a
   migration for state the new version adds, are in
   [the development guide](./development.md).
4. **Exercise the migration through the timelock's self-call path** on a
   fork before queueing it. An ordinary `onlyOwner` entry point is not a
   valid migration target just because the owner could call it directly.
   For a verifier upgrade without migration data, `pnpm
   prepare_dvn_upgrade` does this ([deployment guide](./deployment.md#upgrading-the-verifier)).
5. **Queue the exact calldata**, wait out the delay, then execute with
   the identical bytes — the queue is keyed by their hash.
6. **Read back the ERC-1967 implementation slot and the critical
   configuration** after execution, with `pnpm verify_dvn <network>`. The
   upgrade transaction succeeding is not evidence that the migration
   produced the state you intended.

### When an upgrade changes what `verifyPacket` accepts

Every proxy is both a source and a destination, so upgrading a chain changes
what it logs and what it accepts at once, and a packet sent under the old
version can become unprovable. Moving from proving `PacketSent` to proving
`JobAssigned` is such an upgrade. Anyone can execute a matured timelocked
call, so queue nothing early, and stop sales before anything else:

1. **Find the OApps the drain will touch**, from both sides: which list
   this DVN in their send config, which require it only in their receive
   config, which send a reply from `lzReceive` through it, and which
   enforce their own message ordering. Steps 4, 5 and 9 depend on the
   answers.
2. **Cancel every pending call that could reopen sales or change the
   verifier mid-migration**: `addMessageLibs`, `upgradeToAndCall`, and any
   `setSrcConfigs` written for the old version.
3. **Deploy the worker build for the new version**, but don't switch to it.
4. **`removeMessageLibs` on every chain.** Immediate; new sends that assign
   this DVN revert. An OApp that requires it only on the receive side keeps
   sending, and the new version can't verify what it sends after the
   upgrade, since no job was logged. Before this step, have each such OApp
   stop sending, add this DVN to its send config, or drop it from its
   receive config. One that stops stays stopped after step 9 until its
   send config assigns this DVN or its receive quorum no longer needs it.
   `withdrawFee` needs the library allowlisted, so sweep fees before this
   step or after step 9.
5. **Drain**: every in-flight packet verified and committed. A committed
   packet needs no new proof, so its execution can wait, but one its OApp
   nilified after the cutover could not be re-verified, so execute what
   can be executed now. An OApp that replies through this DVN cannot
   execute until sales reopen; its packets wait committed. A packet
   abandoned instead needs recovery at the Endpoint - `skip` if it was
   never verified, `clear` with its guid and message once committed - and,
   for an OApp that enforces its own ordering, at its own counter too, with
   any value it carries knowingly given up. Acquire and archive the proofs
   and relay their roots as you go. Reconcile each source chain up to a
   finalized block after its step 4, and record that block: every legacy
   packet up to it is committed or deliberately abandoned, as read at a
   finalized block on its destination. Before queueing step 7, confirm that
   each receive-only OApp from step 4 has stopped sending or changed its
   configuration, and keep the legacy `PacketSent` watcher running until
   step 7 executes: anyone can execute a matured upgrade, so a packet found
   only then may be too late to drain.
6. **Freeze the build-info of the exact final build**, recorded in
   [`deployment/reference-builds.md`](../deployment/reference-builds.md),
   then deploy the new implementation on every chain with
   `pnpm deploy_dvn <network> --implementation-only`, each with that
   chain's `EndpointV2`. The run records an implementation only after
   checking that its `endpoint()` is the chain's pinned `EndpointV2`; a
   wrong one is otherwise found only after the upgrade, and costs another.
7. **Queue and execute `upgradeToAndCall` and the matching `setSrcConfigs`**
   on every chain. `pnpm prepare_dvn_upgrade <network>` writes the two as
   the owner's Safe batch and rehearses them on a fork first. With no library
   allowlisted, their order does not matter.
8. **Verify each chain, then switch the worker.** Run
   `VERIFY_SENDS_CLOSED=1 pnpm verify_dvn <network>`, which expects no
   library allowlisted. It reads the addresses from the record, which
   step 6 pointed at the new implementation. Start the new watcher from
   an explicit block at or before the first upgrade, not from the latest
   one, and stop legacy submissions. Drop pending legacy FDC work only for
   packets confirmed complete or deliberately abandoned, and keep the guid
   and message of every packet left waiting committed: executing or
   clearing it needs both.
9. **Only then, queue and execute `addMessageLibs`** on every chain,
   execute the packets that waited on a reply, and run `pnpm verify_dvn`
   again without `VERIFY_SENDS_CLOSED`.

No pause is needed: with the libraries removed until step 9, nothing can be
sold under the old version. Validate later upgrades against both references
while either version is live.

### Upgrading with sends open

Where every OApp that uses a stack is yours, closing sends buys little. What
it prevents is a packet sent under the old version and not verified before
its destination upgrades: no new proof can verify it, and its OApp's
delegate has to `skip` it, giving up what it carried. Holding your own sends
for the window, and checking that nothing is in flight, prevents that as
well.

On each chain the owner queues the upgrade and, from the first version, the
rewritten sources, in the one batch `pnpm prepare_dvn_upgrade <network>`
writes. Once the timelock has passed, execute every chain's calls back to
back, the upgrade first, then run `pnpm verify_dvn <network>`.

Anyone can execute a matured call, so a chain can pass through a state in
between:

- **Sources rewritten, not yet upgraded.** The first version compares
  `PacketSent`'s emitter, the Endpoint, with this DVN, and rejects every
  proof on those routes until the upgrade executes.
- **Upgraded, sources not yet rewritten.** The new version compares
  `JobAssigned`'s emitter with the source's Endpoint, and rejects every proof
  on those routes until the sources are rewritten.
- **Across chains.** A source still on the first version logs no
  `JobAssigned`, so an upgraded destination cannot verify what it sends. An
  upgraded source still emits `PacketSent`, which a destination not yet
  upgraded verifies as before.

To finish a partly executed upgrade, read the implementation slot, each
source's `srcDvn` and `getExecuteTimelockedCallTimestamp` for each queued
call, then execute only what is missing. Change no source between preparing
the batch and executing it, since the batch writes back the rows it read. If
one has to change, cancel the queued `setSrcConfigs` with
`cancelTimelockedCall`. Before the upgrade has executed, cancel it too and
prepare again. After, `prepare_dvn_upgrade` refuses the implementation the
proxy already runs, so queue the corrected `setSrcConfigs` alone, execute it
once the timelock has passed, and run `pnpm verify_dvn <network>`.


## Withdrawing fees

Fees accrue in the source chain's send library, not in the DVN, and are
pulled with `withdrawFee` — which is timelocked, so a sweep is a queued
call with recipient and amount visible for the whole delay.

One ordering constraint: `withdrawFee` requires the send library to still
be on the message-library allowlist. **Withdraw accrued fees before
removing a library**, or temporarily re-add it — which also restores its
`assignJob` authority for that window.

## Relay migrations

A `Relay` cutover — a new deployment whose `oldRelay` points at the current
one — moves `startingVotingRoundIdForInitialRewardEpochId` forward. Rounds
below that boundary are served by the old Relay, with no native value
forwarded by the successor. The upcoming replacement creates the only
additional boundary currently planned — the first transition on the home
chain; subsequent changes, on every chain, are planned as in-place
upgrades, which create no new `oldRelay` link and move no boundary.

`verifyPacket` sends no value, so there is nothing to misprice or refund.
Payment safety rests on that zero-value call, and on the delegated path the
updated Relay additionally forwards no value itself — no fee reads are
needed or performed. The updated Relay's code enforces only its immediate
link (a predecessor must be home mode, and a mirror cannot carry one); the
chain's full shape — at most three Relays, every hop home mode — is the
reviewed deployment history and rollout policy, validated once at Relay
migration review, not re-derived on every DVN deployment. Authenticity
still rests entirely on predecessor code provenance, as the trust model
records.

Two conditions do most of the work. A compatible planned Relay **upgrade**
does not move the boundary — only a fresh deployment with `oldRelay` set
does — though a UUPS upgrade could in principle change any of this
behavior, which is the upgrade-owner trust the trust model already
records. And a home Relay's fee is zero by construction under the
supported implementation, so home chains satisfy this at every hop without
an exemption.

That leaves mirrors, where the fee may be nonzero and our exemption is what
makes verification free. A supported mirror never delegates — the updated
Relay's code forbids it
from carrying an `oldRelay` — so a mirror is only ever the local check.
Before replacing one, confirm the replacement keeps that shape and seeds
this DVN's exemption; a replacement without it is dark from block one the
moment a nonzero protocol-200 fee is posted, and in breach of the
deployment invariant either way.

The failure is loud and fails closed: `relay.verify` reverts and no packet
is verified on that chain. In-flight sales on other chains do not stop by
themselves, so treat it as an incident and pause the affected routes.

Chains whose Relay has no predecessor (`oldRelay == address(0)`) reduce to
the local check alone.

## Receive-library migrations

When a route moves to another receive library, our votes keep landing in
the library `receiveUln302` names. While that library is still valid for
the route — the move left a nonzero grace period and it has not expired —
those votes still commit through it, so nothing is lost yet and the grace
window is exactly the time you have to react. Once the grace expires, or if
the move set none at all, the same votes go somewhere that route's commit
never looks.

Nothing reverts in either case: `ReceiveUln302.verify` has no caller gate,
so we spend the gas, write the vote, and `needsVerification` reports
the packet as done whether or not anyone can still use it. Only an
`isValidReceiveLibrary(receiver, srcEid, ourUln)` pre-check tells the two
apart.

**`setReceiveUln302` is not a per-route lever.** One pointer serves every
source eid and every OApp on the chain, so moving it follows one route at
the cost of every other — future votes land in a library those routes may
not accept. It is only for a migration where *every* serviced route ends up
accepting the new library, as current or unexpired grace: LayerZero moving
the chain default, or an operator-coordinated move. A single OApp
migrating on its own cannot be followed. That OApp stays on the supported
library, joins a coordinated migration, or is served by a separately
configured DVN instance.

For a migration that does qualify, in order:

1. **Vet the new library before queueing anything.** The setter checks only
   that the address is nonzero. Confirm code provenance and that
   `hashLookup`/`verify` behave as `ReceiveUln302` does; that it is
   registered on this chain's Endpoint and supports the source eids we
   serve; that it is bound to the right Endpoint and `localEid`; that every
   serviced route accepts it; and that this DVN appears in each route's
   effective ULN config *in that library*.
2. **Use the grace window.** Old votes keep counting until the timeout
   expires, and that window is the whole budget for the rest of this.
3. **Queue `setReceiveUln302`** on every affected chain. It is timelocked,
   so if LayerZero's timeout is shorter than our delay the routes go dark
   until the call matures — which is the argument for watching the default
   library rather than learning from failed deliveries.
4. **Re-verify what the switch stranded.** Votes do not migrate. A packet
   verified but not yet committed can still commit through the old library
   while that library remains valid; once it does not, or once the commit
   has to go through the new one, the packet needs a fresh `verifyPacket`
   at full FDC and Relay cost.

One part is not ours to fix: each OApp's ULN config lives *inside* the
library, so an OApp that migrates must list this DVN in the new one. If it
does not, the route is gone regardless of what we deploy.

## Onboarding a new destination or source

- A destination needs `fixedUsd` and an explicit `minFeeWei` (zero is a
  valid, deliberate choice) before it can be quoted.
- A source needs its FDC source id, this DVN's proxy on that chain
  (`srcDvn`), and a confirmations floor — and `setSrcConfigs` is
  timelocked, because admitting a new packet origin expands trust. It is an
  upsert, so correcting a live source's floor, source id or `srcDvn` is one queued
  call rather than a remove-then-add that would leave the source verifying
  nothing for the length of the delay.
- Both setters take arrays, so onboarding a whole mesh is **one** queued
  call per contract rather than one per entry — one ETA to track, and the
  batch applies atomically. Watch for the flip side when raising a
  confirmations floor: proofs already bought at the old depth stop being
  accepted the moment the call executes, so drain or re-target in-flight
  work during the delay.
- Before pricing any destination, re-probe LayerZero's `PriceFeed` for
  it: an entry must exist and, for an L2, `eidToModelType` must be set,
  or the L1 data cost is silently dropped from every quote. Mind the key:
  `estimateFeeByEid` normalizes the endpoint id internally while
  `getPrice` takes the key you give it, so a raw V2 eid normally reads a
  different, unset slot and looks like a missing entry. Probe the
  normalized key, or better, call `estimateFeeByEid` — the same path the
  fee lib uses.
- Onboarding the `PriceFeed` on a **new chain** is wider than that
  per-destination probe. Record and check, once, before pricing anything
  there: the proxy and the implementation behind it, with provenance; the
  proxy's upgrade authority and the feed's `owner()`; the approved
  updaters; the price-ratio denominator and `nativeTokenPriceUSD`; and per
  destination the normalized price entry, `eidToModelType`, and whichever
  Arbitrum or OP-stack extension inputs that model reads. None of it emits
  an event, so re-read it on a schedule instead of waiting to be told.
