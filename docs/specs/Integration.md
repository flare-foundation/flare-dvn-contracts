# Integration guide

For OApp developers adding this DVN to a LayerZero security stack. Read
[the trust model](./TrustModel.md) first — it is what should decide
whether you list this DVN at all.

## Adding it

The DVN is an ordinary LayerZero DVN: put its address in your
`UlnConfig`'s `requiredDVNs` (or `optionalDVNs`) for the routes you want
it to verify, on the **destination** chain's receive configuration, and
in your send configuration on the source chain. Both are needed: what the
DVN proves is the job it logs when your send assigns it one, so it cannot
verify a packet it was not assigned.

**Nothing is deployed to production yet**, so there is no published
address to configure. By design the DVN proxy goes through a CREATE3
factory, so once activated it will hold one address across each mesh —
one for Flare and the mainnets, another for Coston2 and the testnets.
Deployed addresses are recorded per network in
`deployment/deploys/<network>.json`.

Note what it means if your **effective** receive configuration admits a valid
quorum using this DVN's vote and no independent DVN's — whether that is this
DVN as the only required one with no independent optional vote also
required, an optional-only set with threshold 1, or an overlap that still
resolves to us alone. Any one authenticity failure on our side is then
enough to commit an arbitrary inbound packet. A second DVN removes that
concentration only if the quorum actually requires its vote. Whether the
concentration is acceptable is your call — see [the trust
model](./TrustModel.md) for exactly what you would be concentrating.

## What your quote will do

`getFee` is permissionless, so `endpoint.quote(...)` works before you
send anything. Two behaviors differ from a typical DVN and are worth
knowing before you debug a revert:

- **An unconfigured destination reverts** (`UnknownDst`) rather
  than quoting zero. If a route is not priced, you find out at quote
  time.
- **Per-DVN options are rejected** (`UnsupportedOptions`) rather than
  ignored. Options are routed per DVN index, so a correct OApp targeting
  another DVN leaves our slice empty. A non-empty slice is either an
  addressing mistake or an option deliberately aimed at this DVN that it
  does not support; both revert, because swallowing the first would mean
  the DVN you meant to instruct never got the instruction.

Detectably missing or zero pricing inputs revert. A stale or inaccurate
**nonzero** PriceFeed value is not detectable on-chain and can still
misprice a quote — see [the fee model](./FeeModel.md) for the full list
and what the operator monitors instead.

## Confirmations

Set `confirmations` in your `UlnConfig` as you would for any DVN, with
one hard ceiling: **65,535**. FDC's confirmation field is a `uint16`, so
a requirement above that cannot be proven and both entry points reject it
(`ConfirmationsExceedFdcMax`). An OApp needing deeper confirmations than
that is not misconfigured, just incompatible with an FDC-backed DVN. A proof
can also be requested only while the source transaction is within the
history limit FDC sets for its chain, which it checks against the
transaction's timestamp (the attestation's `lowestUsedTimestamp`), so the
effective ceiling is whichever comes first; on the chains this DVN supports
today, that is the 65,535.

Note that **two** confirmation values are yours, on different chains, and
they are honored by different things. The `confirmations` in your *send*-side
config is passed to the DVN with the job and is what you pay for; the one in
your *receive*-side config is what the commit is checked against. Our worker
proves the greatest of those two and this DVN's own per-source floor, so a
deep send-side value is not served by a shallower destination requirement.
The one exception is a send-side value your transaction cannot reach within
FDC's history limit: the worker alerts its operator and proves the greater
of the other two, if the transaction can reach it. Nor does a value below that floor speed this DVN up: it
never votes below it, so where your quorum needs its vote, your packets wait
at least that long.

Only two of those three are enforced on-chain, though: this DVN's per-source
floor, at verification, and your receive-side value, at commit. Your
send-side value is logged with the job and proven, but deliberately not
enforced, so it is a service commitment by the worker, not something the
contracts hold anyone to. `verifyPacket`
is permissionless, so a third party submitting a shallower proof can have
your packet committed at any depth that meets this DVN's floor and your
receive config. **If you
need an enforceable delay, put it in your receive-side `confirmations`.**

Resolve the receive value through the effective configuration rather than
a raw stored one — a zero there means "inherit the default", not zero.

If you raise your **receive-side** `confirmations`, an existing weaker vote
stays stored but stops satisfying the new configuration until a stronger
proof overwrites it — so raising the value mid-flight delays those packets
rather than committing them at the old depth. Raising the send-side value
reaches only jobs assigned after the change; it cannot strengthen a vote
already stored.

## Changing your configuration mid-flight

You may change your receive library and ULN config at any time, and the
worker resolves your **current effective** configuration before buying
each proof. Two consequences:

- A route must resolve to the supported `ReceiveUln302`. The Endpoint
  accepts your current receive library *or* a previous one still inside a
  nonzero, unexpired timeout — so a migration that sets a grace period
  leaves both valid, and if this DVN's configured `ReceiveUln302` is the
  grace library, its votes still commit under **that** library's ULN
  config. With `gracePeriod` zero, or once the timeout expires, the old
  library stops being accepted immediately.
