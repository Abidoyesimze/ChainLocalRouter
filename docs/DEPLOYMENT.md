# ChainLocalRouter Deployment Guide

## What you’re deploying

`ChainLocalRouter` is a Uniswap v4 `IHooks` contract that changes swap behavior based on `block.chainid`, and emits `RoutingSuggestion` events for aggregators.

## Critical deployment constraint: hook address low bits

Uniswap v4 determines which hook callbacks to call by inspecting the **low bits of the hook address**.

For this repo’s implementation, the hook address must include these permissions:

- `afterInitialize`
- `beforeSwap`
- `afterSwap`

With the v4-core implementation used here, this corresponds to the low-bits mask:

`0x10C0` (binary: `...0001 0000 1100 0000`)

If you deploy the hook to an address that doesn’t include these low bits, Uniswap v4 will not call the needed callbacks.

## Deploy via CREATE2 (recommended)

This repo includes a reference script that:

1. Deploys a small `Create2Deployer`.
2. Searches for a `salt` such that the CREATE2 address has the required low bits.
3. Deploys `ChainLocalRouter` at that deterministic address.

## Example: run the script

Set your environment:

- `POOL_MANAGER` (address of the Uniswap v4 `PoolManager`)

Then:

```shell
$ forge script script/DeployChainLocalRouter.s.sol:DeployChainLocalRouter \
  --rpc-url <your_rpc_url> \
  --broadcast \
  --private-key <your_private_key>
```

After broadcasting, the script prints the deployed hook address.

## Parameters

The script uses example parameter values aligned with the unit/integration tests in this repo.
If you want different thresholds/fee policies, update the constants in:

- `script/DeployChainLocalRouter.s.sol`

## Verifying

After deployment, you can validate basic behavior by creating a **dynamic fee pool**

(`key.fee == LPFeeLibrary.DYNAMIC_FEE_FLAG`) with `hooks = deployedChainLocalRouterAddress`

and executing swaps. You should see `RoutingSuggestion` events and (on Base/Optimism) swap fee overrides reflected in Uniswap v4’s emitted `Swap.fee`.

