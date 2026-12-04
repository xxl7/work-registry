// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {SeedVRFRegistry} from "../src/SeedVRFRegistry.sol";

interface IVRFCoordinatorV2_5Sub {
    function createSubscription() external returns (uint256 subId);
    function addConsumer(uint256 subId, address consumer) external;
    function fundSubscriptionWithNative(uint256 subId) external payable;
}

/// @dev Деплой VRF-варианта реестра на Chainlink VRF v2.5 (Sepolia, live).
///      ENV (forge грузит .env сам):
///        PRIVATE_KEY     — broadcaster (через --private-key в команде);
///        SAFE/OWNER_ADDR — owner нового реестра (принято: Safe 2-of-3!);
///        WORK_TOKEN      — существующий токен (переиспользуем 0xAa6A…);
///        VRF_SUB_FUND    — стартовый нативный баланс подписки (дефолт 0.1 ether);
///        VRF_SUB_ID      — ОПЦИОНАЛЬНО: уже созданная подписка (например,
///                          отдельным cast send createSubscription) — тогда
///                          создание пропускается и используется этот subId.
///      Один запуск = вся связка в одной broadcast-транзакции:
///        createSubscription() -> деплой SeedVRFRegistry(owner=SAFE, subId)
///        -> addConsumer -> fundSubscriptionWithNative.
///      Владелец подписки — broadcaster EOA (addConsumer требует sub-owner);
///      это НЕ влияет на owner реестра (Safe) и на исполнение VRF. Потеря
///      ключа EOA означает только потерю управления составом consumers.
///      НЕ убирать broadcast-флаг: команда по умолчанию делает dry-run.
contract DeployVRF is Script {
    // Sepolia, Chainlink VRF v2.5 (live 2026-12-04, координатор верифицирован)
    address constant COORDINATOR = 0x9DdfaCa8183c41ad55329BdeeD9F6A8d53168B1B;
    // keyHash 500 gwei (live-доки; реальный запрос проверит его на месте —
    // при неверном keyHash ensureVrfSeed мягко уйдёт в blockhash-фоллбэк)
    bytes32 constant KEY_HASH = 0x787d74caea10b2b357790d5b5247c2f63d1d91572a9846f780606e4d953677ae;
    // нативная оплата: не требует LINK в тестнете
    bool constant NATIVE_PAYMENT = true;

    function run() external {
        address safe = vm.envOr("SAFE", vm.envOr("OWNER_ADDR", address(0)));
        require(safe != address(0), "SAFE/OWNER_ADDR not set");
        address workToken = vm.envOr("WORK_TOKEN", address(0));
        require(workToken != address(0), "WORK_TOKEN not set");
        uint256 fund = vm.envOr("VRF_SUB_FUND", uint256(0.1 ether));

        vm.startBroadcast();

        // 1. Подписка v2.5 (uint256 subId). Если VRF_SUB_ID задан — подписка
        //    уже существует (например, создана отдельным cast send).
        uint256 subId = vm.envOr("VRF_SUB_ID", uint256(0));
        if (subId == 0) {
            subId = IVRFCoordinatorV2_5Sub(COORDINATOR).createSubscription();
            console.log("VRF subscription created:", subId);
        } else {
            console.log("VRF subscription (existing):", subId);
        }

        // 2. Реестр: owner = Safe с рождения, subId вшит immutable.
        SeedVRFRegistry registry = new SeedVRFRegistry(workToken, safe, COORDINATOR, subId, KEY_HASH, NATIVE_PAYMENT);
        console.log("SeedVRFRegistry deployed:", address(registry));
        console.log("registry owner (Safe):", safe);

        // 3. Реестр — consumer подписки.
        IVRFCoordinatorV2_5Sub(COORDINATOR).addConsumer(subId, address(registry));
        console.log("consumer added:", address(registry));

        // 4. Нативный баланс подписки.
        IVRFCoordinatorV2_5Sub(COORDINATOR).fundSubscriptionWithNative{value: fund}(subId);
        console.log("subscription funded with native:", fund);

        vm.stopBroadcast();

        // 5. Пост-проверки (view, читаются из реестра).
        console.log("== verify ==");
        console.log("registry.vrfSubId:", registry.vrfSubId());
        console.log("registry.vrfCoordinator:", registry.vrfCoordinator());
        console.log("registry.vrfNativePayment:", registry.vrfNativePayment());
        console.log("registry.owner:", registry.owner());
    }
}
