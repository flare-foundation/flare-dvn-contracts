# Message lifecycle & economics (LayerZero V2 + FDC DVN)

End-to-end life of one cross-chain message, from `send` on the source chain to
execution on the destination — including where the DVN fee is charged, accrued,
and withdrawn, and how a committed packet can be recovered (`nilify`). The
*pricing model* (how the fee amount is computed) is out of scope; this doc
stays model-agnostic.

Companion to [Architecture](./Architecture.md) and [the trust
model](./TrustModel.md). Contracts are named by function; LayerZero line
numbers are from `lz-evm-messagelib-v2` / `lz-evm-protocol-v2` **3.0.159**
(this repo's Soldeer pin). Our contracts live in
`contracts/dvn/implementation/`.

## Actors

| Contract / actor | Role | Runs on |
|---|---|---|
| OApp (e.g. OFT) | sends/receives app messages | every chain |
| `EndpointV2` | LayerZero entry point (payable `send`, emits `PacketSent`, `lzReceive`, recovery) | every chain |
| `SendUln302` (`SendLibBaseE2` + `SendUlnBase`) | send library: prices + accrues worker fees | source |
| `ReceiveUln302` (`ReceiveUlnBase`) | receive library: tallies DVN votes, commits | destination |
| **`FdcVerifierDVN`** | send: `getFee`/`assignJob`, which logs `JobAssigned`; receive: `verifyPacket`. One per stack, both roles | every chain |
| Executor | calls `lzReceive` to deliver | destination |
| DVN worker | watches `JobAssigned`, gets an FDC proof of it, calls `verifyPacket` | off-chain |
| FDC / `Relay` | Flare attestation + Merkle root (native or relayed mirror) | Flare / destination |

Everything hinges on one asymmetry: **the DVN is paid on the source chain at
send time, but spends its gas on the destination chain at verify time** — two
chains, two tokens, two moments. This doc covers *where* the fee is charged,
accrued, and withdrawn across that gap — not how the DVN prices it.

---

## The LayerZero contract stack

An OApp only ever calls the **endpoint**; the endpoint delegates verification
and pricing to **message libraries** the OApp has configured, which in turn
depend on off-chain **workers** (DVNs + an executor). By composition:

```
EndpointV2  (per chain — the only contract OApps call directly)
  is MessagingChannel    inbound/outbound nonces, inboundPayloadHash,
  │                       recovery: skip / nilify / burn / clear
  is MessageLibManager    per-OApp lib registry + config:
  │                       setSendLibrary / setReceiveLibrary / setConfig
  is MessagingComposer    lzCompose (out of scope here)
  is MessagingContext     transient send context

Message libraries (pluggable per OApp + pathway; "302" = the ULN302 version):
  SendUln302     is SendLibBase       fees[worker] ledger, treasury, withdrawFee
  │              is SendLibBaseE2      endpoint glue: send / quote / _payWorkers
  │              is SendUlnBase        ULN fan-out: _assignJobs / _quoteDVNs
  ReceiveUln302  is ReceiveLibBaseE2   endpoint glue
  │              is ReceiveUlnBase     hashLookup vote table, verify,
  │                                    commitVerification, _checkVerifiable
```

**`EndpointV2`** — one per chain, the hub. OApps call `send` here; delivery
runs the other way, with the executor (or any caller) invoking the Endpoint's
`lzReceive`, which then calls the receiving OApp. It owns the
message-channel state (nonces + committed payload hashes) via
`MessagingChannel`, and records which message library each OApp uses via
`MessageLibManager`. It does **not** validate DVN proofs or quorum — that lives
in the library — but it does validate the committing receive library
(`isValidReceiveLibrary`) and the packet lifecycle (nonces, payload hashes).

**Message libraries** — deliberately pluggable. `SendUln302`/`ReceiveUln302`
are the **ULN** (Ultra Light Node) libraries: the model where external DVNs
attest to a packet and a configured quorum commits it. An OApp can run
different libraries per pathway; this DVN targets ULN302. The base split:
- `SendLibBase` — the per-worker `fees` ledger + treasury + `withdrawFee`.
- `SendLibBaseE2` — the `EndpointV2`-facing `send`/`quote`/`_payWorkers`.
- `SendUlnBase` — the ULN-specific fan-out over the OApp's DVN set.
- `ReceiveLibBaseE2` — the `EndpointV2`-facing receive glue.
- `ReceiveUlnBase` — the `hashLookup` vote table and the `verify` /
  `commitVerification` / `_checkVerifiable` logic.

**`UlnConfig`** — the OApp's **security stack**, stored per (OApp, remote EID),
set via `endpoint.setConfig`:
```solidity
struct UlnConfig {
    uint64    confirmations;        // source confirmations a DVN vote must attest
    uint8     requiredDVNCount;
    uint8     optionalDVNCount;
    uint8     optionalDVNThreshold; // how many optional DVNs must verify
    address[] requiredDVNs;         // ALL must verify
    address[] optionalDVNs;         // >= threshold must verify
}
```
This is LayerZero's "X-of-Y-of-N" model — with one important subtlety: there
are
**two independent `UlnConfig`s per pathway**. The source `SendUln302`'s config
determines which DVNs are assigned and paid at send; the destination
`ReceiveUln302`'s config — resolved **at commit time**, nothing is frozen into
the packet — determines which votes count. The executor is configured through a
separate send-side `ExecutorConfig` (config type 1; ULN is type 2), not as part
of `UlnConfig`. The `required`/`optional` lists may legally overlap — an
overlapping DVN is assigned and paid **twice** while a single stored vote
satisfies both roles — so operators should keep the sets disjoint. Also note
three distinct confirmation values that are not automatically equal: the
send-side `confirmations` passed to `getFee`/`assignJob`, the floor this DVN
enforces on its FDC proofs (`SrcConfig.requiredConfirmations`), and the
destination `confirmations` each vote must meet at commit. **Our DVN
participates only if the OApp's *effective* config includes it** in
`requiredDVNs` or `optionalDVNs` — which may come from the chain's default
config rather than from anything the OApp set explicitly. The two sides are
separately decisive: the source-side effective config is what assigns and
pays this DVN, the destination-side one at commit time is what makes its
vote count. Either can include it without the other, but a vote needs
a job: this DVN proves only packets whose send side assigned it.

**Workers** — off-chain actors the libraries pay and wait on. DVNs and the
executor are priced the same way (`getFee`/`assignJob`, accrued to
`fees[worker]`); the treasury is charged differently:
- **DVN** (our `FdcVerifierDVN`) — verifies; on receive it votes via
  `ReceiveUln302.verify`.
- **Executor** — delivers; on receive it calls `EndpointV2.lzReceive` (which is
  itself permissionless — the paid executor is the normal caller, not a gate).
- **Treasury** — the LayerZero protocol fee; charged via its own `payFee` hook
  (not `assignJob`). A native treasury fee accrues to `fees[treasury]` like a
  worker's; one paid in LZ token does not, and leaves through the treasury-only
  `withdrawLzTokenFee` instead.

**Packet & encoding** — a message is a `Packet`:
```solidity
struct Packet { uint64 nonce; uint32 srcEid; address sender; uint32 dstEid;
                bytes32 receiver; bytes32 guid; bytes message; }
```
`PacketV1Codec` encodes it as
`encodedPayload = header (81 bytes) ++ guid (32 bytes) ++ message`,
where the header is `version(1) | nonce | srcEid | sender | dstEid | receiver`
and the guid is `keccak256(nonce, path)`. `PacketSent` carries this whole;
`SendUlnBase` hands every DVN it assigns the header and the payload
hash `keccak256(guid ++ message)`, never the message itself; our DVN logs
and proves those two and the job's confirmations.
The ULN keys `hashLookup` on `keccak256(header)` and that payload hash — the
guid is part of the hashed payload.

**Wiring (who configures what)** — before any traffic, the OApp registers its
stack on the endpoint: `setSendLibrary(oapp, dstEid, SendUln302)`,
`setReceiveLibrary(oapp, srcEid, ReceiveUln302, gracePeriod)`, and
`setConfig(...)` per
library — a send-side `UlnConfig` + `ExecutorConfig` on `SendUln302`, and a
separate receive-side `UlnConfig` on `ReceiveUln302`. Unset values fall back to
the chain's defaults.

---

## Part 1 — Send (source chain)

### 1a. Quote (read-only, no money)

The caller discovers the fee with a single `EndpointV2.quote(params, sender)`
(`EndpointV2.sol:55`, `view`). One call fans out to every configured worker:

```
EndpointV2.quote
  └─ SendUln302.quote → SendLibBaseE2._quote                     SendLibBaseE2.sol:89/94
       ├─ DVN fees: SendUlnBase._quoteDVNs → _getFees            SendUlnBase.sol:90/110
       │    └─ for each DVN in the OApp's UlnConfig (required + optional):
       │         ILayerZeroDVN(dvn).getFee(...)  → the DVN returns its fee   SendUlnBase.sol:126
       ├─ + executor fee
       └─ + treasury fee
  ⟵ MessagingFee { nativeFee, lzTokenFee }
```

Notes:
- In the quote/send flow you **never call individual DVNs** — the library loops
  the OApp's DVN set and returns the sum. Nothing forces `quote` and `send`
  to carry the same `options`, but a quote only predicts the send when they
  do (options carry executor *and* per-DVN options, so they affect both
  fees).
- `getFee` is permissionless, but `assignJob` is restricted to allowlisted
  message libraries — a quote can succeed and the later `send` still revert if
  the OApp's send library is not on this DVN's allowlist.
- You pay **every** configured DVN, required *and* all optional. The
  `optionalDVNThreshold` only governs how many must *verify* at commit; it does
  not reduce what you pay.
- `getFee` reads live prices, so a quote can drift from the eventual charge
  (Part 5). No leg is staleness-bounded: every `PriceFeed` value carries no
  timestamp and `setPrice`/`setNativeTokenPriceUSD` emit no event, so a
  stale-but-nonzero price passes every guard and under-quotes silently. Only a
  *zero* is caught (`InvalidGasQuote`, `InvalidSrcUsdPrice`). You *can* get a
  mispriced quote — that risk is monitored off-chain, not prevented on-chain.

### 1b. Send (payable — money enters)

```
OApp → EndpointV2.send{value: fee}(params, _refundAddress)       EndpointV2.sol:83 (payable)
  └─ SendUln302.send → SendLibBaseE2.send  (onlyEndpoint, NOT payable)   SendLibBaseE2.sol:41
       └─ _payWorkers                                            SendLibBaseE2.sol:111
            └─ SendUlnBase._assignJobs                           SendUlnBase.sol:58
                 └─ for each DVN: ILayerZeroDVN(dvn).assignJob(...)   SendUlnBase.sol:81
                      ours checks the Endpoint's send context, then
                      logs JobAssigned(header, payloadHash, confirmations)
                      fee = returned;  _fees[dvn] += fee              SendUlnBase.sol:83
  ⟵ MessagingFee (the AUTHORITATIVE fee), then EndpointV2 enforces the supplied value
```

Key facts:
- **In the source send flow, only `EndpointV2.send` receives value.** The
  library-level `send` is `onlyEndpoint` and *returns* the fee; the endpoint
  holds the native and, after `send`, transfers the entire required native
  fee — the workers' share and the native treasury fee alike — to
  `SendUln302`, backing its `fees` ledger.
- Our `assignJob` is declared `payable` (interface requirement) but is called
  **with no value** and **rejects any `msg.value`** (`NonZeroValue`). The fee
  is only *returned and booked* — no native reaches the DVN here.
- The DVN's fee is credited to `mapping(address worker => uint256) public fees`
  (`SendLibBase.sol:43`) inside the send library — **accrued, not yet
  received.**
- Our `assignJob` logs `JobAssigned(packetHeader, payloadHash,
  confirmations)` — the event the DVN later proves via FDC. `confirmations`
  is the job's, from the sender's send-side ULN config.
  `SendUlnBase._payDVNs` computes the header and payload hash from the
  packet whose bytes `EndpointV2` then emits in `PacketSent(encodedPayload,
  options, sendLibrary)` within the same send, so a send that reverts
  leaves neither log. `PacketSent` also carries the message and the options;
  `JobAssigned` carries neither, so a proof of it alone, without the
  transaction's input, is the same size for every packet at a given Merkle
  depth.

### 1c. Too much / too little supplied

After computing the real fee, `send` checks `msg.value`:

- **Too little** → `_assertMessagingFee` reverts `LZ_InsufficientFee(required,
  supplied, …)` (`EndpointV2.sol:305/311`); the whole tx reverts, nothing
  accrues. The error carries the required amount (so `send{value:0}` is a valid
  on-chain fee probe).
- **Too much** → `_payNative` (`EndpointV2.sol:269`) sends exactly `required`
  to the library and refunds `supplied - required` to `_refundAddress`
  (`:281`). A `_refundAddress` that reverts on receiving native bricks the
  send.
- **Exact** → no refund branch.

*Money so far: the DVN's fee sits in `SendUln302.fees[dvn]` on the source
chain.*

---

## Part 2 — Off-chain (worker + FDC)

1. The worker sees this DVN's `JobAssigned` on the source chain.
2. It requests a Flare **FDC `EVMTransaction`** attestation of that
   transaction, listing that one log and with `provideInput` false, so the
   proof carries neither the transaction's calldata nor its other logs. Once the voting round finalizes, the signing-policy voter
   quorum has signed the round root and the worker pulls the attestation +
   Merkle proof from the DA layer.
3. The root is available on the destination chain's `Relay`. The distinction
   that matters is the Relay's mode, not the chain's family: a **setter/home**
   Relay (`signingPolicySetter` set) holds roots natively, while every other
   deployment is a **mirror** that roots must be relayed onto — including on a
   Flare-family chain that is not the mesh's FDC home.

---

## Part 3 — Receive (destination chain)

### 3a. `verifyPacket` — cast this DVN's vote

`FdcVerifierDVN.verifyPacket(proof)` — **permissionless** and **non-payable**
(anyone with a valid proof may call; `whenNotPaused` is the only gate):
1. Validate the attestation shape and decode the job: exactly one requested
   and returned event, successful transaction, non-removed `JobAssigned` log
   with the right signature, an 81-byte header, supported version, and
   destination EID == this chain. The payload hash is taken as logged.
2. Check the **source config** (`fdcSourceId`, `srcDvn` == the
   `JobAssigned` emitter, `requiredConfirmations` floor).
3. `relay.verify(FDC_PROTOCOL_ID=200, votingRound, leaf, merkleProof)` with
   **no value** — proves the attestation against the FDC root. Unrelated
   attestations are rejected before this fee-exempt call. The DVN computes
   no fee and carries none: every supported deployment charges it nothing
   for protocol 200, so verification costs the caller only gas. If a mirror
   loses its exemption while requiring a nonzero fee, it rejects the
   zero-value call and the whole verification fails closed. If anything
   later reverts, so does this call (the gas is still spent).
4. **No-downgrade guard** on the live vote, then forward:
   `ReceiveUln302.verify(header, payloadHash, provenConfirmations)` and emit
   `Verified`.

Standing trust assumption: the job's nonce, receiver and payload hash are
only as true as the send library the OApp selected. Its sender and
destination are the Endpoint's: a source instance logs `JobAssigned` only
inside `EndpointV2.send`, for the sending OApp, from that OApp's selected
library, which must also be on the allowlist. See the trust model for what
that admits.

The vote lands in a triple-nested mapping (`ReceiveUlnBase.sol:18`):

```solidity
struct Verification { bool submitted; uint64 confirmations; }
mapping(bytes32 headerHash =>
  mapping(bytes32 payloadHash =>
    mapping(address dvn => Verification))) public hashLookup;

// _verify (ReceiveUlnBase.sol:44), msg.sender == the calling DVN:
hashLookup[keccak256(header)][payloadHash][msg.sender] = Verification(true, confirmations);
```

All DVNs write the **same** mapping but into **different cells** (keyed by
their own address) — no collision. For one packet `(H, P)`:

```
hashLookup[H][P][FdcVerifierDVN] = { true, 15 }   ← our vote
hashLookup[H][P][DVN_B]          = { true, 20 }
hashLookup[H][P][DVN_C]          = { false, 0 }   ← not voted yet
```

Our no-downgrade guard reads our own cell first (because `verify` *overwrites*
it) and requires `provenConfirmations > stored`, so a resubmit only ever
strengthens the vote.

### Proving deep enough

A source config's `requiredConfirmations` is a security floor. Before
buying each proof, the worker must resolve the receiver's
**current effective** receive library and ULN config (OApps can change them at
any time), determine whether the supported `ReceiveUln302` is the route's
current *or* an unexpired grace library - the Endpoint accepts either, and the
vote commits under whichever library it goes through, so read the ULN config
from that library - and prove at least the **greatest of three** values: the
`confirmations` assigned with the job on the source chain (logged in
`JobAssigned`, from the *sender's* send-side ULN config at send time), this
DVN's source-config floor, and the receiver's current effective receive-ULN
`confirmations`. Proving only the destination's requirement would commit a
packet at less depth than the sender paid for. One value can leave that
target: a sender's value the source transaction cannot reach while FDC can
still attest it is reported to the operator and dropped, leaving the greater
of the other two. Gate `needsVerification` on the target that remains, the
one the proof will carry; probing at a dropped one buys a proof the DVN then
rejects as `AlreadyVerified`. If what remains is itself out of reach, this
DVN cannot cast a vote that counts: report it rather than buy a proof.
Note what that maximum is and is not: the chain enforces the last
two — the source floor in `verifyPacket`, the receiver's value at commit —
while the send-side value, though logged and proven, is deliberately not
enforced, so it binds this worker and nothing else. `verifyPacket` is
permissionless, so a third party can submit a shallower proof and have the
packet committed at any depth that meets this DVN's floor and the receive
config. The deploy-time warning checks only
the chain's default ULN config; onboarding checks do not replace this job-time
read. Requirements above 65,535 cannot be proven (FDC's field is `uint16`).
Both entry points reject them (`ConfirmationsExceedFdcMax`): the send side for
the sender's own demand, and `needsVerification` for the receiver's — the two
configs are independent and live on different chains, so neither check covers
the other.

### 3b. `commitVerification` — check the quorum

`ReceiveUln302.commitVerification(header, payloadHash)`
(`ReceiveUln302.sol:48`), **permissionless**, delegates to
`_verifyAndReclaimStorage` → `_checkVerifiable` (`ReceiveUlnBase.sol:90`):

```solidity
// per-DVN: _verified() = cell.submitted && cell.confirmations >= config.confirmations
for (dvn in requiredDVNs) if (!_verified(dvn, ...)) return false;   // ALL required
if (optionalDVNCount == 0) return true;
threshold = optionalDVNThreshold;
for (dvn in optionalDVNs) if (_verified(dvn, ...)) if (--threshold == 0) return true;
return false;
```

The rule is **all required DVNs + at least `optionalDVNThreshold` optional
DVNs**, each with `confirmations >= config.confirmations` (a vote with too few
confirmations does not count). On success it **deletes the vote cells of the
DVNs in the currently resolved config** (`:66`/`:73`, gas reclaim + prevents
reuse) and calls `EndpointV2.verify(origin, receiver, payloadHash)` (`:60`),
which checks the caller is the OApp's valid receive library and the nonce is
still initializable/verifiable, then records `inboundPayloadHash[...][nonce] =
payloadHash`. An incomplete quorum reverts `LZ_ULN_Verifying`; the endpoint
checks can also revert *after* a successful quorum — either way the whole call,
including the vote deletion, rolls back atomically — the votes survive, so a
commit can be **retried**, though only if whatever caused the failure is itself
recoverable. Two consequences of the config being resolved *at commit time*
(nothing is frozen into the packet): votes from DVNs no longer in the config
are not deleted and persist, and a later receive-config change decides whose
votes count.

### 3c. `lzReceive` — execute

`EndpointV2.lzReceive(origin, receiver, guid, message, extraData)`
(`EndpointV2.sol:172`) is **permissionless** — the paid Executor is the normal
caller, not an authorization gate. It clears the payload first (the reentrancy
guard): `keccak256(guid ++ message)` must match the committed
`inboundPayloadHash`, and the contiguous run from `lazyInboundNonce + 1` up to
this nonce must be **initialized** (each holding a stored hash — verified or
nilified), though not necessarily executed. Nonces at or below
`lazyInboundNonce` are not re-checked: they may already be cleared or skipped.
Execution is therefore **unordered by default**; strict ordering is an opt-in
option that the OApp must also enforce. Then it calls
`ILayerZeroReceiver(receiver).lzReceive{value}(...)` — the OApp's logic runs
(e.g. an OFT mints to the recipient). If the OApp callback reverts, the
clearing rolls back and delivery can be retried. **Delivered.**

*DVN cost: step 3a is at the operator's expense — destination gas only,
from the operator's destination-chain treasury. The `Relay` charges this
DVN nothing.*

---

## Part 4 — Recovery (`nilify`, and neighbors)

`commitVerification` **deletes** the ULN votes of the DVNs in the config it
resolved for that commit, so their live cells go empty. A vote from a DVN that
config does not include — this one, if the OApp has reconfigured it out —
survives the commit. That is why re-submission decisions read the **live vote**
(`needsVerification`) rather than assuming a packet stays marked as done. Note
`needsVerification` is *only* that live-vote probe: before buying a proof the
worker must separately check source configuration, Relay/root availability,
and whether the Endpoint lifecycle still makes a vote useful — it returns
`true` after a commit that consumed this DVN's vote, and after execution,
neither of which means the packet still needs anything. Pause state is the
one thing it does enforce: while paused it reverts, though a pause landing
after a successful probe still reverts the later `verifyPacket`.

`EndpointV2`/`MessagingChannel` recovery functions (all
`_assertAuthorized(_oapp)` — **only the OApp or its delegate**, never the DVN):

| Function | Effect | When possible |
|---|---|---|
| `skip` (`MessagingChannel.sol:82`) | advance past a nonce; never verify/execute | a not-yet-verified next nonce |
| **`nilify`** (`:95`) | set payload to `NIL_PAYLOAD_HASH` — blocks execution but **allows re-verification** | a stored non-empty payload, or a nonce above `lazyInboundNonce` via `EMPTY` — never an empty slot at or below it, so skipped, burned, cleared and executed nonces are all out |
| `burn` (`:112`) | **irreversibly** kill a stored payload (never re-verify/execute) | any non-empty stored hash (including `NIL`) at nonce `<= lazyInboundNonce`, not executed |
| `clear` | OApp consumes a payload without executing it | requires the matching payload; initializes the nonce path like an execution |

**The `nilify` window:** from the moment a payload is **committed but not yet
executed** (and for future unverified nonces) until the state is consumed —
normally by `lzReceive`, but `clear`, and an eligible `burn`, also consume or
irreversibly remove it.
Once executed, `_clearPayload` sets the hash to `EMPTY` and the nonce is `<=
lazyInboundNonce`, so `nilify` reverts (`MessagingChannel.sol:100–101`). It
also requires the caller to pass the payload hash currently stored (`:99`).

**Why it matters for the DVN:** `nilify` **blocks execution and permits the
payload to be recommitted** — it changes only the endpoint's
`inboundPayloadHash`; it does **not** touch `ReceiveUln302.hashLookup`. In the
usual case the earlier commit already consumed the configured votes, so
recommitting needs a **fresh `verifyPacket`** from the DVNs — exactly the state
`needsVerification` reports (live vote gone). But votes cast *after* that
commit, or already present for a not-yet-committed nonce, survive a nilify and
can recommit over the `NIL` — so if the concern is a compromised DVN quorum,
nilify alone is not enough: the OApp must also rotate its receive-ULN config.

---

## Part 5 — Fee custody

### Money flow

```
SOURCE chain (native S)                    DESTINATION chain (native D)
──────────────────────                     ───────────────────────────
send: OApp pays fee (S)                     verifyPacket: operator spends gas (D)
  → EndpointV2 → SendUln302.fees[dvn]        (Relay charges us nothing)
        (accrued)
        │
withdrawFee (pull, any time):
  FdcVerifierDVN.withdrawFee(lib,to,amt)
  → ISendLib(lib).withdrawFee → native (S) → operator
```

- **In:** source native, **accrued at send** to `fees[dvn]`, **received at
  `withdrawFee`** — a pull on governance's schedule rather than the
  operator's: `withdrawFee` is `onlyOwnerWithTimelock`, so a sweep is a
  queued call with the recipient and amount visible for the whole delay.
  One further constraint: it requires the send library to still be on the
  DVN's message-library allowlist, so accrued fees must be withdrawn *before*
  removing a library (or the library temporarily re-added, which also restores
  its `assignJob` authority for that window).
- **Not escrowed:** accrual is unconditional at send — the protocol never links
  it to whether a proof is later submitted, committed, or executed, and there
  is no refund or penalty path. Honest performance is the operator's business
  incentive, not an on-chain guarantee.
- **Out:** destination native, spent at `verifyPacket`.
- The "DVN" on each chain is a **distinct per-chain contract instance**; the
  protocol never connects their balances — the operator links source-chain
  income to destination-chain cost off-chain.

### Pricing is out of scope

The *amount* the DVN charges — its pricing model, fee lib, and price sources —
is deliberately **not** covered here; this doc stays model-agnostic. The
lifecycle only requires that `getFee` returns enough to cover the
source-vs-destination asymmetry above; how that number is computed is a
separate concern.

One general property worth noting: LayerZero enforces **no verification
deadline** and ULN votes have no intrinsic expiry, so under adverse destination
conditions (e.g. a gas spike) the DVN can wait and verify later. Waiting is not
unbounded in *usefulness*, though: the OApp can `skip` the nonce, the packet
can be executed off a competing commit, the receive library or config can
change, the source config can be removed, or the destination DVN can be
paused — the pause is instance-wide, not per source — any of which can make a
late verification moot.

The binding limits on waiting come from FDC and from root delivery, not from
LayerZero. Two distinct things, often conflated:

- **Getting the root there.** An *unfinalized* signed message must reach a
  `Relay` before its finalization cutoff
  (`messageFinalizationWindowInRewardEpochs` measured against
  `lastInitializedRewardEpoch`); past that the Relay rejects it as too old.
  On a mirror this is the real deadline, because a long relaying outage can
  permanently prevent a missing root from ever being stored.
- **Using a root already stored.** It does not expire. `verify` and
  `isFinalized` apply no age check, and this Relay never deletes a stored
  root. (A pure mirror does not expose the raw value through `merkleRoots()`,
  which reverts there, but proof verification still works.)

Separately, an attestation can only be *requested* while the source
transaction is inside the attestation type's historical window, and the proof
must be retained off-chain. Read those per chain before writing any deadline
into a runbook: a pause outlasting root delivery or proof availability turns
queued work into loss rather than delay, while a pause over a round whose root
already landed is only delay.

---

## One-line summary

`quote` (view, fans out to all DVNs) → `send{value}` accrues each DVN's fee to
`SendUln302.fees[dvn]`, our `assignJob` logs `JobAssigned` and the Endpoint
emits `PacketSent` → worker proves `JobAssigned` with FDC →
`verifyPacket` casts a vote into `ReceiveUln302.hashLookup` (operator pays
destination gas) → `commitVerification` checks the quorum, deletes the votes
of the DVNs in the config it resolved, and commits the payload to
`EndpointV2` → the Executor's `lzReceive` runs the OApp → the operator later
`withdrawFee`s the accrued source-native. A committed, unexecuted packet can
be `nilify`'d by the OApp to block execution until it is recommitted —
usually via fresh DVN verification, since commit consumed the votes it
counted.
