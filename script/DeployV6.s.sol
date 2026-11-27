// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {VestingWallet} from "@openzeppelin/contracts/finance/VestingWallet.sol";
import {WorkToken} from "../src/WorkToken.sol";
import {WorkRegistryV6} from "../src/WorkRegistryV6.sol";

/// @dev V6.10.1 deploy (эскроу-модель, реестру MINTER_ROLE НЕ выдаётся).
///      ENV-переменные (только имена):
///        SAFE            — DEFAULT_ADMIN_ROLE токена и owner реестра
///                          (alias: OWNER_ADDR, если SAFE не задан);
///        FOUNDER_VESTING — контракт вестинга founder-аллокации; если не
///                          задан — деплоится VestingWallet(founder, now, 365d);
///        FOUNDER         — бенефициар founder-аллокации (по умолчанию = SAFE);
///        WORK_TOKEN      — уже задеплоенный токен (если задан — новый не деплоим).
///      Founder allocation 10M минтится в конструкторе WorkToken и роли
///      MINTER_ROLE не требует.
contract DeployV6 is Script {
    function run() external {
        address safe = vm.envOr("SAFE", vm.envOr("OWNER_ADDR", address(0)));
        require(safe != address(0), "SAFE/OWNER_ADDR not set");

        address founderVesting = vm.envOr("FOUNDER_VESTING", address(0));
        address workToken = vm.envOr("WORK_TOKEN", address(0));

        vm.startBroadcast();

        // 1. VestingWallet: founder-аллокация на 12 месяцев.
        if (founderVesting == address(0)) {
            address founder = vm.envOr("FOUNDER", safe);
            VestingWallet vesting = new VestingWallet(founder, uint64(block.timestamp), uint64(365 days));
            founderVesting = address(vesting);
            console.log("VestingWallet deployed:", founderVesting);
            console.log("VestingWallet founder:", founder);
        } else {
            console.log("VestingWallet (existing):", founderVesting);
        }

        // 2. WorkToken: 10M -> founderVesting, initialAdmin = Safe.
        if (workToken == address(0)) {
            WorkToken token = new WorkToken(safe, founderVesting);
            workToken = address(token);
            console.log("WorkToken deployed:", workToken);
        } else {
            console.log("WorkToken (existing):", workToken);
        }

        // 3. WorkRegistryV6: owner = Safe. MINTER_ROLE реестру не выдаётся.
        WorkRegistryV6 registry = new WorkRegistryV6(workToken, safe);

        vm.stopBroadcast();

        console.log("WorkRegistryV6 deployed:", address(registry));
        console.log("token (WORK):", workToken);
        console.log("owner (Safe):", safe);
        console.log("MINTER_ROLE: not granted to registry (escrow model)");
    }
}
