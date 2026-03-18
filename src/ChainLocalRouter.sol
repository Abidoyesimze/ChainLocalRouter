// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "@uniswap/v4-core/src/types/PoolId.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary} from "@uniswap/v4-core/src/types/BeforeSwapDelta.sol";
import {BalanceDelta} from "@uniswap/v4-core/src/types/BalanceDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";

/// @notice ChainLocalRouter adapts Uniswap v4 swap behavior to the chain it is deployed on.
/// @dev Uniswap v4 identifies which hook callbacks to call based on specific low bits of the hook address.
contract ChainLocalRouter is IHooks {
    using LPFeeLibrary for uint24;
    using PoolIdLibrary for PoolKey;

    // ---- Chain IDs (commonly used mainnets) ----
    uint256 public constant CHAIN_ID_BASE = 8453;
    uint256 public constant CHAIN_ID_ARBITRUM_ONE = 42161;
    uint256 public constant CHAIN_ID_OPTIMISM = 10;

    // ---- Hook permissions ----
    /// @notice Permission bits the hook address must contain to have `afterInitialize`, `beforeSwap`, and `afterSwap` called.
    /// @dev These bits must be present in the deployed hook address low bits; see Uniswap v4 `Hooks` library.
    uint160 public constant REQUIRED_HOOK_PERMISSION_BITS = uint160(
        uint160(Hooks.AFTER_INITIALIZE_FLAG) | uint160(Hooks.BEFORE_SWAP_FLAG) | uint160(Hooks.AFTER_SWAP_FLAG)
    );

    // Execution mode identifiers used in events.
    uint8 public constant MODE_UNKNOWN = 0;
    uint8 public constant MODE_BASE = 1;
    uint8 public constant MODE_ARBITRUM = 2;
    uint8 public constant MODE_OPTIMISM = 3;

    /// @notice Emitted on successful swaps with a routing recommendation for aggregators.
    event RoutingSuggestion(
        uint256 indexed chainId,
        PoolId indexed poolId,
        uint256 tradeSizeAbs,
        uint8 executionMode,
        uint8 recommendedMode,
        uint256 recommendedChainId,
        uint64 minDelaySeconds,
        uint24 effectiveLpFee
    );

    error NotByPoolManager();
    error ArbitrumLargeSwapDelayNotSatisfied(uint64 lastLargeSwapTs, uint64 earliestAllowedTs, uint256 nowTs);
    error InvalidFee(uint24 fee);

    IPoolManager public immutable poolManager;
    address public owner;

    // ---- Arbitrum delay policy ----
    uint256 public arbitrumLargeSwapThresholdAbs; // trades >= this value are treated as "large"
    uint64 public arbitrumLargeSwapMinDelaySeconds; // time separation between consecutive large swaps
    mapping(PoolId poolId => uint64 lastArbitrumLargeSwapTs) public lastArbitrumLargeSwapTs;

    // ---- Fee policies (dynamic fee pools only) ----
    uint256 public baseCheapBlockBasefeeCeiling; // "cheap blocks" threshold
    uint24 public baseLpFeeLow; // fee for cheap blocks
    uint24 public baseLpFeeHigh; // fee for expensive blocks

    uint256 public optimismBasefeeLow;
    uint256 public optimismBasefeeHigh;
    uint24 public optimismLpFeeLow;
    uint24 public optimismLpFeeHigh;

    // Baseline values used to initialize dynamic fee pools.
    uint24 public arbitrumBaselineLpFee;
    uint24 public optimismBaselineLpFee;
    uint24 public baseBaselineLpFee;

    // ---- Routing recommendation thresholds ----
    uint256 public optimismRoutingThresholdAbs;

    modifier onlyOwner() {
        require(msg.sender == owner, "NOT_OWNER");
        _;
    }

    modifier onlyByManager() {
        if (msg.sender != address(poolManager)) revert NotByPoolManager();
        _;
    }

    constructor(
        IPoolManager _poolManager,
        uint256 _arbitrumLargeSwapThresholdAbs,
        uint64 _arbitrumLargeSwapMinDelaySeconds,
        uint256 _baseCheapBlockBasefeeCeiling,
        uint24 _baseLpFeeLow,
        uint24 _baseLpFeeHigh,
        uint256 _optimismBasefeeLow,
        uint256 _optimismBasefeeHigh,
        uint24 _optimismLpFeeLow,
        uint24 _optimismLpFeeHigh,
        uint24 _arbitrumBaselineLpFee,
        uint24 _optimismBaselineLpFee,
        uint24 _baseBaselineLpFee,
        uint256 _optimismRoutingThresholdAbs
    ) {
        require(address(_poolManager) != address(0), "ZERO_POOL_MANAGER");
        poolManager = _poolManager;
        owner = msg.sender;

        arbitrumLargeSwapThresholdAbs = _arbitrumLargeSwapThresholdAbs;
        arbitrumLargeSwapMinDelaySeconds = _arbitrumLargeSwapMinDelaySeconds;
        require(arbitrumLargeSwapMinDelaySeconds > 0, "ZERO_DELAY_SECONDS");

        baseCheapBlockBasefeeCeiling = _baseCheapBlockBasefeeCeiling;
        baseLpFeeLow = _baseLpFeeLow;
        baseLpFeeHigh = _baseLpFeeHigh;
        require(baseLpFeeHigh >= baseLpFeeLow, "BASE_FEE_RANGE");

        optimismBasefeeLow = _optimismBasefeeLow;
        optimismBasefeeHigh = _optimismBasefeeHigh;
        require(optimismBasefeeHigh > optimismBasefeeLow, "BAD_OPTIMISM_BASEFEE_RANGE");
        optimismLpFeeLow = _optimismLpFeeLow;
        optimismLpFeeHigh = _optimismLpFeeHigh;
        require(optimismLpFeeHigh >= optimismLpFeeLow, "OPTIMISM_FEE_RANGE");

        arbitrumBaselineLpFee = _arbitrumBaselineLpFee;
        optimismBaselineLpFee = _optimismBaselineLpFee;
        baseBaselineLpFee = _baseBaselineLpFee;

        optimismRoutingThresholdAbs = _optimismRoutingThresholdAbs;

        // Sanity-check fee bounds (dynamic fee overrides use `lpFee <= 1_000_000`).
        _validateFee(baseLpFeeLow);
        _validateFee(baseLpFeeHigh);
        _validateFee(optimismLpFeeLow);
        _validateFee(optimismLpFeeHigh);
        _validateFee(arbitrumBaselineLpFee);
        _validateFee(optimismBaselineLpFee);
        _validateFee(baseBaselineLpFee);
    }

    // ---- Owner utilities (optional; used for deployments/testing) ----

    function transferOwnership(address newOwner) external onlyOwner {
        require(newOwner != address(0), "ZERO_OWNER");
        owner = newOwner;
    }

    // ---- IHooks: no-liquidity / no-position modifications ----

    function beforeInitialize(address, PoolKey calldata, uint160) external pure override returns (bytes4) {
        return IHooks.beforeInitialize.selector;
    }

    function afterInitialize(address sender, PoolKey calldata key, uint160, int24)
        external
        override
        onlyByManager
        returns (bytes4)
    {
        // Silence unused var warning: the `sender` is always the PoolManager.
        sender;

        if (key.fee.isDynamicFee()) {
            uint24 baselineFee = _baselineLpFeeForChain(block.chainid);
            if (baselineFee != 0) {
                // For dynamic fee pools, this hook can set the initial effective LP fee.
                poolManager.updateDynamicLPFee(key, baselineFee);
            }
        }

        return IHooks.afterInitialize.selector;
    }

    function beforeAddLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata)
        external
        pure
        override
        returns (bytes4)
    {
        return IHooks.beforeAddLiquidity.selector;
    }

    function afterAddLiquidity(
        address,
        PoolKey calldata,
        ModifyLiquidityParams calldata,
        BalanceDelta,
        BalanceDelta,
        bytes calldata
    ) external pure override returns (bytes4, BalanceDelta) {
        return (IHooks.afterAddLiquidity.selector, BalanceDelta.wrap(0));
    }

    function beforeRemoveLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata)
        external
        pure
        override
        returns (bytes4)
    {
        return IHooks.beforeRemoveLiquidity.selector;
    }

    function afterRemoveLiquidity(
        address,
        PoolKey calldata,
        ModifyLiquidityParams calldata,
        BalanceDelta,
        BalanceDelta,
        bytes calldata
    ) external pure override returns (bytes4, BalanceDelta) {
        return (IHooks.afterRemoveLiquidity.selector, BalanceDelta.wrap(0));
    }

    function beforeSwap(address, PoolKey calldata key, SwapParams calldata params, bytes calldata)
        external
        override
        onlyByManager
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        uint256 tradeSizeAbs = _absInt256(params.amountSpecified);
        PoolId poolId = key.toId();

        // ---- Arbitrum large-swap delay (MEV-resistant timing control) ----
        if (block.chainid == CHAIN_ID_ARBITRUM_ONE && tradeSizeAbs >= arbitrumLargeSwapThresholdAbs) {
            uint64 last = lastArbitrumLargeSwapTs[poolId];
            uint64 earliestAllowed = last == 0 ? uint64(block.timestamp) : last + arbitrumLargeSwapMinDelaySeconds;
            if (last != 0 && block.timestamp < earliestAllowed) {
                revert ArbitrumLargeSwapDelayNotSatisfied(last, earliestAllowed, block.timestamp);
            }
            // Update after passing the timing gate.
            lastArbitrumLargeSwapTs[poolId] = uint64(block.timestamp);
        }

        // ---- Chain-specific fee logic (dynamic fee pools only) ----
        uint24 lpFeeOverride = 0;
        uint24 effectiveLpFee = 0;
        if (key.fee.isDynamicFee()) {
            uint256 chainId = block.chainid;
            if (chainId == CHAIN_ID_BASE) {
                uint24 fee = block.basefee <= baseCheapBlockBasefeeCeiling ? baseLpFeeLow : baseLpFeeHigh;
                lpFeeOverride = _asOverrideFee(fee);
                effectiveLpFee = fee;
            } else if (chainId == CHAIN_ID_OPTIMISM) {
                uint24 fee = _optimismLpFeeFromBasefee(block.basefee);
                lpFeeOverride = _asOverrideFee(fee);
                effectiveLpFee = fee;
            } else if (chainId == CHAIN_ID_ARBITRUM_ONE) {
                // Arbitrum uses MEV-resistant timing, but we still return an explicit fee override
                // so dynamic-fee pools behave correctly even when chainId is simulated in tests.
                lpFeeOverride = _asOverrideFee(arbitrumBaselineLpFee);
                effectiveLpFee = arbitrumBaselineLpFee;
            } else {
                effectiveLpFee = _baselineLpFeeForChain(chainId);
            }
        }

        // ---- Routing suggestions for aggregators ----
        (uint8 recommendedMode, uint256 recommendedChainId) = _recommendedModeAndChain(tradeSizeAbs);
        uint64 minDelaySeconds = recommendedMode == MODE_ARBITRUM ? arbitrumLargeSwapMinDelaySeconds : 0;

        uint8 executionMode = _executionModeFromChainId(block.chainid);
        emit RoutingSuggestion(
            block.chainid,
            poolId,
            tradeSizeAbs,
            executionMode,
            recommendedMode,
            recommendedChainId,
            minDelaySeconds,
            effectiveLpFee
        );

        return (IHooks.beforeSwap.selector, BeforeSwapDeltaLibrary.ZERO_DELTA, lpFeeOverride);
    }

    function afterSwap(address, PoolKey calldata, SwapParams calldata, BalanceDelta, bytes calldata)
        external
        override
        onlyByManager
        returns (bytes4, int128)
    {
        // Hook has no balance deltas.
        return (IHooks.afterSwap.selector, 0);
    }

    function beforeDonate(address, PoolKey calldata, uint256, uint256, bytes calldata)
        external
        pure
        override
        returns (bytes4)
    {
        return IHooks.beforeDonate.selector;
    }

    function afterDonate(address, PoolKey calldata, uint256, uint256, bytes calldata)
        external
        pure
        override
        returns (bytes4)
    {
        return IHooks.afterDonate.selector;
    }

    // ---- Internal policy helpers ----

    function _executionModeFromChainId(uint256 chainId) internal pure returns (uint8) {
        if (chainId == CHAIN_ID_BASE) return MODE_BASE;
        if (chainId == CHAIN_ID_ARBITRUM_ONE) return MODE_ARBITRUM;
        if (chainId == CHAIN_ID_OPTIMISM) return MODE_OPTIMISM;
        return MODE_UNKNOWN;
    }

    function _recommendedModeAndChain(uint256 tradeSizeAbs) internal view returns (uint8, uint256) {
        if (tradeSizeAbs >= arbitrumLargeSwapThresholdAbs) return (MODE_ARBITRUM, CHAIN_ID_ARBITRUM_ONE);
        if (tradeSizeAbs >= optimismRoutingThresholdAbs) return (MODE_OPTIMISM, CHAIN_ID_OPTIMISM);
        return (MODE_BASE, CHAIN_ID_BASE);
    }

    function _baselineLpFeeForChain(uint256 chainId) internal view returns (uint24) {
        if (chainId == CHAIN_ID_BASE) return baseBaselineLpFee;
        if (chainId == CHAIN_ID_ARBITRUM_ONE) return arbitrumBaselineLpFee;
        if (chainId == CHAIN_ID_OPTIMISM) return optimismBaselineLpFee;
        return 0;
    }

    function _optimismLpFeeFromBasefee(uint256 basefee) internal view returns (uint24) {
        // Piecewise-linear mapping between [optimismBasefeeLow, optimismBasefeeHigh].
        if (basefee <= optimismBasefeeLow) return optimismLpFeeLow;
        if (basefee >= optimismBasefeeHigh) return optimismLpFeeHigh;

        uint256 basefeeRange = optimismBasefeeHigh - optimismBasefeeLow;
        uint256 feeRange = uint256(optimismLpFeeHigh) - uint256(optimismLpFeeLow);
        uint256 scaled = (basefee - optimismBasefeeLow) * feeRange;
        uint256 fee = uint256(optimismLpFeeLow) + scaled / basefeeRange;
        if (fee > LPFeeLibrary.MAX_LP_FEE) return LPFeeLibrary.MAX_LP_FEE;
        return uint24(fee);
    }

    function _asOverrideFee(uint24 fee) internal pure returns (uint24) {
        _validateFee(fee);
        // Adds `OVERRIDE_FEE_FLAG` (0x400000) in the second-highest bit of the LP fee.
        return fee | LPFeeLibrary.OVERRIDE_FEE_FLAG;
    }

    function _validateFee(uint24 fee) internal pure {
        if (!LPFeeLibrary.isValid(fee)) revert InvalidFee(fee);
    }

    function _absInt256(int256 x) internal pure returns (uint256) {
        if (x == type(int256).min) return uint256(type(int256).max) + 1;
        return uint256(x >= 0 ? x : -x);
    }
}

