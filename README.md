# ChainLocalRouter

`ChainLocalRouter` is a Uniswap v4 hook that adapts swap behavior to the chain it is deployed on, using `block.chainid` and `block.basefee` as primary signals.
It also emits routing hints so aggregators can route to the most appropriate chain/mode for each trade size.

This repository includes:

- `src/ChainLocalRouter.sol`: the hook implementation (`IHooks`)
- Unit tests: `test/unit/ChainLocalRouter.unit.t.sol`
- Fuzz tests: `test/fuzz/ChainLocalRouter.fuzz.t.sol`
- Integration tests (Uniswap v4 `PoolManager` + event observation): `test/integration/ChainLocalRouter.integration.t.sol`
- Reference CREATE2 deployment script: `script/DeployChainLocalRouter.s.sol`
- Documentation: `docs/ARCHITECTURE.md`, `docs/TESTING.md`, `docs/DEPLOYMENT.md`

## Supported chain IDs (as implemented)

The hook currently distinguishes these mainnets/L2s by chain id:

- Base: `8453`
- Arbitrum One: `42161`
- Optimism: `10`

If the hook runs on any other `block.chainid`, it will still emit routing suggestions, but fee overriding may be incomplete (baseline dynamic LP fee will return `0` unless you extend `_baselineLpFeeForChain`).

## High-level behavior

On every swap callback that this hook is permissioned to run, it:

1. Computes `tradeSizeAbs` as the absolute value of `SwapParams.amountSpecified`.
2. For Arbitrum, applies a “large-swap delay gate” when `tradeSizeAbs` exceeds a configured threshold.
3. For dynamic-fee pools, computes and returns an LP fee override based on chain-specific rules.
4. Emits `RoutingSuggestion` during `beforeSwap` so aggregators can pick the best execution mode/chain for the trade size.

## Chain-specific swap policy

### Base (chain id `8453`): fee bias via `block.basefee`

For dynamic-fee pools, when `key.fee.isDynamicFee()` is true:

- If `block.basefee <= baseCheapBlockBasefeeCeiling`, the hook uses `baseLpFeeLow`.
- Otherwise, it uses `baseLpFeeHigh`.

The chosen LP fee is returned as an override in `beforeSwap`.

### Arbitrum One (chain id `42161`): MEV-resistant time delay for large swaps

For the Arbitrum chain id only:

- Let `tradeSizeAbs = abs(amountSpecified)`.
- If `tradeSizeAbs >= arbitrumLargeSwapThresholdAbs`, the swap is treated as “large”.
- The hook enforces a per-pool minimum time separation between consecutive large swaps.

Concretely, it tracks:

- `lastArbitrumLargeSwapTs[poolId]`

If a large swap occurs too soon, the hook reverts with:

`ArbitrumLargeSwapDelayNotSatisfied(last, earliestAllowed, block.timestamp)`

Important: Uniswap v4 wraps hook reverts using `CustomRevert.WrappedError`, so integration tests assert the wrapped format.

### Optimism (chain id `10`): LP fee linear interpolation based on `block.basefee`

For dynamic-fee pools on Optimism, the hook computes an LP fee by piecewise linear mapping between two basefee bounds:

- Below `optimismBasefeeLow` use `optimismLpFeeLow`.
- Above `optimismBasefeeHigh` use `optimismLpFeeHigh`.
- In-between, interpolate proportionally so fees increase as basefee increases.

The hook also clamps the computed fee to `LPFeeLibrary.MAX_LP_FEE` and validates it as a valid LP fee.

## RoutingSuggestion event (aggregator hints)

The hook emits `RoutingSuggestion` during `beforeSwap` for every swap that triggers the hook.

Event signature (as implemented):

`RoutingSuggestion(uint256 indexed chainId, PoolId indexed poolId, uint256 tradeSizeAbs, uint8 executionMode, uint8 recommendedMode, uint256 recommendedChainId, uint64 minDelaySeconds, uint24 effectiveLpFee)`

Notes:

- `poolId` is indexed as a `PoolId` (a `bytes32`-like value), so it appears in `topics`.
- `executionMode` is derived from `block.chainid`:
  - `MODE_UNKNOWN = 0`
  - `MODE_BASE = 1`
  - `MODE_ARBITRUM = 2`
  - `MODE_OPTIMISM = 3`
- `recommendedMode` and `recommendedChainId` are chosen only from `tradeSizeAbs` thresholds:
  - If `tradeSizeAbs >= arbitrumLargeSwapThresholdAbs`, recommend Arbitrum.
  - Else if `tradeSizeAbs >= optimismRoutingThresholdAbs`, recommend Optimism.
  - Else recommend Base.
- `minDelaySeconds` is non-zero when the recommendation is Arbitrum mode (it is the configured `arbitrumLargeSwapMinDelaySeconds`).
- `effectiveLpFee` is the LP fee value used as the override for dynamic-fee pools, otherwise `0`.

Why this event exists:

Aggregators can listen for these routing hints and decide whether to route execution to Base, Arbitrum, or Optimism based on the size of the trade.

## Fee override mechanics (dynamic-fee pools only)

This hook’s fee override behavior is designed for dynamic-fee pools.

In `beforeSwap`:

- The hook checks `key.fee.isDynamicFee()`.
- If true, it returns a non-zero `lpFeeOverride` in the `beforeSwap` return tuple.

