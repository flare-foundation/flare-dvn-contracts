# Fee model

What the DVN charges for one packet, and why each term exists. The
mechanics of *where* that fee is charged and withdrawn are in
[the message lifecycle](./MessageLifecycle.md); this document is only
about the amount.

Pricing lives in
[`FdcDVNFeeLib`](../../contracts/dvn/implementation/FdcDVNFeeLib.sol),
a separate proxy behind `setFeeLib`, so changing the model is a fee-lib
swap rather than a verifier upgrade.

## The shape

```
fee = usdTerm + max(verifyGasLeg + rootRelayGasLeg, minFeeWei)
```

Both gas legs are priced through LayerZero's own on-chain `PriceFeed`,
which converts destination gas into source-native wei. The USD term is
added on top, after the floor.

Both legs also follow the PriceFeed's accounting convention, which its
`gasUnits` inputs must match: **include** the 21,000 transaction overhead
and **exclude** calldata gas, which the feed prices itself from the
matching `callDataSize` input.

The ordering is deliberate: the floor guards the **gas legs only** — the
terms a collapsed or misconfigured price model can shrink — so the margin
can never be absorbed into covering gas. Flooring the total instead would
let a large margin mask a broken gas quote.

## The terms

### Verify gas leg

One `verifyPacket` transaction on the destination chain: the FDC proof,
the Merkle walk, and the vote written into `ReceiveUln302`. Priced from
two global inputs, `verifyGasUnits` and `verifyCallDataSize`, because the
work is logically the same wherever the packet lands. Logically, not
physically: actual gas moves with the Relay and ULN implementations, the
chain's execution and calldata pricing, and proof size. The globals are
sized for the supported worst case and must be revalidated whenever a
target implementation changes.

### Root-relay gas leg

Relaying one FDC Merkle root to the destination chain's mirror `Relay`,
priced from `rootRelayGasUnits` and `rootRelayCallDataSize`. **Skipped
entirely when the destination is `fdcHomeEid`** — that chain's canonical
`Relay` already holds the root, so there is nothing to relay and nothing
to charge.

`fdcHomeEid` is configuration rather than a constant, because the exempt
chain follows whichever FDC instance a given mesh reads. The deploy
script cross-checks it against the local `Relay`'s `signingPolicySetter`
— set in home mode, zero on a mirror — which proves `fdcHomeEid ==
localEid` on the home chain and only `fdcHomeEid != localEid` on a
mirror. Which *remote* endpoint id is the true home cannot be checked
locally; that is a mesh-level review step, and one value per mesh.

**Known margin:** one root serves every packet in its voting round, so
charging this leg per packet over-recovers as volume grows *given* the
worker batches per round — a pricing assumption, listed with the other
worker requirements below. Lower `rootRelayGasUnits` to amortize.

### The floor, `minFeeWei`

A per-destination absolute floor, in source-native wei, on the summed gas
legs. It exists because the gas legs can collapse in ways the fail-closed
guards cannot see: a dropped or unset price model, a zero L1 data entry
on an OP-stack destination, or Ethereum's calldata floor, which a linear
`callDataSize x gasPerByte + gasUnits` model cannot express.

It is a backstop, not a substitute for failing closed: the zero-quote
guards stay, because `max()` can guarantee a minimum but can never detect
wrongness.

The config key is **required**, not defaulted — a destination with no
floor declares an explicit zero. A protection against silent gas collapse
must not itself be silently absent.

### The USD term, `fixedUsd`

A per-destination fixed margin, denominated in USD at `1e18` scale and
converted to source-native wei at quote time using the PriceFeed's own
`nativeTokenPriceUSD`. It covers the FDC attestation fee and the
operator's margin. It does **not** cover a destination `Relay` protocol
fee: this DVN is charged nothing to verify, and a Relay that did charge it
would block verification rather than raise a cost to recover. It must be
nonzero: it is the
only margin over modelled cost, so an unpriced destination should revert
rather than quote bare gas.

Note it is computed *through* `nativeTokenPriceUSD`, which the fee lib
cannot cross-check on-chain — as it cannot cross-check any PriceFeed input
— and a stale-high value silently shrinks
the margin, and `minFeeWei` does **not** rescue it, because the floor
applies to the gas legs before this term is added. What the floor does
guarantee is that the total never falls below it; the margin itself is
only as good as that price. Detecting a stale-but-nonzero price is an
off-chain job.

## Failing closed

| Condition | Result |
|---|---|
| Destination has no `fixedUsd` | `UnknownDst` |
| No price feed configured | `PriceFeedNotSet` |
| Zero fee, price ratio, or denominator returned by the feed | `InvalidGasQuote` |
| Zero source-native USD price | `InvalidSrcUsdPrice` |
| Non-empty per-DVN options | `UnsupportedOptions` |
| Confirmations above the FDC ceiling | `ConfirmationsExceedFdcMax` |

