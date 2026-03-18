// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";

import {Deployers} from "@uniswap/v4-core/test/utils/Deployers.sol";
import {LPFeeLibrary} from "@uniswap/v4-core/src/libraries/LPFeeLibrary.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {SwapParams} from "@uniswap/v4-core/src/types/PoolOperation.sol";
import {Hooks} from "@uniswap/v4-core/src/libraries/Hooks.sol";
import {CustomRevert} from "@uniswap/v4-core/src/libraries/CustomRevert.sol";

import {ChainLocalRouter} from "../../src/ChainLocalRouter.sol";
import {IHooks} from "@uniswap/v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "@uniswap/v4-core/src/libraries/StateLibrary.sol";

// Minimal CREATE2 deployer for deterministic hook addresses in tests.
contract Create2Deployer {
    function deploy(uint256 salt, bytes memory bytecode) external returns (address addr) {
        assembly ("memory-safe") {
            addr := create2(0, add(bytecode, 0x20), mload(bytecode), salt)
        }
        require(addr != address(0), "CREATE2_FAILED");
    }
}

contract ChainLocalRouterIntegrationTest is Deployers {
    using LPFeeLibrary for uint24;
    using StateLibrary for IPoolManager;

    // Policy knobs (used for both hook deployment + assertions)
    uint256 constant ARB_THRESHOLD = 10 ether;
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

    uint256 constant OPT_ROUTING_THRESHOLD = 5 ether;

    uint256 constant CHAIN_ID_BASE = 8453;
    uint256 constant CHAIN_ID_ARBITRUM_ONE = 42161;
    uint256 constant CHAIN_ID_OPTIMISM = 10;

    ChainLocalRouter internal hookImpl;
    PoolKey internal dynamicKey;
    address internal hookAddrWithPerms;

    bytes32 internal constant ROUTING_TOPIC =
        keccak256("RoutingSuggestion(uint256,bytes32,uint256,uint8,uint8,uint256,uint64,uint24)");
    bytes32 internal constant SWAP_TOPIC = keccak256("Swap(bytes32,address,int128,int128,uint160,uint128,int24,uint24)");

    struct SwapObservation {
        uint24 swapFee;
        uint256 tradeSizeAbs;
        uint8 executionMode;
        uint8 recommendedMode;
        uint256 recommendedChainId;
        uint64 minDelaySeconds;
        uint24 effectiveLpFee;
    }

    function setUp() public {
        deployFreshManagerAndRouters();
        deployMintAndApprove2Currencies();

        // Deploy the hook at a deterministic address whose low-bits satisfy v4 `Hooks` permissioning.
        // This must be a real deployment (not `vm.etch`), otherwise constructor-set storage (thresholds/fees)
        // would remain zero and the hook's policy logic would be incorrect.
        Create2Deployer deployer = new Create2Deployer();

        // Required low-bits are: afterInitialize (1<<12=0x1000) | beforeSwap (1<<7=0x80) | afterSwap (1<<6=0x40).
        uint160 requiredBits = uint160(0x10C0);

        bytes memory bytecode = abi.encodePacked(
            type(ChainLocalRouter).creationCode,
            abi.encode(
                IPoolManager(address(manager)),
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
            )
        );

        bytes32 codeHash = keccak256(bytecode);
        for (uint256 salt = 0; salt < 100000; salt++) {
            address predicted = address(
                uint160(
                    uint256(
                        keccak256(abi.encodePacked(bytes1(0xff), address(deployer), salt, codeHash))
                    )
                )
            );
            uint160 predictedLowBits = uint160(predicted) & uint160(0x3FFF); // lower 14 bits
            // Ensure required callback permissions are enabled.
            // Additionally, clear the "after add/remove liquidity returns delta" bits (0 and 1),
            // which would otherwise make `Hooks.isValidHookAddress` revert since our hook doesn't enable
            // the corresponding action flags (bit 10 and bit 8 respectively).
            if ((predictedLowBits & requiredBits) == requiredBits && (predictedLowBits & uint160(0x3)) == 0) {
                hookAddrWithPerms = deployer.deploy(salt, bytecode);
                break;
            }
        }
        require(hookAddrWithPerms != address(0), "HOOK_ADDRESS_NOT_FOUND");
        hookImpl = ChainLocalRouter(hookAddrWithPerms);

        // Initialize a dynamic-fee pool (key.fee == DYNAMIC_FEE_FLAG).
        (dynamicKey,) = initPoolAndAddLiquidity(currency0, currency1, IHooks(hookAddrWithPerms), LPFeeLibrary.DYNAMIC_FEE_FLAG, SQRT_PRICE_1_1);

        (uint160 sqrtPriceX96,,,) = manager.getSlot0(dynamicKey.toId());
        assertEq(sqrtPriceX96, SQRT_PRICE_1_1);
    }

    function _swapAndObserve(uint256 amountAbs, bool zeroForOne) internal returns (SwapObservation memory obs) {
        vm.recordLogs();

        // exact input: amountSpecified is negative
        swap(dynamicKey, zeroForOne, -int256(amountAbs), new bytes(0));

        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = 0; i < logs.length; i++) {
            if (logs[i].topics[0] == SWAP_TOPIC) {
                (, , , , , obs.swapFee) = abi.decode(logs[i].data, (int128, int128, uint160, uint128, int24, uint24));
            }
            if (logs[i].topics[0] == ROUTING_TOPIC) {
                (
                    obs.tradeSizeAbs,
                    obs.executionMode,
                    obs.recommendedMode,
                    obs.recommendedChainId,
                    obs.minDelaySeconds,
                    obs.effectiveLpFee
                ) = abi.decode(logs[i].data, (uint256, uint8, uint8, uint256, uint64, uint24));
            }
        }

        return obs;
    }

    function test_baseChain_feeOverride_cheapBlocks() public {
        vm.chainId(CHAIN_ID_BASE);
        vm.fee(BASE_CEILING); // "cheap"

        // trade size < ARB_THRESHOLD and < OPT_ROUTING_THRESHOLD => recommend Base
        uint256 amountAbs = 2 ether;
        SwapObservation memory obs = _swapAndObserve(amountAbs, true);

        assertEq(obs.tradeSizeAbs, amountAbs);
        assertEq(obs.recommendedMode, 1); // MODE_BASE
        assertEq(obs.executionMode, 1); // MODE_BASE
        assertEq(obs.minDelaySeconds, 0);

        uint24 expectedLpFee = BASE_FEE_LOW;
        uint24 expectedSwapFee = expectedLpFee; // protocol fee is 0 in this v4-core test harness
        assertEq(obs.effectiveLpFee, expectedLpFee);
        assertEq(obs.swapFee, expectedSwapFee);
    }

    function test_optimismChain_feeOverride_spike() public {
        vm.chainId(CHAIN_ID_OPTIMISM);
        vm.fee(OPT_HIGH); // >= high

        // trade size < ARB_THRESHOLD but >= OPT_ROUTING_THRESHOLD => recommend Optimism
        uint256 amountAbs = OPT_ROUTING_THRESHOLD;
        SwapObservation memory obs = _swapAndObserve(amountAbs, true);

        assertEq(obs.tradeSizeAbs, amountAbs);
        assertEq(obs.recommendedMode, 3); // MODE_OPTIMISM
        assertEq(obs.executionMode, 3); // MODE_OPTIMISM
        assertEq(obs.minDelaySeconds, 0);

        uint24 expectedLpFee = OPT_FEE_HIGH;
        assertEq(obs.effectiveLpFee, expectedLpFee);
        assertEq(obs.swapFee, expectedLpFee);
    }

    function test_arbitrum_largeSwap_delayGate() public {
        vm.chainId(CHAIN_ID_ARBITRUM_ONE);

        uint256 largeAmount = ARB_THRESHOLD;

        uint256 t0 = 1_000_000;
        vm.warp(t0);

        // first large swap should succeed
        SwapObservation memory obs1 = _swapAndObserve(largeAmount, true);
        assertEq(obs1.executionMode, 2); // MODE_ARBITRUM
        assertEq(obs1.recommendedMode, 2); // MODE_ARBITRUM
        assertEq(obs1.minDelaySeconds, ARB_DELAY);
        assertEq(obs1.effectiveLpFee, ARB_BASELINE_FEE);

        // second large swap right away should revert
        bytes memory innerReason = abi.encodeWithSelector(
            ChainLocalRouter.ArbitrumLargeSwapDelayNotSatisfied.selector,
            uint64(t0),
            uint64(t0) + ARB_DELAY,
            t0
        );
        bytes memory details = abi.encodePacked(Hooks.HookCallFailed.selector);
        vm.expectRevert(
            abi.encodeWithSelector(
                CustomRevert.WrappedError.selector,
                hookAddrWithPerms,
                IHooks.beforeSwap.selector,
                innerReason,
                details
            )
        );

        // exact input: negative amount
        swap(dynamicKey, true, -int256(largeAmount), new bytes(0));

        // after delay window, large swap should succeed again
        vm.warp(t0 + ARB_DELAY);
        // Swap in the opposite direction to avoid `PriceLimitAlreadyExceeded` after the first large swap
        // pushed the pool to MIN_PRICE_LIMIT.
        SwapObservation memory obs2 = _swapAndObserve(largeAmount, false);
        assertEq(obs2.executionMode, 2); // MODE_ARBITRUM
    }
}