LP fee override format:

- Returned `lpFeeOverride` is computed as `fee | LPFeeLibrary.OVERRIDE_FEE_FLAG`.
- The flag is required by Uniswap v4 to interpret the return value as an override rather than a “no override” sentinel.

If the pool’s `key.fee` is not dynamic:

- The hook still enforces the Arbitrum delay gate (for chain id `42161`) and still emits routing events.
- But it does not meaningfully override the LP fee (it will return `lpFeeOverride = 0` in practice).

## Arbitrum delay gate specifics

The gate triggers when:

- `block.chainid == 42161`
- `tradeSizeAbs >= arbitrumLargeSwapThresholdAbs`

It uses:

- A configured minimum delay `arbitrumLargeSwapMinDelaySeconds`
- Per-pool tracking `lastArbitrumLargeSwapTs[poolId]`

The “earliest allowed” time for a large swap is:

- If this is the first large swap for that pool (`last == 0`): `block.timestamp`
- Otherwise: `last + arbitrumLargeSwapMinDelaySeconds`

If the current timestamp is below the earliest allowed timestamp, the hook reverts.

## Hook address permissions (required for Uniswap v4 callback selection)

Uniswap v4 decides which callbacks to call based on the low bits of the hook address.
This repo’s `ChainLocalRouter` is configured to be permissioned for:

- `afterInitialize`
- `beforeSwap`
- `afterSwap`

For the test/integration deployments in this repo, the mined hook address uses:

- Required low bits: `0x10C0`
- Forbidden low bits: bits `0..1` must be `0`

The integration test deploys via CREATE2 and “mines” an address that satisfies these constraints, rather than using `vm.etch`.
This is important because `vm.etch` does not copy constructor-initialized storage.

For more detail, see `docs/DEPLOYMENT.md`.

## Contract details

Primary file:

- `src/ChainLocalRouter.sol`

Core state/policy parameters (configured at construction time):

- `arbitrumLargeSwapThresholdAbs`
- `arbitrumLargeSwapMinDelaySeconds`
- `baseCheapBlockBasefeeCeiling`
- `baseLpFeeLow`, `baseLpFeeHigh`
- `optimismBasefeeLow`, `optimismBasefeeHigh`
- `optimismLpFeeLow`, `optimismLpFeeHigh`
- Baseline dynamic-fee LP fees used for pool initialization:
  - `arbitrumBaselineLpFee`
  - `optimismBaselineLpFee`
  - `baseBaselineLpFee`
- `optimismRoutingThresholdAbs`

Admin utility:

- `transferOwnership(address newOwner)` guarded by `onlyOwner`

Callback gating:

- All hook callbacks that can modify behavior (notably `afterInitialize`, `beforeSwap`, `afterSwap`) require `msg.sender == poolManager` via `onlyByManager`.

## How to build and test

### Build

```shell
$ forge build
```

### Run full test suite

```shell
$ forge test
```

### Target specific suites

Unit:

```shell
$ forge test --match-path test/unit/ChainLocalRouter.unit.t.sol
```

Fuzz:

```shell
$ forge test --match-path test/fuzz/ChainLocalRouter.fuzz.t.sol
```

Integration:

```shell
$ forge test --match-path test/integration/ChainLocalRouter.integration.t.sol
```

## Deployment (CREATE2 mining reference script)

The repo includes `script/DeployChainLocalRouter.s.sol`, which demonstrates deterministic deployment by:

1. Deploying a `Create2Deployer`
2. Mining a CREATE2 address for `ChainLocalRouter` such that the resulting hook address has:
   - required callback low bits (`0x10C0`)
   - forbidden low bits cleared (`bits 0..1 == 0`)
3. Deploying the hook at the mined salt

Example command:

```shell
$ forge script script/DeployChainLocalRouter.s.sol:DeployChainLocalRouter \
  --rpc-url <your_rpc_url> \
  --broadcast \
  --private-key <your_private_key>
```

Environment variables:

- `POOL_MANAGER` must be set to the Uniswap v4 `PoolManager` address that this hook will be wired to.

For deeper instructions and constraints, see:

- `docs/DEPLOYMENT.md`
- `docs/ARCHITECTURE.md`
- `docs/TESTING.md`

## Troubleshooting

1. Hook callbacks never run (`RoutingSuggestion` not emitted).
   - Most commonly: the hook was deployed to an address whose low bits do not satisfy Uniswap v4’s hook permission scheme.
   - Fix: use CREATE2 + mining or an external hook-address miner so the final hook address has the required bits (`0x10C0`) and forbidden bits (`0..1`) cleared.

2. Integration tests revert unexpectedly.
   - Uniswap v4 wraps hook reverts using `CustomRevert.WrappedError`.
   - Fix: assert the wrapped error format (the repo’s integration test already demonstrates the pattern).

3. Swaps revert due to price limits instead of the hook logic you intended to test.
   - Fix: use swap sizes/price limits that keep the pool inside its executable price range; integration tests in this repo were tuned for this.

## References

- Uniswap v4 `IHooks`, `Hooks`, `LPFeeLibrary`, `CustomRevert` are imported from `lib/v4-core`
- Event observation patterns in tests rely on `vm.recordLogs()` and decoding `RoutingSuggestion` from the recorded logs
