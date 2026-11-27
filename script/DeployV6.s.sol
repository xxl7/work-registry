// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {WorkRegistryV6} from "../src/WorkRegistryV6.sol";

contract DeployV6 is Script {
    function run() external {
        // 1. Читаем адрес токена WORK из .env (обязательно)
        address workToken = vm.envAddress("WORK_TOKEN");
        
        // 2. Читаем адрес владельца из .env. 
        // Если OWNER_ADDRESS не задан, владельцем станет адрес деплоера (msg.sender)
        address owner = vm.envOr("OWNER_ADDRESS", msg.sender);
        
        console.log("=== Deploying WorkRegistryV6 ===");
        console.log("WorkToken address:", workToken);
        console.log("Owner address:    ", owner);

        vm.startBroadcast();

        // Передаем ДВА аргумента
        WorkRegistryV6 registry = new WorkRegistryV6(workToken, owner);

        vm.stopBroadcast();

        console.log("=================================");
        console.log("WorkRegistryV6 deployed at:", address(registry));
    }
}