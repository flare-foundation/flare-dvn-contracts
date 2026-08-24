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

**Both modes are UUPS proxies whose upgrade is authorized by a plain
owner check, with no delay enforced by the `Relay` itself.** That
per-chain owner — Flare governance on Flare, a designated multisig
elsewhere — can replace `verify` and therefore forge or reject proofs. It
is the most powerful role in this trust model, and it is distinct from
the `Relay`'s cross-chain Safe governance, which can neither upgrade the
`Relay` nor install a root. Safe's reach is narrower still and differs by
mode: protocol fees and the fee collector are Safe-governed **on mirrors
only** (ignored in home mode), while fee-exemption updates apply in both. A
compromised Safe quorum cannot forge a verification. On a mirror it can
raise the fee or revoke this DVN's exemption — which makes verification
cost more, and breaks calls that were built against the previous value until
the caller adapts, but does not block a caller willing to pay. Pointing fee
collection at a reverting address does block paid verification outright.
Economic and liveness pressure, in other words, not an authenticity risk.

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

**On an FDC-home Relay the fee mismatch cannot arise.** Setter mode rejects
`feeConfigs` at initialization and ignores Safe-governed fee updates
afterwards, so its verification fee is permanently zero and our DVN reads
zero from it by construction. Note the precise scope: initial fee exemptions
are rejected too, but Safe governance *can* set exemption state later in
either mode — it is simply irrelevant at home, where the fee is zero
regardless. And a home Relay may still carry an `oldRelay`: what home mode
rules out is the fee mismatch, not the delegation branch itself.

Elsewhere, whether a below-boundary call succeeds or reverts depends on our
fee at the configured Relay **equalling the predecessor's posted fee**,
because `effectiveRelayFee()` is round-blind: it always reads the
**configured** Relay, while the delegation branch forwards exactly
`oldRelay.protocolFeeInWei` and honors no exemption there. Either direction
breaks — `RefundFailed` when ours is higher, since the surplus is refunded to
this DVN, which has no payable receive path; `TooLowFee` when ours is lower,
which includes being exempt while the predecessor posts a nonzero fee.
Getting this right is an onboarding and migration check, worked through in
[the operator runbook](../operations.md). Note the mismatch exists only on
the delegation branch: above the boundary both sides evaluate the same
expression against the same Relay, so nothing is ever refunded to us.

Two ways to close it if a deployment ever needs to: a voting-round floor in
`verifyPacket`, which also removes the predecessor from the trust surface
entirely, or a round-aware fee read mirroring the Relay's own branch.
Adding a payable receive path is *not* equivalent — it would fix only the
overpayment direction, and would strand the refunded value, since nothing
sweeps this contract's own balance. Neither is built today.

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
compromised `setSrcConfigs`, or a malicious upgrade of the verifier.

Adding a second DVN removes that concentration only if the effective
quorum actually requires the second vote. Whether the concentration is
acceptable is the integrating application's decision, and depends on what
its messages carry. This section exists so the decision is made
knowingly, not by default.

## What the contract does not trust

The contract never trusts data decoded off-chain. It re-derives the
packet header and payload hash from the FDC-attested event, so a faulty
off-chain decode can only cause a revert, never a false verification. The
worker is a courier, not a trusted party — and `verifyPacket` is
permissionless, so anyone holding a valid proof can submit it.

One consequence is worth stating plainly: a vote lands at whatever depth the
submitted proof carries, bounded below only by this DVN's per-source floor
and, at commit, by the receiver's own `confirmations`. The send-side
`confirmations` an OApp pays for is not among them — it is source-chain
calldata, absent from the attested log, so no destination-chain check can
reach it. It binds the worker as a service commitment; the chain enforces the
other two. See [the integration guide](./Integration.md).

## Accepted risk: the source send library defines a packet's `sender`

`EndpointV2` emits `PacketSent(encodedPayload, options, sendLibrary)`
with `encodedPayload` taken verbatim from whichever send library the
*sending* application is configured to use; the Endpoint does not check
that those bytes match the packet it asked the library to build. A
library registered on that Endpoint can therefore emit a header naming
any `sender` — including another OApp's trusted peer — for a message that
OApp never sent. The log is genuine, FDC attests it honestly, and this
verifier votes for it. A victim OApp cannot prevent this by
configuration, because the attacker routes through their own application
and their own library.

The precondition is not attacker-controlled: LayerZero's Endpoint owner
must register a malicious library, or an already-registered one must be
compromised.

**This is accepted rather than fixed.** An Endpoint-owner compromise
opens cheaper doors than this one — swapping a destination's default
receive library bypasses DVNs entirely for OApps on default configs — and
the available mitigation carries a liveness risk likelier than the attack
it prevents. That mitigation, for the record: the third event field is
written by the Endpoint rather than by the library, so the expected
library address could be pinned per source chain and checked during
verification. It is address pinning rather than a complete fix — it
blocks a *different* registered library, but not compromise or upgrade of
the pinned library itself. Its costs are that a stale pin after a
LayerZero library migration takes that route down for the length of the
governance timelock, and that OApps using a non-default send library
would stop verifying.

For context, LayerZero's own reference DVN performs no on-chain source
verification at all — its `execute()` checks a signer quorum over
arbitrary calldata — so it could not make this check even in principle.
That is an observation about that one implementation; we have not surveyed
what every DVN in the ecosystem does.

## Upgradeability is part of the trust model

Both of this repo's contracts are UUPS implementations behind ERC-1967
proxies — the proxy is the stable address. Verification authenticity
therefore trusts the dependencies above **and** governance's ability to
replace the verifier logic — bounded to a governance-only, publicly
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
| LayerZero `EndpointV2` and its owner | libraries registered honestly | see accepted risk above |
| LayerZero `PriceFeed` — approved updaters | pushed prices are sane | `setPriceFeed`, timelocked |
| LayerZero `PriceFeed` — owner and upgrade authority | denominator, fee model, compression and updater membership are honest — and the prices too, since the owner always passes the updater check, whether or not the mapping lists it | `setPriceFeed`, timelocked |
| Predecessor `Relay` chain, where one exists | each link's code is the reviewed one, and any upgrade authority is honest | none on-chain; verify at onboarding |
| `Relay` Safe governance, on mirrors | fee, exemption and collector not set to block us | only the Safe can correct it; `removeMessageLibs` halts new exposure meanwhile, but restores nothing already sent |
| Governance keys | not compromised | none |

Pricing is the one place where a wrong value is bounded rather than
fatal, and only partly: quotes fail closed on the *detectable* faults — a
zero gas quote, a zero USD price, an unpriced destination — while a stale
but nonzero price passes unnoticed, because none of these inputs carries
a timestamp. See [the fee model](./FeeModel.md).
