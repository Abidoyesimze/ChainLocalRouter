# ChainLocalRouter Architecture

`ChainLocalRouter` implements the Uniswap v4 `IHooks` interface.
Uniswap v4 routes hook callback execution by checking whether the deployed hook address contains specific **low-bit permission flags**.

## Hook callbacks used

This contract is permissioned for:

- `afterInitialize`
- `beforeSwap`
- `afterSwap`

Other callbacks are implemented as no-ops (returning selectors), but they are not included in the required permission bits.

## RoutingSuggestion event

The hook emits `RoutingSuggestion` from `beforeSwap`, containing:

- `chainId`: `block.chainid` at execution time
- `poolId`: pool identity (`PoolId`)
- `tradeSizeAbs`: absolute `amountSpecified`
- `executionMode`: internal mode derived from `chainId`
- `recommendedMode` + `recommendedChainId`: routing recommendation for aggregators
- `minDelaySeconds`: recommended delay hint (non-zero only for Arbitrum large swaps)
- `effectiveLpFee`: effective LP fee used for the hook override (0 if no override applied)

This gives aggregators a chain-level signal to decide where to route large vs small trades.

## Chain-specific policies (based on `block.chainid`)

### Base (chain id `8453`)

For dynamic-fee pools, the hook overrides the effective LP fee depending on `block.basefee`:

- If `block.basefee <= baseCheapBlockBasefeeCeiling`, use `baseLpFeeLow`.
- Otherwise, use `baseLpFeeHigh`.

This is intended to bias swaps toward cheaper block conditions.

### Arbitrum One (chain id `42161`)

For large swaps (absolute `tradeSizeAbs >= arbitrumLargeSwapThresholdAbs`), the hook enforces a time delay between large swaps **per pool**:

- The first large swap passes.
- A second large swap too soon reverts with `ArbitrumLargeSwapDelayNotSatisfied`.
- After `arbitrumLargeSwapMinDelaySeconds` seconds elapse, the large swap passes again.

The intent is to make swap timing less predictable and less vulnerable to sequencer-exploitable ordering for very large flows.

### Optimism (chain id `10`)

For dynamic-fee pools, the hook overrides the effective LP fee with a linear interpolation based on `block.basefee`:

- Below `optimismBasefeeLow`, use `optimismLpFeeLow`.
- Above `optimismBasefeeHigh`, use `optimismLpFeeHigh`.
- Between those bounds, map proportionally so fees increase as `basefee` rises.

## Fee override mechanics (dynamic fee pools)

Uniswap v4 supports dynamic-fee LP fee overrides via `LPFeeLibrary.OVERRIDE_FEE_FLAG`.

This hook:

- Detects `key.fee.isDynamicFee()`.
- Computes an LP fee.
- Returns `lpFeeOverride = fee | LPFeeLibrary.OVERRIDE_FEE_FLAG` from `beforeSwap`.

`afterInitialize` also seeds the pool’s initial dynamic LP fee via `poolManager.updateDynamicLPFee` when the pool’s fee is dynamic.

## Recommended routing logic (trade-size based)

`recommendedMode/recommendedChainId` are determined only by `tradeSizeAbs` thresholds:

- If `tradeSizeAbs >= arbitrumLargeSwapThresholdAbs`, recommend Arbitrum mode/chain.
- Else if `tradeSizeAbs >= optimismRoutingThresholdAbs`, recommend Optimism mode/chain.
- Else recommend Base mode/chain.

