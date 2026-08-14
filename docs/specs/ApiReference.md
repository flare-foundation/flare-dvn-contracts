# API reference

A pointer index, not a copy: the NatSpec on each interface is the detailed
reference, and duplicating it here would only create something to drift.

Two caveats before treating an interface as complete. It declares this
project's **domain** surface, not the inherited `Ownable`/UUPS methods or
every public constant and getter on the implementation — read the
implementation and its OpenZeppelin bases for those. And a call can
revert with an error declared elsewhere entirely: the `Relay`, the ULN
libraries, OpenZeppelin, or the fee library all bubble through.

## Public interfaces

The project-declared surface for integrators and governance callers lives
in `contracts/userInterfaces/`:

| Interface | Covers |
|---|---|
| [`IFdcVerifierDVN`](../../contracts/userInterfaces/IFdcVerifierDVN.sol) | the DVN: `getFee`, `assignJob`, `verifyPacket`, `needsVerification`, the source-config surface, and the errors those paths raise directly |
| [`IFdcDVNFeeLib`](../../contracts/userInterfaces/IFdcDVNFeeLib.sol) | pricing: `getFee`, `DstConfig`, the gas and calldata inputs, `getConfiguredDstEids`, and the fail-closed errors |
| [`IOwnableWithTimelock`](../../contracts/userInterfaces/IOwnableWithTimelock.sol) | governance: queueing, executing and cancelling timelocked calls; the timelock getter |
| [`IPausableWithRoles`](../../contracts/userInterfaces/IPausableWithRoles.sol) | the circuit breaker: pause and unpause, role membership and role administration |
| [`IReceiveUlnLookup`](../../contracts/userInterfaces/IReceiveUlnLookup.sol) | the slice of LayerZero's receive library this DVN reads |

## Governance-only interfaces

`contracts/dvn/interface/` holds the surfaces only the owner or the
contracts themselves use — initialization, setters, and two supplemental
Relay ABIs (`IRelayFeeExemption`, `IRelayPredecessor`) for getters not yet
in the pinned `flare-periphery` `IRelay`:

| Interface | Covers |
|---|---|
| [`IIFdcVerifierDVN`](../../contracts/dvn/interface/IIFdcVerifierDVN.sol) | `initialize`, source-config and message-library administration, `setFeeLib`, `setReceiveUln302`, `withdrawFee` |
| [`IIFdcDVNFeeLib`](../../contracts/dvn/interface/IIFdcDVNFeeLib.sol) | `initialize` and the pricing setters |
| [`IRelayFeeExemption`](../../contracts/dvn/interface/IRelayFeeExemption.sol) | a foreign ABI: the Relay's fee-exemption getter, declared here only because the pinned `flare-periphery` `IRelay` predates it |
| [`IRelayPredecessor`](../../contracts/dvn/interface/IRelayPredecessor.sol) | a foreign ABI: the Relay's `oldRelay` getter, used by the deploy pre-flight to walk the predecessor chain |

## Which functions wait out the timelock

Read the modifier on the function in the implementation —
`onlyOwnerWithTimelock` versus `onlyOwner` — because the split has
deliberate exceptions and no slogan captures it exactly. The trust model
carries [the current lists and the reasoning
](./TrustModel.md#upgradeability-is-part-of-the-trust-model).

## Generating a full reference

`forge doc` renders the NatSpec into a static site if a rendered API
reference is ever wanted:

```bash
forge doc --out docs/generated
```

That output is deliberately not committed — a generated artifact in the
tree is one more thing to keep in sync.
