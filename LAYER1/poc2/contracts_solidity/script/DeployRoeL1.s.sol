// SPDX-License-Identifier: Apache-2.0
pragma solidity ^0.8.20;

import "forge-std/Script.sol";
import "../src/RoeRegistry.sol";
import "../src/RoeVerifier.sol";
import "../src/RoeCommandLog.sol";

/**
 * @title  DeployRoeL1 — PoC2 L1 deploy (single swarm).
 * @notice nonce 0 → RoeRegistry (0x5FbDB2…) · nonce 1 → RoeVerifier (0xe7f1725E…)
 *         · nonce 2 → RoeCommandLog (0x9fE46736…) · nonce 3 → setVerifier (call).
 *         Clean chain, owner (anvil[0]) at nonce 0 → deterministic addresses.
 *         STARK_VERIFIER_ADDR is a placeholder the constructor stores; up.sh [2b]
 *         re-points it to the real GPS verifier via setStarkVerifier.
 */
contract DeployRoeL1 is Script {
    function run() external {
        address commanderAddr = vm.envAddress("COMMANDER_ADDR");

        vm.startBroadcast();
        address deployer = msg.sender;

        address roeCore = vm.envOr("STARKNET_CORE_ADDR_ROE", address(0));
        require(roeCore != address(0), "DeployRoeL1: STARKNET_CORE_ADDR_ROE unset");
        console2.log("RoE core:", roeCore);

        RoeRegistry registry = new RoeRegistry(deployer, commanderAddr, roeCore);          // nonce 0
        console2.log("RoeRegistry      deployed at:", address(registry));

        address roeRelay      = vm.envAddress("ROE_RELAY_ADDR");
        address starkVerifier = vm.envAddress("STARK_VERIFIER_ADDR");
        RoeVerifier verifier = new RoeVerifier(deployer, address(registry), roeRelay, starkVerifier);  // nonce 1
        console2.log("RoeVerifier      deployed at:", address(verifier));

        RoeCommandLog commandLog = new RoeCommandLog(address(registry), commanderAddr);    // nonce 2
        console2.log("RoeCommandLog    deployed at:", address(commandLog));

        registry.setVerifier(address(verifier));                                           // nonce 3 (call)
        console2.log("RoeRegistry.verifier set to RoeVerifier address");

        vm.stopBroadcast();

        console2.log("");
        console2.log("======== RoE L1 deployment summary ========");
        console2.log("RoeRegistry:",   address(registry));
        console2.log("RoeVerifier:",   address(verifier));
        console2.log("RoeCommandLog:", address(commandLog));
        console2.log("Owner:",         deployer);
        console2.log("Commander:",     commanderAddr);
        console2.log("Relay:",         roeRelay);
    }
}