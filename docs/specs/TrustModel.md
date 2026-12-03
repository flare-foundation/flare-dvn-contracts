# Trust model

Who must be honest for a verification to be sound, what this DVN assumes
rather than checks, and which risks are accepted deliberately. An
integrator deciding whether to list this DVN should be able to make that
decision from this document alone.

## The authenticating set

The set that authenticates a verification is Flare's **signing-policy
voter set** — registered data providers weighted by stake and delegation.
The `Relay` accepts a root once accumulated signer weight exceeds the
active policy's configured normalized threshold; the concrete coalition
that implies depends on the live policy, not on a fixed fraction. The
voter set overlaps Flare's validator set but is not identical to it, so
reason about voters, not validators.

Reduction to that voter set is **conditional**, not absolute. It holds
only while the `Relay` a chain's DVN reads is running the intended
implementation, was initialized correctly, and has an honest upgrade
owner. Those conditions are the rest of this section.

## The `Relay` a DVN reads

Two modes, distinguished in code by whether `signingPolicySetter` is set
rather than by which chain it sits on. The normal mapping is that the FDC
home chain runs the setter mode and every other chain runs a mirror, but
a Flare-family chain that is not the chosen FDC home also uses a mirror.

**Home mode** additionally trusts its **signing-policy setter**, which
installs each next policy directly and is relied on for voter ordering,
uniqueness and weight normalization.

**Mirror mode** takes roots that anyone may relay to it, each
authenticated by the same signatures against the same threshold. Relaying
is permissionless, so whoever pushes roots is a **liveness** dependency,
not an authenticity one. What a mirror adds instead is:

- **Initialization.** The genesis signing policy, the source chain id
  bound into policy and message digests, the epoch and voting schedule,
  and the finalization window all have to be right. A wrong genesis
  policy is not self-correcting through ordinary policy relay, though the
  upgrade owner can still replace the implementation, or governance can
  redeploy and reconfigure consumers.
- **Liveness.** Roots and policy updates must keep being relayed, or
  verification stalls there.

**Both modes are UUPS proxies whose upgrade is authorized through the
`Relay`'s own owner timelock** — the same `OwnableWithTimelock` module
this DVN uses. That per-chain owner is a multisig, and it can replace `verify`
and therefore forge or reject proofs: it remains the most powerful role in
this trust model.

The timelock does not remove that power, it exposes it. An upgrade must be
queued before it can execute, and the configured delay — expected to be an
hour, matching Flare's other contracts — is the window in which a queued
upgrade can be seen and answered. Our own pause is immediate and needs no
timelock, so verification here can be halted before a queued Relay upgrade
lands. Treat that as a detection window, not a veto: nothing on the Relay
requires the delay to be nonzero, and an hour is short.

The same owner and the same timelock govern the `Relay`'s fee state — the
protocol fee, the fee collector, the optional ERC-20 `feeToken` and this
DVN's exemption — **on mirrors only**. Home mode rejects each of them, at
initialization and in the setters alike. Short of an upgrade, that
authority cannot forge a verification; what
it can do on a mirror is revoke this DVN's exemption — a breach of the
deployment invariant either way, and an immediate stop to our verification
wherever the protocol-200 fee is nonzero: in native mode `verifyPacket`
sends no value and cannot pay, and in `feeToken` mode the Relay's
`safeTransferFrom` fails on the DVN's absent allowance. Liveness pressure,
in other words, not an authenticity risk.

### Predecessor Relays

A `Relay` may carry an `oldRelay` and a cutover boundary
(`startingVotingRoundIdForInitialRewardEpochId`). Voting rounds **below**
that boundary are served by delegation to the predecessor, so a proof for
such a round verifies through code this DVN does not read directly.

We accept that rather than guarding it on-chain, on two grounds: the
predecessor is meant to answer to the same authority as its successor, so no
new trust root is introduced — nothing on-chain enforces that, and what "the
authority" even means differs by deployment form, below; and the verifier is
upgradeable, so the exposure is recoverable rather than permanent.
Steady-state traffic does not reach the branch either, since attestations are
bought as packets are sent — but packets in flight across a cutover do, and
so does anyone resubmitting a historical proof.

