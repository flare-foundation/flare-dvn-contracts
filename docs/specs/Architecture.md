# Architecture

Two contracts, each a UUPS implementation behind its own ERC-1967 proxy,
with one live instance of each per stack — a chain's production stack, and
its staging stack where one is deployed (a future pricing change deploys a
new fee-lib proxy and points `setFeeLib` at it). The verifier
plays both LayerZero roles — it quotes and sells jobs on the send side,
and verifies packets on the receive side — while pricing lives in a
separate, replaceable library.

For the end-to-end flow of a single message see
[the message lifecycle](./MessageLifecycle.md); for who must be honest
see [the trust model](./TrustModel.md).

## The two contracts

### `FdcVerifierDVN`

[`contracts/dvn/implementation/FdcVerifierDVN.sol`](../../contracts/dvn/implementation/FdcVerifierDVN.sol),
public interface
[`IFdcVerifierDVN`](../../contracts/userInterfaces/IFdcVerifierDVN.sol).

Implements LayerZero's `ILayerZeroDVN`:

- **`getFee`** — permissionless quote. Delegates to the fee lib. Reverts
  for an unconfigured destination rather than quoting zero, and rejects
  non-empty per-DVN options rather than silently ignoring them.
- **`assignJob`** — restricted to allowlisted message libraries, and to
  the library the sending OApp selected, during that Endpoint send. Sells
  the job and logs it as `JobAssigned(packetHeader, payloadHash,
  confirmations)`; the fee
  accrues inside the send library, not here.
- **`verifyPacket`** — permissionless. Takes an FDC `EVMTransaction`
  proof of the `JobAssigned` log this DVN's source-chain instance wrote,
  reads the header and payload hash from it, and forwards a vote to
  `ReceiveUln302`. The log carries neither the message nor the options, so
  a proof of it alone, without the transaction's input, is the same size
  for every packet at a given Merkle depth.
- **`needsVerification`** — a live vote-strength probe: it reads only this
  DVN's cell in `ReceiveUln302` and answers whether a vote is absent or
  below the requested depth, and reverts while the DVN is paused. It is not
  a job-status oracle. A commit clears this DVN's cell only when the config
  it resolved includes this DVN, so after a commit the probe may read
  either way.

Immutable-in-practice configuration, set at initialization with no
setter: `relay` and `localEid`. The chain's `EndpointV2`, which
`assignJob` asks for the send in progress, is truly immutable: the
implementation's constructor sets it. Getting any of them wrong costs an
upgrade or a redeployment. `receiveUln302` starts the same way but is governance-set
afterwards, through the timelocked `setReceiveUln302` — one pointer for
the whole chain, not per route. The deploy script checks what it can before
deploying — nonzero values, the Relay answering the ABI it must, and that
Relay's home-or-mirror role against `fdcHomeEid` — and re-reads the
deployed proxy afterwards to confirm it holds the manifest's values. The
`EndpointV2` must also equal the script's own per-chain pin, kept apart
from the manifest (local is unpinned), report `localEid`, have
`receiveUln302` registered and answer `getSendContext`. Note what that does
*not* prove: the pin is this repository's record of LayerZero's published
deployments, so confirming it against them remains an operator step, as
does confirming that `receiveUln302` is LayerZero's `ReceiveUln302` rather
than any library registered on that Endpoint.

Governance-set configuration: `feeLib` (replaceable), the message-library
allowlist, and one `SrcConfig` per source endpoint id — the FDC source
id for that chain, this DVN's proxy there (`srcDvn`, the expected
`JobAssigned` emitter), and a confirmations floor. The configured source ids are enumerable on-chain
through `getConfiguredSrcEids()`, so the trusted origin set is a fact
readable from the contract rather than an event replay.

`FDC_PROTOCOL_ID` is a constant, not configuration: every DVN proves
against one FDC. A wrong-but-plausible id normally bricks
verification outright, since the Relay rejects an unset root with
`NotFinalized` rather than checking a proof against zero — and if that id
happened to carry a populated tree, it would bind the verifier to the
wrong one. Neither failure is worth a config field.

### `FdcDVNFeeLib`

[`contracts/dvn/implementation/FdcDVNFeeLib.sol`](../../contracts/dvn/implementation/FdcDVNFeeLib.sol),
public interface
[`IFdcDVNFeeLib`](../../contracts/userInterfaces/IFdcDVNFeeLib.sol).

Prices a job from LayerZero's on-chain `PriceFeed` for the live gas and
price inputs, combined with its own configured parameters: a destination
`verifyPacket` gas leg, an FDC root-relaying gas leg (skipped for the
configured `fdcHomeEid`, whose canonical `Relay` already holds the root),
a per-destination floor on those gas legs, and a
per-destination fixed-USD term added on top. Priced destinations are
enumerable through `getConfiguredDstEids()`.

The fee lib is deliberately swappable: a change to the pricing model is a
`setFeeLib` call rather than a verifier upgrade. The current one cannot be
cleared and rejects a zero quote — though governance could of course
install a different library, or upgrade the verifier, and price a route
near zero.

## Address determinism

**The DVN sits at a deterministic address; no other application contract
does.** It is deployed through a CREATE3 factory, so its address follows
from the deploying account and a salt alone — not from the deployed code
— which is what lets every chain in a mesh agree on it even though
`relay`, `receiveUln302` and `localEid` differ per chain. That matters
because the DVN address is the one OApps configure and the one
`ReceiveUln302` keys votes by.

Two meshes each sit at their own address, separated by their own deploying
account: Flare with the mainnets, and Coston2 with the testnets. The
factory namespaces its salt by the caller, so two accounts reach two
addresses through one salt. Each chain can also carry a **staging** stack
beside production, from the same account under a separate salt, so it
never shares production's address. The testnet mesh runs at its
production address; the mainnet mesh's is not set yet, so production runs
there abort.

Everything else — both implementations and the fee-lib proxy — is an
ordinary nonce deployment. The DVN references its fee lib, but no OApp or
LayerZero integration requires that address to be predetermined or
uniform across chains,
and a single-use address would force an interrupted deployment to adopt
leftovers instead of redeploying cleanly.

Note that a deterministic address does **not** commit to code, unlike
CREATE2. Verifying "the DVN is at 0xABC on every chain" still means
checking code hashes per chain.

## Shared building blocks

- [`OwnableWithTimelock`](../../contracts/utils/implementation/OwnableWithTimelock.sol)
  — one non-renounceable owner role, atomic single-step transfer, and an
  optional delay on the functions that expand capability. Adapted from
  flare-smart-accounts.
- [`PausableWithRoles`](../../contracts/utils/implementation/PausableWithRoles.sol)
  — a role-gated circuit breaker guarding `verifyPacket`, both send-side
  entry points, and the `needsVerification` probe.
  It is a mesh-wide kill switch rather than a chain-local lever: an
  instance sells jobs leaving its chain and verifies packets arriving at
  it, so pausing one chain says nothing about the jobs another is selling
  into it.

## Storage layout discipline

Both contracts use sequential storage with append-only evolution, and the
shared modules use ERC-7201 namespaced storage, so a base-contract field
does not collide with a leaf's provided each namespace identifier is
unique and derived correctly — which the raw-slot tests are what actually
enforce, pinning every field position including packed offsets.

OpenZeppelin's upgrade validator also runs in CI. It catches
present-version hazards, checks annotated namespace schemas, and compares
each candidate's storage against the frozen build-info of the deployed
implementation (see [the reference build](../development.md#the-reference-build)).
