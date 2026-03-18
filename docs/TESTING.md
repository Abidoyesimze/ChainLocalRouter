# ChainLocalRouter Testing

This repo has unit, fuzz, and integration tests for `ChainLocalRouter`.

## Unit tests

File:

- `test/unit/ChainLocalRouter.unit.t.sol`

What they cover:

- `_absInt256` edge-case for `int256.min`
- `_recommendedModeAndChain` threshold routing
- chain-specific fee override behavior for Base and Optimism
- Arbitrum large-swap delay gate behavior

Run:

```shell
$ forge test --match-test test/unit/ChainLocalRouter.unit.t.sol
```

## Fuzz/property tests

File:

- `test/fuzz/ChainLocalRouter.fuzz.t.sol`

What they cover:

- Correctness of `_absInt256` for all `int256`
- Correctness of `_recommendedModeAndChain` across random trade sizes
- Optimism fee interpolation bounds and monotonicity

Run:

```shell
$ forge test --match-path test/fuzz/ChainLocalRouter.fuzz.t.sol
```

## Integration tests

File:

- `test/integration/ChainLocalRouter.integration.t.sol`

What they cover:

- Hook address permissioning (deployed at a mined CREATE2 address with correct low bits)
- Interaction with a Uniswap v4 `PoolManager`
- Observing emitted `RoutingSuggestion` events
- Verifying Base/Optimism fee overrides during swaps
- Verifying Arbitrum large swap delay gating during swaps (wrapped revert handling)

Run:

```shell
$ forge test --match-path test/integration/ChainLocalRouter.integration.t.sol
```

## Full suite

```shell
$ forge test
```