**What this accepts is a dependency on the predecessor's code and whatever
authority can change it** — not merely on old proofs. `verifyPacket` is
permissionless, so anyone may submit a pre-boundary proof, and a dishonest
predecessor could approve a fabricated leaf without any genuine historical
attestation existing.

What that authority *is* depends on the predecessor's deployment form, and
the two cases are different:

- **An immutable, directly deployed predecessor** — which is what Flare's
  first migration inherits — has no upgrade path at all. Its code cannot
  change, so the question is only whether the deployed runtime is the
  reviewed one; validate its code provenance and any embedded authority such
  as a signing-policy setter.
- **A UUPS predecessor** additionally carries an upgrade owner who can
  replace `verify` outright. Validate the implementation *and* that owner,
  and monitor it, since the Relay does not enforce that predecessor and
  successor share one.

Predecessors chain: a predecessor may itself delegate to an older Relay, so
these checks apply at every boundary, not just the nearest one. Flare is
already two deep today.

**An FDC-home Relay charges nothing — under the supported implementation,
for its whole life.** Setter mode rejects
`feeConfigs` at initialization, and `setProtocolFees` rejects later updates
because it is mirror-only, so no fee can ever be posted. Exemptions are
rejected there for the same reason, and would be pointless: there is no fee
to be exempt from. And a home Relay may still carry an `oldRelay`: what home
mode rules out is the fee, not the delegation branch itself. The branch
exists for the first transition from the currently deployed home Relay to
the new one — the only additional boundary currently planned; subsequent
Relay changes, on every chain, are planned as in-place upgrades, which
create no new `oldRelay` link and move no boundary.

**`verifyPacket` is non-payable and calls `relay.verify` with no value.** It
computes no fee and can carry none, so it cannot misprice a round and there
is no refund to strand. What replaces the old fee arithmetic is a single
deployment invariant: **whichever Relay serves the round must charge this
DVN zero.** Two independent mechanisms deliver that, and which one applies
depends on the Relay's role:

- **home** — the fee is zero by construction under the supported
  implementation, above and below any cutover boundary, so no exemption is
  needed or even accepted;
- **mirror** — the fee may be nonzero, and on chains without a spendable
  native token it may be charged in an owner-configured ERC-20 instead; in
  both modes the exemption is evaluated first, so it is what makes the call
  free.

**On every chain where a mirror Relay serves this DVN, we undertake to place
the DVN on that Relay's fee-exemption allowlist before it verifies there,
and to keep it there for as long as it does.** Free verification by this DVN
is a deliberate decision, not an accident of how a Relay happens to be
configured. Anyone may call `verifyPacket`, so the exemption serves every
caller; `verifyPacket` checks the claimed job before asking the Relay, so
the only proofs checked for free claim one of this DVN's jobs. The
exemption is accordingly a deployment precondition rather than a nicety: it
is asserted against the DVN's own address before a deployment is recorded,
and it stays set from then on.
[Deployment](../deployment.md) covers that check; [the operator
runbook](../operations.md) covers the one case that needs it set again, a
replacement mirror Relay. Paid Relay verification is not planned: the
contract cannot attach value, so if that policy ever changed, fee handling
would first have to be added through a separately audited DVN upgrade.

The mechanisms never overlap, and on the delegated path the zero charge is
encoded in the Relay itself: the successor forwards no native value,
unconditionally — it reads no fee at all — so **payment** safety rests on
nothing about legacy deployments. The updated Relay's code guarantees its
immediate link — only a home Relay may carry an `oldRelay`, itself
home-mode, and neither generation can hold a fee in home mode; the chain
beyond that link is reviewed deployment history. The one fail-closed case
in the supported topology is therefore a mirror whose exemption lapses
while its fee is nonzero, where `relay.verify` reverts. Authenticity is a
separate matter: it rests entirely on predecessor code provenance, as the
predecessor section above records.

## A DVN-satisfiable receive quorum concentrates all trust here

