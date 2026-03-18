// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";

import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";

import {ChainLocalRouter} from "../../src/ChainLocalRouter.sol";

contract ChainLocalRouterUnitTest is Test {
    // ---- Chain IDs ----
    uint256 constant CHAIN_ID_BASE = 8453;
    uint256 constant CHAIN_ID_ARBITRUM_ONE = 42161;
    uint256 constant CHAIN_ID_OPTIMISM = 10;

    // ---- Policy knobs (must match ctor params below) ----
    uint256 constant ARB_THRESHOLD = 1_000 ether;
    uint64 constant ARB_DELAY = 30;

    uint256 constant BASE_CEILING = 2 gwei;
    uint24 constant BASE_FEE_LOW = 2_500;
    uint24 constant BASE_FEE_HIGH = 10_000;

    uint256 constant OPT_LOW = 1 gwei;
    uint256 constant OPT_HIGH = 5 gwei;
    uint24 constant OPT_FEE_LOW = 2_000;
    uint24 constant OPT_FEE_HIGH = 8_000;

    uint24 constant ARB_BASELINE_FEE = 3_000;
    uint24 constant OPT_BASELINE_FEE = 2_000;
    uint24 constant BASE_BASELINE_FEE = 2_500;

    uint256 constant OPT_ROUTING_THRESHOLD = 500 ether;

    address constant POOL_MANAGER = address(0xBEEF);

    ChainLocalRouter internal hook;

    function setUp() public {
        hook = new ChainLocalRouter(
            IPoolManager(POOL_MANAGER),
            ARB_THRESHOLD,
            ARB_DELAY,
            BASE_CEILING,
            BASE_FEE_LOW,
            BASE_FEE_HIGH,
            OPT_LOW,
            OPT_HIGH,
            OPT_FEE_LOW,
            OPT_FEE_HIGH,
            ARB_BASELINE_FEE,
            OPT_BASELINE_FEE,
            BASE_BASELINE_FEE,
            OPT_ROUTING_THRESHOLD
        );
    }

    function _dynamicKey() internal view returns (PoolKey memory key) {
        // Currency ordering must be ascending numerically.
        Currency c0 = Currency.wrap(address(0x100));
        Currency c1 = Currency.wrap(address(0x101));
        key = PoolKey({
            currency0: c0,
            currency1: c1,
            fee: LPFeeLibrary.DYNAMIC_FEE_FLAG,
            tickSpacing: 60,
            hooks: IHooks(address(hook))
        });
    }

    function _swapExactIn(uint256 amountAbs) internal pure returns (SwapParams memory) {
        return SwapParams({zeroForOne: true, amountSpecified: -int256(amountAbs), sqrtPriceLimitX96: 0});
    }

    function test_absInt256_minValue_doesNotRevert_unknownChain() public {
        vm.chainId(1);
        vm.prank(POOL_MANAGER);

        PoolKey memory key = _dynamicKey();
        SwapParams memory params = SwapParams({
            zeroForOne: true,
            amountSpecified: type(int256).min,
            sqrtPriceLimitX96: 0
        });

        (bytes4 sel, , uint24 feeOverride) = hook.beforeSwap(address(this), key, params, "");
        assertEq(sel, IHooks.beforeSwap.selector);
        assertEq(feeOverride, 0);
    }

    function test_routingSuggestion_modes_byTradeSize() public {
        // Unknown chain => executionMode=MODE_UNKNOWN, but recommendedMode should still reflect trade size.
        vm.chainId(1);

        PoolKey memory key = _dynamicKey();

        // tradeSize >= ARB_THRESHOLD => recommend Arbitrum.
        vm.recordLogs();
        vm.prank(POOL_MANAGER);
        hook.beforeSwap(address(this), key, _swapExactIn(ARB_THRESHOLD), "");
        (, uint8 recMode) = _decodeRoutingSuggestionSimpler();
        assertEq(recMode, 2); // MODE_ARBITRUM

        // tradeSize >= OPT_ROUTING_THRESHOLD => recommend Optimism.
        vm.recordLogs();
        vm.prank(POOL_MANAGER);
        hook.beforeSwap(address(this), key, _swapExactIn(OPT_ROUTING_THRESHOLD), "");
        (, recMode) = _decodeRoutingSuggestionSimpler();
        assertEq(recMode, 3); // MODE_OPTIMISM

        // Below both => recommend Base.
        vm.recordLogs();
        vm.prank(POOL_MANAGER);
        hook.beforeSwap(address(this), key, _swapExactIn(OPT_ROUTING_THRESHOLD - 1), "");
        (, recMode) = _decodeRoutingSuggestionSimpler();
        assertEq(recMode, 1); // MODE_BASE
    }

    function _decodeRoutingSuggestionSimpler() internal view returns (uint8 executionMode, uint8 recommendedMode) {
        bytes32 routingTopic = keccak256(
            "RoutingSuggestion(uint256,bytes32,uint256,uint8,uint8,uint256,uint64,uint24)"
        );

        Vm.Log[] memory entries = vm.getRecordedLogs();
        for (uint256 i = 0; i < entries.length; i++) {
            if (entries[i].topics[0] == routingTopic) {
                (
                    uint256 tradeSizeAbs,
                    uint8 execMode,
                    uint8 recMode,
                    uint256 recommendedChainId,
                    uint64 minDelaySeconds,
                    uint24 effectiveLpFee
                ) = abi.decode(entries[i].data, (uint256, uint8, uint8, uint256, uint64, uint24));
                tradeSizeAbs;
                recommendedChainId;
                minDelaySeconds;
                effectiveLpFee;
                return (execMode, recMode);
            }
        }
        revert("ROUTING_SUGGESTION_NOT_FOUND");
    }

    function test_baseChainFeeOverride_cheapBlock() public {
        vm.chainId(CHAIN_ID_BASE);
        vm.fee(BASE_CEILING); // <= ceiling => low fee

        PoolKey memory key = _dynamicKey();
        SwapParams memory params = _swapExactIn(100 ether);

        vm.prank(POOL_MANAGER);
        (, , uint24 feeOverride) = hook.beforeSwap(address(this), key, params, "");
        uint24 expected = BASE_FEE_LOW | LPFeeLibrary.OVERRIDE_FEE_FLAG;
        assertEq(feeOverride, expected);
    }

    function test_baseChainFeeOverride_expensiveBlock() public {
        vm.chainId(CHAIN_ID_BASE);
        vm.fee(BASE_CEILING + 1); // > ceiling => high fee

        PoolKey memory key = _dynamicKey();
        SwapParams memory params = _swapExactIn(100 ether);

        vm.prank(POOL_MANAGER);
        (, , uint24 feeOverride) = hook.beforeSwap(address(this), key, params, "");
        uint24 expected = BASE_FEE_HIGH | LPFeeLibrary.OVERRIDE_FEE_FLAG;
        assertEq(feeOverride, expected);
    }

    function test_optimismChainFeeOverride_atUpperBound() public {
        vm.chainId(CHAIN_ID_OPTIMISM);
        vm.fee(OPT_HIGH); // >= high => optimismLpFeeHigh

        PoolKey memory key = _dynamicKey();
        SwapParams memory params = _swapExactIn(100 ether);

        vm.prank(POOL_MANAGER);
        (, , uint24 feeOverride) = hook.beforeSwap(address(this), key, params, "");
        uint24 expected = OPT_FEE_HIGH | LPFeeLibrary.OVERRIDE_FEE_FLAG;
        assertEq(feeOverride, expected);
    }

    function test_arbitrumDelay_gateBlocksSecondLargeSwap() public {
        vm.chainId(CHAIN_ID_ARBITRUM_ONE);

        PoolKey memory key = _dynamicKey();
        SwapParams memory paramsLarge = _swapExactIn(ARB_THRESHOLD);
        SwapParams memory paramsSmall = _swapExactIn(ARB_THRESHOLD - 1 ether);

        uint256 t0 = 1_000_000;
        vm.warp(t0);

        // First large swap should pass.
        vm.prank(POOL_MANAGER);
        hook.beforeSwap(address(this), key, paramsLarge, "");

        // Second large swap at same timestamp should revert.
        vm.prank(POOL_MANAGER);
        vm.expectRevert(
            abi.encodeWithSelector(
                ChainLocalRouter.ArbitrumLargeSwapDelayNotSatisfied.selector,
                uint64(t0),
                uint64(t0) + ARB_DELAY,
                t0
            )
        );
        hook.beforeSwap(address(this), key, paramsLarge, "");

        // Small swap should NOT be delayed and should succeed.
        vm.prank(POOL_MANAGER);
        hook.beforeSwap(address(this), key, paramsSmall, "");

        // After the delay window, large swap should pass again.
        vm.warp(t0 + ARB_DELAY);
        vm.prank(POOL_MANAGER);
        hook.beforeSwap(address(this), key, paramsLarge, "");
    }
}

