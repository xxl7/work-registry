// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;
import {Script, console} from "forge-std/Script.sol";
import {WorkRegistryV3} from "../src/WorkRegistryV3.sol";

contract DeployV3 is Script {
    function run() external {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        address token = vm.envAddress("WORK_TOKEN");
        address ownerAddr = vm.envAddress("OWNER_ADDR");

        vm.startBroadcast(pk);
        WorkRegistryV3 v3 = new WorkRegistryV3(token, ownerAddr);
        vm.stopBroadcast();
        console.log("WorkRegistryV3:", address(v3));
    }
}