`commitVerification` counts votes against the OApp's **effective**
receive configuration. The test is functional: whenever a valid quorum can
be reached using this DVN's vote and no independent DVN's, any single
authenticity failure on our side commits an arbitrary inbound packet. That
covers this DVN as the only required DVN with no independent optional vote
also required, but equally an optional-only configuration
with threshold 1, or one where this DVN appears in both sets and the
remaining quorum is still satisfiable without anyone else. The failures:
a dishonest voter quorum, a compromised or upgraded `Relay`, a
compromised `setSrcConfigs`, or a malicious upgrade or allowlist entry on
the verifier - on the destination chain, or on the packet's source chain,
whose instance logs the job.

Adding a second DVN removes that concentration only if the effective
quorum actually requires the second vote. Whether the concentration is
acceptable is the integrating application's decision, and depends on what
its messages carry. This section exists so the decision is made
knowingly, not by default.

## What the contract does not trust

The contract never trusts data decoded off-chain. It reads the packet
header and payload hash from the FDC-attested `JobAssigned` event, so a
faulty off-chain decode can only cause a revert, never a false
verification. The
worker is a courier, not a trusted party — and `verifyPacket` is
permissionless, so anyone holding a valid proof can submit it.

One consequence is worth stating plainly: a vote lands at whatever depth the
submitted proof carries, bounded below only by this DVN's per-source floor
and, at commit, by the receiver's own `confirmations`. The send-side
`confirmations` an OApp pays for is not among them. `JobAssigned` logs it for
the worker, but `verifyPacket` deliberately does not enforce it: the logged
value is fixed at send, so one set too high would strand packets already sent
even after the OApp lowered it. It binds the worker as a service commitment;
the chain enforces the other two. See [the integration guide](./Integration.md).

## What a logged job stands for

The DVN proves its own `JobAssigned` log, not the Endpoint's `PacketSent`.
A source instance logs a job only inside the Endpoint send it describes:
`assignJob` asks the chain's `EndpointV2` for the send in progress and
requires the caller to be on its allowlist and to be the library the sending
OApp has selected for that destination, and the job's sender, destination,
header version and source chain to match. `SendUln302` assigns jobs only
from its endpoint-only `send`, passing the header and payload hash of the
packet whose bytes the Endpoint then emits in `PacketSent`. Both logs are
written inside the same send, so a send that reverts leaves neither, and
`verifyPacket` accepts only a transaction FDC reports as successful.

A verified job therefore stands for a real send by the OApp it names: the
Endpoint vouches for the sender and the destination, and the selected
library - the one the Endpoint's own log already trusts to build the packet
- vouches for the nonce, the receiver and the payload hash. Two
consequences:

- **No library can name a `sender` other than the OApp sending.** Any
  library registered on an Endpoint can build a packet naming any
  `sender`, including another OApp's trusted peer, but this DVN logs a job
  only for the OApp actually sending, through the library it selected, and
  only from a library on its allowlist, which is timelocked to extend. What
  remains is a selected library that is compromised or upgraded, forging
  the packets of the OApps that use it. The selection is read when
  `assignJob` runs, not when the send began: an OApp that changes it
  during its own send, from a refund callback say, can have another
  allowlisted library log a further job, but only for that send's sender
  and destination - its own packets, which it controls through its
  selection anyway. A change made earlier in the send, before this DVN is
  assigned (the library calls the executor first), fails the library
  already building the packet, and that send reverts: an OApp changes its
  library between sends.
  Removing a library stops new jobs but revokes none already logged: they
  stay provable, so containing a compromised library also takes
  `removeSrcConfigs` for its chain on every destination. That is
  containment, not revocation: re-adding the source re-admits every such
  job that can still be proven.
- **Every source instance is part of the trust surface.** Destinations
  vote for whatever a source instance logs, so a malicious upgrade or
  allowlist entry on one chain forges packets from that chain into every
  destination. Each chain's governance answers for the packets it sends as
  well as those it receives.

## Upgradeability is part of the trust model

The delay is not a veto. It lives in the mutable implementation, so an
upgrade that has already cleared the timelock could ship one without it.
That grants no new power — an implementation able to do that could already
forge verification — but it means the first malicious upgrade is the
decisive event, not the delay that precedes it.


