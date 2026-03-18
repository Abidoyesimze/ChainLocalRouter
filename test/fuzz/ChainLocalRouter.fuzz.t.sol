// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {ChainLocalRouter} from "../../src/ChainLocalRouter.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";

contract ChainLocalRouterExpose is ChainLocalRouter {
    constructor(
        IPoolManager poolManager_,
        uint256 arbitrumLargeSwapThresholdAbs_,
        uint64 arbitrumLargeSwapMinDelaySeconds_,
        uint256 baseCheapBlockBasefeeCeiling_,
        uint24 baseLpFeeLow_,
        uint24 baseLpFeeHigh_,
        uint256 optimismBasefeeLow_,
        uint256 optimismBasefeeHigh_,
        uint24 optimismLpFeeLow_,
        uint24 optimismLpFeeHigh_,
        uint24 arbitrumBaselineLpFee_,
        uint24 optimismBaselineLpFee_,
        uint24 baseBaselineLpFee_,
        uint256 optimismRoutingThresholdAbs_
    )
        ChainLocalRouter(
            poolManager_,
            arbitrumLargeSwapThresholdAbs_,
            arbitrumLargeSwapMinDelaySeconds_,
            baseCheapBlockBasefeeCeiling_,
            baseLpFeeLow_,
            baseLpFeeHigh_,
            optimismBasefeeLow_,
            optimismBasefeeHigh_,
            optimismLpFeeLow_,
            optimismLpFeeHigh_,
            arbitrumBaselineLpFee_,
            optimismBaselineLpFee_,
            baseBaselineLpFee_,
            optimismRoutingThresholdAbs_
        )
    {}

    function exposeAbsInt256(int256 x) external pure returns (uint256) {
        return _absInt256(x);
    }

    function exposeOptimismLpFeeFromBasefee(uint256 basefee) external view returns (uint24) {
        return _optimismLpFeeFromBasefee(basefee);
    }

    function exposeRecommendedModeAndChain(uint256 tradeSizeAbs) external view returns (uint8, uint256) {
        return _recommendedModeAndChain(tradeSizeAbs);
    }
}

contract ChainLocalRouterFuzzTest is Test {
    uint256 constant CHAIN_ID_BASE = 8453;
    uint256 constant CHAIN_ID_ARBITRUM_ONE = 42161;
    uint256 constant CHAIN_ID_OPTIMISM = 10;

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

    ChainLocalRouterExpose internal hook;

    function setUp() public {
        hook = new ChainLocalRouterExpose(
            IPoolManager(address(0xBEEF)),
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

    function testFuzz_absInt256(int256 x) public {
        uint256 got = hook.exposeAbsInt256(x);

        uint256 expected;
        if (x == type(int256).min) {
            expected = uint256(type(int256).max) + 1;
        } else if (x >= 0) {
            expected = uint256(x);
        } else {
            expected = uint256(-x);
        }
        assertEq(got, expected);
    }

    function testFuzz_recommendedModeAndChain(uint256 tradeSizeAbs) public view {
        (uint8 mode, uint256 chainId) = hook.exposeRecommendedModeAndChain(tradeSizeAbs);
        if (tradeSizeAbs >= ARB_THRESHOLD) {
            assertEq(mode, 2); // MODE_ARBITRUM
            assertEq(chainId, CHAIN_ID_ARBITRUM_ONE);
        } else if (tradeSizeAbs >= OPT_ROUTING_THRESHOLD) {
            assertEq(mode, 3); // MODE_OPTIMISM
            assertEq(chainId, CHAIN_ID_OPTIMISM);
        } else {
            assertEq(mode, 1); // MODE_BASE
            assertEq(chainId, CHAIN_ID_BASE);
        }
    }

    function testFuzz_optimismLpFee_bounds(uint256 basefee) public view {
        vm.assume(basefee >= OPT_LOW && basefee <= OPT_HIGH);
        uint24 fee = hook.exposeOptimismLpFeeFromBasefee(basefee);
        assertTrue(fee >= OPT_FEE_LOW);
        assertTrue(fee <= OPT_FEE_HIGH);
        assertTrue(LPFeeLibrary.isValid(fee));
    }

    function testFuzz_optimismLpFee_monotonic(uint256 a, uint256 b) public view {
        vm.assume(a >= OPT_LOW && a <= OPT_HIGH);
        vm.assume(b >= OPT_LOW && b <= OPT_HIGH);

        uint24 fa = hook.exposeOptimismLpFeeFromBasefee(a);
        uint24 fb = hook.exposeOptimismLpFeeFromBasefee(b);

        if (a <= b) {
            assertTrue(fa <= fb);
        } else {
            assertTrue(fb <= fa);
        }
    }
}