Every one of these reverts the quote rather than returning a low number,
so an OApp sees a failed `quote()` instead of a send that cannot later be
verified economically.

One of those rows only fires for a feed that *returns* a zero denominator.
The pinned PriceFeed divides by its own denominator before returning it,
so an owner setting that value to zero makes the call revert inside the
feed with a division panic — our `InvalidGasQuote` never sees it. Either
way the quote fails closed; only the error differs.

Note the limit of that guarantee: these are the *detectable* faults —
missing configuration and zero values. A stale or simply wrong **nonzero**
price passes every check. The floor bounds how far the *gas legs* can be
under-quoted; it does not bound a wrong source-USD conversion, and nothing
bounds a quote that comes out too high.

There is no staleness detection anywhere in pricing: no PriceFeed input
carries a timestamp, so a stale value is undetectable on-chain. Monitoring
quotes against realized costs is an operational requirement, not an on-chain
one.

## Precision and rounding

The USD conversion uses full-precision `mulDiv` and rounds **up**, so
that term is never truncated downward. The gas legs come from the
PriceFeed already converted, and its internal arithmetic floors, so the
round-up guarantee covers the USD term only. Source
native decimals are configured (`srcNativeDecimals`, validated 1–36)
rather than assumed to be 18; destination decimals never enter, because
the PriceFeed returns destination gas already converted to source-native
wei via its price ratio.

## What the fee does and does not cover

`fixedUsd` budgets the per-packet costs that are not modelled gas: the FDC
attestation request, the amortized cost of relaying each epoch's
signing-policy update to a mirror, and the operator's margin. Not the
destination `Relay`'s protocol fee — this DVN is charged none.

It has **no semantic upper bound** beyond `uint128`. That is deliberate:
`setDstConfigs` is timelocked, so a mistyped value sits in a queued,
reviewable call rather than landing instantly, and review is the control
instead of a hardcoded ceiling.

Note also what the fee lib does *not* read. The Relay's own protocol fee
and this DVN's exemption from it are governed separately, on the Relay, and
the fee lib has no visibility into either — but it needs none: this DVN is
charged nothing to verify, so no part of the quote stands in for a Relay
fee. A Relay that did charge us would block verification outright rather
than raise a cost `fixedUsd` should have covered.

The PriceFeed is its own governance domain too: it is upgradeable, and its
owner sets the price-ratio denominator, the per-destination fee model, the
Arbitrum compression percentage and the updater set — none of which any
updater can touch. The reverse does not hold: the owner passes the
updater check as well, so it can write the prices directly. Monitor the
owner alongside the prices, not only instead.

## Assumptions about the worker

These are requirements on the off-chain worker, which lives in another
repository; this repo cannot enforce or verify them.

- It batches root relaying per voting round, which is what makes the
  root-relay leg's per-packet charge an over-recovery rather than a
  shortfall.
- It retains proofs long enough to submit them.

### The packet-size ceiling

The ceiling is on the *packet*, not the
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

### Proving deep enough

A source config's `requiredConfirmations` is a security floor. Before
buying each proof, the worker must resolve the receiver's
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

## Setting the inputs

The gas and calldata inputs are global and governance-set
(`setVerifyGas`, `setRootRelayGas`); `fixedUsd` and `minFeeWei` are
per-destination (`setDstConfigs`). Priced destinations are enumerable
on-chain through `getConfiguredDstEids()`.

The two destination transactions are estimated separately because L2-style
fee models charge a per-transaction overhead, so one combined estimate
would under-count.

Deriving a value from a real destination means converting a receipt: its
`gasUsed` includes calldata gas, which the feed prices separately, so the
input is `gasUsed` minus the transaction's own calldata gas, keeping the
21,000. Take a high percentile across several, not a single sample.

Over-quoting is the safe direction: an over-estimate costs OApps money
and is visible immediately, while an under-estimate is absorbed silently
by the operator until it is noticed.

**Testnet values do not carry over to mainnet.** The deployed Coston2 and
Sepolia numbers were derived from the worst-case tests and from Coston2's
own nine-voter signing policy; the root-relay leg scales with the number
of signatures a policy needs to cross its threshold, so a hundred-voter
mainnet policy needs its own measurement rather than a copied constant.
`minFeeWei` is source-native rather than USD-denominated, so it also needs
retuning as the native token's value drifts — which is why the margin
itself stays in USD.

Correcting one is never quick. `setDstConfigs`, `setVerifyGas`,
`setRootRelayGas` and `setPriceFeed` are all timelocked, so a retune waits
out the delay — and the PriceFeed's own values are outside this governance
entirely. When pricing has to stop *now*, the lever is `removeDstConfigs`
for one route or `removeMessageLibs` for the chain, both immediate; putting
either back is timelocked in turn.
