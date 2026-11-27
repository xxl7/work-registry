// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {WorkToken} from "../src/WorkToken.sol";
import {WorkRegistryV6} from "../src/WorkRegistryV6.sol";

/// @dev V6.10 deploy. `SAFE` — DEFAULT_ADMIN_ROLE токена и owner реестра;
///      `FOUNDER_VESTING` — контракт вестинга founder-аллокации.
///      Если `WORK_TOKEN` задан, новый токен не деплоится (используется он).
///      MINTER_ROLE реестру НЕ выдаётся: награды финансируются эскроу.
contract DeployV6 is Script {
    function run() external {
        address safe = vm.envAddress("SAFE");
        address founderVesting = vm.envAddress("FOUNDER_VESTING");
        require(safe != address(0), "SAFE=0");
        address workToken = vm.envOr("WORK_TOKEN", address(0));

        vm.startBroadcast();

        if (workToken == address(0)) {
            // initialAdmin = Safe, founderVesting = VestingWallet.
            WorkToken token = new WorkToken(safe, founderVesting);
            workToken = address(token);
            console.log("WorkToken deployed:", workToken);
        } else {
            console.log("WorkToken (existing):", workToken);
        }

        // owner реестра = Safe.
        WorkRegistryV6 registry = new WorkRegistryV6(workToken, safe);

        vm.stopBroadcast();

        console.log("WorkRegistryV6 deployed:", address(registry));
        console.log("owner (Safe):", safe);
    }
}
