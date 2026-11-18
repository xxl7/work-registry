// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;
import {Script, console} from "forge-std/Script.sol";
import {WorkRegistryV4} from "../src/WorkRegistryV4.sol";

contract DeployV4 is Script {
    function run() external {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        address token = vm.envAddress("WORK_TOKEN");
        address ownerAddr = vm.envAddress("OWNER_ADDR");

        vm.startBroadcast(pk);
        WorkRegistryV4 v4 = new WorkRegistryV4(token, ownerAddr);
        vm.stopBroadcast();
        console.log("WorkRegistryV4:", address(v4));
    }
}
