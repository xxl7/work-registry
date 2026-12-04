// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import "forge-std/Script.sol";
import "@openzeppelin/contracts/finance/VestingWallet.sol";
import "../src/WorkToken.sol";
import "../src/WorkRegistryV2.sol";

contract Deploy is Script {
    function run() external {
        address deployer = msg.sender;
        address treasury = 0x5735b6632E89078A44f70e88233D5430E2a55D61;
        vm.startBroadcast();

        // 1. VestingWallet на 12 месяцев (start = сейчас, duration = 365 days)
        VestingWallet vesting = new VestingWallet(deployer, uint64(block.timestamp), uint64(365 days));

        // 2. WorkToken: 10M уходят на vesting
        WorkToken token = new WorkToken(deployer, address(vesting));

        // 3. WorkRegistryV2
        WorkRegistryV2 registry = new WorkRegistryV2(address(token), treasury);

        // 4. Дать registry роль минтера
        token.grantRole(token.MINTER_ROLE(), address(registry));

        // 5. Забрать у деплоера роль минтера (опционально, для чистоты)
        token.revokeRole(token.MINTER_ROLE(), deployer);

        vm.stopBroadcast();

        console.log("VestingWallet:", address(vesting));
        console.log("WorkToken:", address(token));
        console.log("WorkRegistryV2:", address(registry));
    }
}
