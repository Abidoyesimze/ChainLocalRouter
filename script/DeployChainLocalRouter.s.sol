// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.26;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";

import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";

import {ChainLocalRouter} from "../src/ChainLocalRouter.sol";

/// @notice Minimal CREATE2 deployer used for deterministic hook deployment.
contract Create2Deployer {
    function deploy(uint256 salt, bytes memory bytecode) external returns (address addr) {
        assembly ("memory-safe") {
            addr := create2(0, add(bytecode, 0x20), mload(bytecode), salt)
        }
        require(addr != address(0), "CREATE2_FAILED");
    }
}

/// @notice Deploys `ChainLocalRouter` at a mined CREATE2 address whose low bits enable
/// required Uniswap v4 hook callbacks.
///
/// @dev This repo’s tests use the same approach inside `test/integration/ChainLocalRouter.integration.t.sol`.
contract DeployChainLocalRouter is Script {
    // ---- Example policy knobs (match integration tests) ----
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

    /// @dev Required callback permissions low-bits.
    /// Specifically: `afterInitialize | beforeSwap | afterSwap` => `0x10C0`.
    uint160 constant REQUIRED_HOOK_LOW_BITS = 0x10C0;

    /// @dev Hook address must not include `afterAddLiquidityReturnDelta` or `afterRemoveLiquidityReturnDelta`
    /// permission bits (bits 0 and 1), since this hook returns zero deltas for those callbacks.
    uint160 constant FORBIDDEN_LOW_BITS_MASK = 0x3;

    uint256 constant MAX_SALT = 1_000_000;

    function run() external {
        address poolManager = vm.envAddress("POOL_MANAGER");
        require(poolManager != address(0), "POOL_MANAGER_NOT_SET");

        // Deploy CREATE2 deployer first so its address participates in the predicted hook address.
        vm.startBroadcast();
        Create2Deployer deployer = new Create2Deployer();

        // Build full initcode for `ChainLocalRouter`.
        bytes memory initArgs = abi.encode(
            IPoolManager(poolManager),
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
        bytes memory bytecode = abi.encodePacked(type(ChainLocalRouter).creationCode, initArgs);
        bytes32 codeHash = keccak256(bytecode);

        address hookAddrWithPerms;
        for (uint256 salt = 0; salt < MAX_SALT; salt++) {
            address predicted = address(
                uint160(
                    uint256(keccak256(abi.encodePacked(bytes1(0xff), address(deployer), salt, codeHash)))
                )
            );

            uint160 predictedLowBits = uint160(predicted) & 0x3FFF; // lower 14 bits used by v4 hook validation
            bool okRequired = (predictedLowBits & REQUIRED_HOOK_LOW_BITS) == REQUIRED_HOOK_LOW_BITS;
            bool okNoForbidden = (predictedLowBits & FORBIDDEN_LOW_BITS_MASK) == 0;

            if (okRequired && okNoForbidden) {
                hookAddrWithPerms = deployer.deploy(salt, bytecode);
                break;
            }
        }

        vm.stopBroadcast();

        require(hookAddrWithPerms != address(0), "HOOK_SALT_NOT_FOUND");
        console2.logAddress(hookAddrWithPerms);
    }
}