Both of this repo's contracts are UUPS implementations behind ERC-1967
proxies — the proxy is the stable address. Verification authenticity
therefore trusts the dependencies above **and** governance's ability to
replace the verifier logic, on the destination and on every source chain — bounded to a governance-only, publicly
visible upgrade, delayed whenever a nonzero timelock duration is
configured. With a zero duration, an upgrade executes immediately.

Governance is a single non-renounceable owner role, transferred in one
atomic step. It is permanent in the sense that the role cannot be
renounced, not in the sense that the address cannot change.

The design tendency is that capability-expanding and trust-extending
actions wait while incident levers stay immediate — but the split has
deliberate exceptions in both directions, so read the modifier on the
function rather than the slogan:

| Immediate | Timelocked |
|---|---|
| `removeSrcConfigs`, `removeDstConfigs`, `removeMessageLibs` | `setSrcConfigs`, `setDstConfigs`, `addMessageLibs` |
| `pause` / `unpause`, role-gated | `setPriceFeed`, `setFeeLib`, `setReceiveUln302` |
| `cancelTimelockedCall` | `setVerifyGas`, `setRootRelayGas` |
| `transferOwnership`, `removeUnpausers` | `addPausers`, `removePausers`, `addUnpausers` |
| | `withdrawFee`, `upgradeToAndCall`, `setTimelockDuration` |

Two asymmetries worth understanding. **Pauser removal is timelocked** even
though it withdraws capability, because under an owner-key compromise that
delay is what keeps the circuit breaker alive long enough for a pauser to
use it. **Unpauser removal is immediate** for the mirror-image reason:
abusing it can only keep the system paused — an outcome the owner can
already force through the immediate removal levers — while delaying it
would leave a compromised unpauser able to undo every pause for the whole
timelock window, exactly when halting the system matters most.

**`setPriceFeed` waits in both directions**, including its zero. Installing
a feed points every quote at a contract nobody here can verify, which is the
same trust extension as replacing the fee lib. The cost is that clearing it
is no longer an incident lever: the immediate send-side stops are
`removeDstConfigs` for one route and `removeMessageLibs` for the whole
chain, and the fastest halt remains `pause`, which stops verification and
sales together on the instance it is called on.

## Dependencies assumed honest or correct

| Dependency | Assumed | Recovery if wrong |
|---|---|---|
| Flare signing-policy voter set | weight above the policy threshold is honest | none on-chain |
| FDC attestation providers | correct source reads | none on-chain |
| `Relay` implementation and its per-chain upgrade owner | runs the intended code; owner honest | redeploy, reconfigure consumers |
| `Relay` initialization, mirror mode | correct genesis policy, source chain id, schedule, window | redeploy, reconfigure |
| Signing-policy setter, home mode | installs well-formed policies | none on-chain |
| Root relayer, mirror mode | keeps relaying — **liveness only** | anyone may relay |
| `EndpointV2` on each source chain | reports the send in progress and each OApp's selected send library | none on-chain |
| The selected, allowlisted send library on each source chain (`SendUln302`) | the true nonce, receiver and payload hash of the send in progress | `removeMessageLibs` stops new jobs; jobs already logged stay provable while any destination accepts that chain - including after it is re-added - and votes already stored stand |
| LayerZero `PriceFeed` — approved updaters | pushed prices are sane | `setPriceFeed`, timelocked |
| LayerZero `PriceFeed` — owner and upgrade authority | denominator, fee model, compression and updater membership are honest — and the prices too, since the owner always passes the updater check, whether or not the mapping lists it | `setPriceFeed`, timelocked |
| Predecessor `Relay` chain, where one exists | each link's code is the reviewed one, and any upgrade authority is honest | none on-chain; verify at onboarding |
| `Relay` owner, on mirrors | fee, `feeToken`, exemption and collector not set to block us | only that owner can correct it, after its timelock; `removeMessageLibs` halts new exposure meanwhile, but restores nothing already sent |
| Governance keys | not compromised | none |

Pricing is the one place where a wrong value is bounded rather than
fatal, and only partly: quotes fail closed on the *detectable* faults — a
zero gas quote, a zero USD price, an unpriced destination — while a stale
but nonzero price passes unnoticed, because none of these inputs carries
a timestamp. See [the fee model](./FeeModel.md).