- Removing this DVN from `requiredDVNs` does not retract votes already
  stored; they simply stop being required.

## What happens when things go wrong

- **Paused.** A pauser halts every service entry point on an instance:
  `verifyPacket`, `getFee`, `assignJob` and the `needsVerification` probe.
  So your `quote()` and `send()` through that chain revert while it is
  paused, as does inbound verification on it. The intended procedure
  applies the pause to every instance in the mesh, so treat it as the
  whole DVN being unavailable
  rather than one direction of one chain.
- **A route is unpriced or a price input breaks.** Your `quote()` and
  `send()` revert. This is deliberate: a send that cannot be verified
  economically is worse than a send that fails immediately.
- **A proof cannot be produced yet.** The packet stays uncommitted. There
  is no expiry and no refund path: the DVN fee accrues at send time and is
  not escrowed against later delivery.

LayerZero packet state itself has no deadline, but "delayed" does not
always mean "eventually delivered". A late verification can become
impossible or pointless if a signed root misses the Relay's finalization
cutoff, if the FDC request window or proof availability lapses, if you
skip or burn the nonce, if the valid receive library or config changes, or
if another commit advances the packet first. The
[message lifecycle](./MessageLifecycle.md) sets out those limits.

## Probing verification state

`needsVerification(headerHash, payloadHash, confirmations)` reports
whether **this DVN's own vote** is absent or below that depth. It is the
probe the worker gates on, but it is not a job-status oracle: it reads
only this DVN's cell in `ReceiveUln302`. A commit clears that cell only if
the configuration it resolved includes this DVN, so after a commit the
probe may read either way, and it says nothing about source
configuration, root availability, or where the packet stands in the
Endpoint's lifecycle. While the DVN is paused the probe reverts rather
than answering, so a paused chain reads as a hard stop, not as a packet
needing work.

## Route-readiness checklist

Send and receive configurations are independent, on different chains, and
both have to be right before a route works. Walk this once per pathway.

**Your ULN config (both sides).**

- `requiredDVNs` and `optionalDVNs` are **sorted ascending with no
  duplicates**; the same address may appear in both lists. The sort check
  starts from the zero address, so a zero entry is rejected as *unsorted*.
- Each list is at most **127** entries, and a *literal* count matches its
  array length.
- **Sentinels are easy to get wrong.** A count of `0` means *inherit the
  chain default*, not "none" — to override a default to genuinely none you
  pass `255` (`NIL_DVN_COUNT`). Both sentinel values require an **empty**
  array, so "count matches length" applies only to literal counts. Likewise
  `confirmations = 0` inherits the default, and a literal zero is encoded as
  `type(uint64).max` (`NIL_CONFIRMATIONS`). Setting zero to mean "no optional
  DVNs" inherits whatever optional configuration the chain default has —
  which may be a quorum you then pay for, or may be nothing at all.
- At least one of `requiredDVNCount` and `optionalDVNThreshold` must be
  nonzero **after** default resolution — a config selecting no DVNs at all
  is rejected. Your own stored config may leave both at zero, since that
  inherits the chain default; it is the resolved result that is checked.
- `optionalDVNThreshold` pairs with the count: a **literal** optional count
  requires a threshold in `[1, count]`, while both sentinel counts (`0` and
  `255`) require a threshold of `0`.
- The **65,535 ceiling applies to the resolved confirmations** this DVN is
  asked for — not blindly to every raw `UlnConfig` value, since the
  literal-zero sentinel is itself `type(uint64).max`.

**Source side.**

- This DVN's fee lib prices your destination — otherwise `getFee` reverts.
- Your send library is on this DVN's message-library allowlist and
  assigns jobs from inside `EndpointV2.send`, as `SendUln302` does, or
  `assignJob` reverts.
- Remember every optional DVN is still quoted and paid, and **one
  reverting DVN fails the entire `quote()`/`send()`**, not just its own
  share.

**Destination side.**

- This DVN's `srcConfigs` includes your source chain, or nothing will
  be verified.
- The route resolves to this DVN's configured `ReceiveUln302`, as either
  the current or an unexpired grace library. That pointer is **one value
  for the whole chain**, not per route: governance can move it (timelocked)
  when LayerZero migrates the chain's library, but it cannot follow your
  private migration without moving everyone else's votes too. If you move
  to a library this DVN is not configured for, its votes stop counting for
  you — and the ones already cast stay in the old library.

## Message size

This DVN adds no limit of its own. Its proof carries the packet header and
payload hash, not the message or the options, so neither changes the fee or
whether a packet can be verified. LayerZero's `maxMessageSize` still
applies.

## Interfaces

The public surface is
[`IFdcVerifierDVN`](../../contracts/userInterfaces/IFdcVerifierDVN.sol)
and
[`IFdcDVNFeeLib`](../../contracts/userInterfaces/IFdcDVNFeeLib.sol) —
see [the API reference](./ApiReference.md).
