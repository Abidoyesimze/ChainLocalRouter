# ChainLocalRouter

`ChainLocalRouter` is a Uniswap v4 hook that adapts swap execution to the chain it is deployed on.
It does three main things:

1. **Chain detection** via `block.chainid`.
2. **Chain-specific swap policy**: Base (low fees on cheap blocks) overrides LP fee for dynamic-fee pools based on `block.basefee`; Arbitrum (MEV-resistant large swaps) enforces a time delay between *large* swaps; Optimism (fee response to calldata spikes) overrides LP fee for dynamic-fee pools based on `block.basefee`.
3. **Routing suggestions in events**: emits `RoutingSuggestion` during `beforeSwap` so aggregators can route to the optimal chain for a given trade size.

## Key Notes (Uniswap v4 hook rules)

Uniswap v4 decides which callbacks to invoke based on the **low bits of the hook address**.
For this contract, you must deploy it so the hook address includes these permissions:

- `afterInitialize`
- `beforeSwap`
- `afterSwap`

In tests we deploy the hook using `CREATE2`. In production, you should also use a deterministic deployment approach that "mines" a valid hook address (or use an external miner).

## Dynamic Fee Pool Requirement

This hook’s fee overrides are designed for **dynamic-fee pools**:

- If `key.fee == LPFeeLibrary.DYNAMIC_FEE_FLAG (0x800000)`, the hook can override the LP fee in `beforeSwap`.
- For non-dynamic pools, the hook does not meaningfully override fees (it still emits routing events and enforces Arbitrum delay).

## Contract

- `src/ChainLocalRouter.sol`

## Testing

Run everything:

```shell
$ forge test
```

Test categories:

- Unit tests: `test/unit/ChainLocalRouter.unit.t.sol`
- Fuzz/property tests: `test/fuzz/ChainLocalRouter.fuzz.t.sol`
- Integration tests (Uniswap v4 pool + manager): `test/integration/ChainLocalRouter.integration.t.sol`

## Deploy (reference script)

The repo includes `script/DeployChainLocalRouter.s.sol` that demonstrates how to deploy the hook via `CREATE2` to a mined hook-address.

See:

- `docs/DEPLOYMENT.md`
- `script/DeployChainLocalRouter.s.sol`
