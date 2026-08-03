// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

/**
 * @title SingletonFactoryCode
 * @notice The EIP-2470 Singleton Factory's runtime code, byte for byte as it
 *         sits on-chain (read from Flare), so a test can `vm.etch` the real
 *         factory at its canonical address. The deploy script pins the
 *         factory's code hash, so a lookalike would not do; and since the
 *         factory is stateless, its runtime code is all there is to place.
 */
library SingletonFactoryCode {
    bytes internal constant RUNTIME =
        hex"6080604052348015600f57600080fd5b506004361060285760003560e01c8063"
        hex"4af63f0214602d575b600080fd5b60cf60048036036040811015604157600080"
        hex"fd5b810190602081018135640100000000811115605b57600080fd5b82018360"
        hex"2082011115606c57600080fd5b80359060200191846001830284011164010000"
        hex"000083111715608d57600080fd5b91908080601f016020809104026020016040"
        hex"5190810160405280939291908181526020018383808284376000920191909152"
        hex"50929550509135925060eb915050565b604080516001600160a01b0390921682"
        hex"52519081900360200190f35b6000818351602085016000f5939250505056fea2"
        hex"6469706673582212206b44f8a82cb6b156bfcc3dc6aadd6df4eefd204bc928a4"
        hex"397fd15dacf6d5320564736f6c63430006020033";
}
