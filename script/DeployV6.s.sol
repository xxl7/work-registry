// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {VestingWallet} from "@openzeppelin/contracts/finance/VestingWallet.sol";
import {WorkToken} from "../src/WorkToken.sol";
import {WorkRegistryV6} from "../src/WorkRegistryV6.sol";

/// @dev V6.11 deploy (эскроу-модель: реестр НЕ минтит награды; MINTER_ROLE
///      ему не выдаётся). ENV (только имена):
///        SAFE            — DEFAULT_ADMIN_ROLE токена и owner реестра
///                          (alias: OWNER_ADDR по умолчанию);
///        FOUNDER_VESTING — контракт вестинга founder-аллокации (нужен только
///                          при ДЕПЛОЕ нового токена; иначе игнорируется);
///        FOUNDER         — бенефициар founder-аллокации (по умолчанию = SAFE);
///        WORK_TOKEN      — уже задеплоенный токен (если задан — новый не деплоим).
///      MINTER_ROLE: founder allocation минтится в конструкторе и роли не
///      требует; реестр награды минтит НЕ через токен, а через эскроу.
///      Скрипт пытается отозвать MINTER_ROLE у deployer/SAFE, только если
///      broadcaster владеет DEFAULT_ADMIN_ROLE токена; иначе пишет TODO.
contract DeployV6 is Script {
    function run() external {
        address safe = vm.envOr("SAFE", vm.envOr("OWNER_ADDR", address(0)));
        require(safe != address(0), "SAFE/OWNER_ADDR not set");

        address founderVesting = vm.envOr("FOUNDER_VESTING", address(0));
        address workToken = vm.envOr("WORK_TOKEN", address(0));

        vm.startBroadcast();

        // 1-2. Токен: переиспользуем существующий или деплоим новый.
        if (workToken == address(0)) {
            if (founderVesting == address(0)) {
                address founder = vm.envOr("FOUNDER", safe);
                VestingWallet vesting = new VestingWallet(founder, uint64(block.timestamp), uint64(365 days));
                founderVesting = address(vesting);
                console.log("VestingWallet deployed:", founderVesting);
                console.log("VestingWallet founder:", founder);
            } else {
                console.log("VestingWallet (existing):", founderVesting);
            }
            WorkToken token = new WorkToken(safe, founderVesting);
            workToken = address(token);
            console.log("WorkToken deployed:", workToken);
        } else {
            console.log("WorkToken (existing):", workToken);
        }

        // 3. WorkRegistryV6: owner = Safe. Реестр награды минтит НЕ через токен.
        WorkRegistryV6 registry = new WorkRegistryV6(workToken, safe);

        // 4. MINTER_ROLE hygiene. Реестр не нуждается в MINTER_ROLE.
        WorkToken wt = WorkToken(workToken);
        bytes32 minterRole = wt.MINTER_ROLE();
        if (wt.hasRole(wt.DEFAULT_ADMIN_ROLE(), msg.sender)) {
            if (wt.hasRole(minterRole, msg.sender)) {
                wt.revokeRole(minterRole, msg.sender);
                console.log("MINTER_ROLE revoked from deployer");
            }
            if (safe != msg.sender && wt.hasRole(minterRole, safe)) {
                wt.revokeRole(minterRole, safe);
                console.log("MINTER_ROLE revoked from SAFE");
            }
            console.log("MINTER_ROLE hygiene: done");
        } else {
            console.log("TODO: deployer is not token DEFAULT_ADMIN_ROLE.");
            console.log("      SAFE must revoke MINTER_ROLE (escrow model needs none).");
        }

        vm.stopBroadcast();

        console.log("WorkRegistryV6 deployed:", address(registry));
        console.log("token (WORK):", workToken);
        console.log("owner (Safe):", safe);
    }
}
