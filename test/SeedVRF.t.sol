// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {WorkRegistryV6Harness, WorkRegistryV6Test} from "./WorkRegistryV6.t.sol";
import {SeedVRFRegistry} from "../src/SeedVRFRegistry.sol";
import {WorkRegistryV6} from "../src/WorkRegistryV6.sol";
import {VRFCoordinatorV2_5Mock} from "@chainlink/contracts/src/v0.8/vrf/mocks/VRFCoordinatorV2_5Mock.sol";

/// @dev SeedVRF — тесты VRF-реестра (NEXT_STEPS п.3).
/// @dev Контекст решения (2026-12-04, обновлено на v2.5): Chainlink убрал
///      VRF v2/старый координатор с Sepolia (0x8103… — Goerli-привидение),
///      НО инфраструктура v2.5 жива: координатор
///      0x9DdfaCa8183c41ad55329BdeeD9F6A8d53168B1B (верифицирован), LINK
///      0x779877A7…4624789. Стратегия: live на Sepolia, затем mainnet.
///      Тесты — на официальном VRFCoordinatorV2_5Mock (chainlink-evm,
///      пин из foundry-starter-kit: 86aa5a1d34b20eda8d18fe6eb0e4882948e545ba).

uint256 constant MOCK_SUB_FUND = 1000e18; // juels LINK; хватит на сотни запросов

/// @notice Полное наследование V6-сьюта на SeedVRFRegistry.
/// @dev Официальный мок не авто-исполняет запросы — поэтому _open-override
///      после ensureVrfSeed сразу дергает fulfillRandomWords: поток всех
///      базовых тестов не меняется. Это доказывает: матрица паузы/жюри/
///      экономики не зависит от источника seed'а (blockhash -> VRF).
contract SeedVRFInheritanceTest is WorkRegistryV6Test {
    VRFCoordinatorV2_5Mock internal mock;
    uint256 internal subId;

    bytes32 internal constant KEYHASH = 0x787d74caea10b2b357790d5b5247c2f63d1d91572a9846f780606e4d953677ae; // Sepolia 500 gwei

    function setUp() public override {
        mock = new VRFCoordinatorV2_5Mock(1e16, 1e9, 1e18); // baseFee, gasPrice, weiPerUnitLink
        subId = mock.createSubscription();
        super.setUp();
        mock.addConsumer(subId, address(registry));
        mock.fundSubscription(subId, MOCK_SUB_FUND);
    }

    function _newRegistry() internal override returns (WorkRegistryV6 r) {
        // nativePayment = false: платим LINK-балансом подписки (мок тестирует
        // и этот путь); нативный путь — на live Sepolia.
        r = new SeedVRFRegistry(address(token), address(this), address(mock), subId, KEYHASH, false);
    }

    function _open(uint256 wid, uint256 pid, address who) internal override returns (uint256 did) {
        did = super._open(wid, pid, who);
        _ensureFulfilled(did);
    }

    /// @dev Самовосстанавливающийся assign: любой тест, дошедший до assignJury
    ///      (в т.ч. после апелляции/переоткрытия), сначала добывает слово VRF.
    function _assign(uint256 did) internal override {
        _ensureFulfilled(did);
        super._assign(did);
    }

    function _ensureFulfilled(uint256 did) internal {
        SeedVRFRegistry r = SeedVRFRegistry(address(registry));
        uint8 round = uint8(registry.disputeRound(did));
        bool stale = r.vrfRoundOf(did) != round;
        bool neverRequested = r.vrfRequestIdOf(did) == 0 && !r.vrfFallbackOf(did);
        if (stale || neverRequested) {
            r.ensureVrfSeed(did);
        }
        uint256 rid = r.vrfRequestIdOf(did);
        if (rid != 0 && r.vrfWordOf(rid) == 0) {
            mock.fulfillRandomWords(rid, address(registry));
        }
    }
}

/// @notice Целевые тесты VRF-политики (см. natsec SeedVRFRegistry).
/// @dev ВАЖНО: cost-выражения вычисляются ДО vm.prank — prank применяется
///      к следующему вызову, и статикколл внутри value-выражения его съедает.
contract SeedVRFSpecificTest is WorkRegistryV6Harness {
    VRFCoordinatorV2_5Mock internal mock;
    uint256 internal subId;
    SeedVRFRegistry internal vrfRegistry;

    bytes32 internal constant KEYHASH = 0x787d74caea10b2b357790d5b5247c2f63d1d91572a9846f780606e4d953677ae; // Sepolia 500 gwei

    function setUp() public override {
        mock = new VRFCoordinatorV2_5Mock(1e16, 1e9, 1e18);
        subId = mock.createSubscription();
        super.setUp();
        mock.addConsumer(subId, address(registry));
        mock.fundSubscription(subId, MOCK_SUB_FUND);
        vrfRegistry = SeedVRFRegistry(address(registry));
    }

    function _newRegistry() internal override returns (WorkRegistryV6 r) {
        r = new SeedVRFRegistry(address(token), address(this), address(mock), subId, KEYHASH, false);
    }

    function _dispute(bool ensureSeed) internal returns (uint256 did) {
        uint256 pid = _project();
        uint256 wid = _work(pid);
        vm.prank(validator);
        registry.validateWork(wid, 0, 0, false); // reject -> спор автора
        did = _open(wid, pid, author);
        if (ensureSeed) {
            vrfRegistry.ensureVrfSeed(did);
            uint256 rid = vrfRegistry.vrfRequestIdOf(did);
            if (rid != 0) mock.fulfillRandomWords(rid, address(registry));
        }
    }

    // 1) Нормальный путь: ensure -> слово -> жюри по VRF.
    function test_VrfSeedUsedWhenFulfilled() public {
        uint256 did = _dispute(true);

        uint256 reqId = vrfRegistry.vrfRequestIdOf(did);
        assertTrue(reqId != 0, "request recorded");
        uint256 word = vrfRegistry.vrfWordOf(reqId);
        assertTrue(word != 0, "fulfilled word");

        _assign(did);
        assertEq(registry.getJury(did).length, 3, "jury from VRF seed");
    }

    // 2) Запрос в полёте -> assignJury ревертит; исполнение разблокирует.
    //    Запись о запросе переживает реверт assignJury (потому запрос
    //    вынесен в ensureVrfSeed).
    function test_PendingVrfBlocksJuryUntilFulfilled() public {
        uint256 did = _dispute(false);
        vrfRegistry.ensureVrfSeed(did); // без исполнения

        uint256 reqId = vrfRegistry.vrfRequestIdOf(did);
        assertTrue(reqId != 0, "request recorded, not fulfilled");

        uint256 sb = registry.disputeSeedBlock(did);
        vm.roll(sb + 1);
        vm.expectRevert(SeedVRFRegistry.PendingVrfSeed.selector);
        registry.assignJury(did);

        // запись пережила реверт:
        assertEq(vrfRegistry.vrfRequestIdOf(did), reqId, "request survived revert");

        mock.fulfillRandomWords(reqId, address(registry));
        _assign(did);
        assertEq(registry.getJury(did).length, 3, "jury after fulfillment");
    }

    // 3) Неуплата / consumer не добавлен -> request ревертит ->
    //    blockhash-фоллбэк V6.11 жив. removeConsumer эмулирует "нет доступа
    //    к подписке" (официальный мок ревертит InvalidConsumer на запросе).
    function test_RequestFailureFallsBackToBlockhash() public {
        mock.removeConsumer(subId, address(registry));

        uint256 did = _dispute(true); // ensure внутри -> request ревертит -> catch

        assertEq(vrfRegistry.vrfRequestIdOf(did), 0, "no requestId");
        assertTrue(vrfRegistry.vrfFallbackOf(did), "fallback flagged");

        _assign(did); // seed = blockhash(seedBlock) (задаётся хелпером)
        assertEq(registry.getJury(did).length, 3, "jury from blockhash fallback");
    }

    // 4) Повторный ensure для того же раунда запрещён (фоллбэк фиксируется).
    function test_EnsureAfterFallbackReverts() public {
        mock.removeConsumer(subId, address(registry));
        uint256 did = _dispute(true);
        vm.expectRevert(SeedVRFRegistry.AlreadyRequested.selector);
        vrfRegistry.ensureVrfSeed(did);
    }

    // 5) Апелляция: новый раунд -> старый seed stale, нужен свежий ensure.
    function test_AppealRequiresFreshSeed() public {
        // раунд-1 требует жюри из 5: добавляем пятого арбитра заранее
        // (он должен вступить в пул до открытия спора — joinCutoff)
        address j5 = address(0x5555);
        registry.queueRepGrant(j5, 50);
        vm.warp(block.timestamp + registry.REP_GRANT_DELAY() + 1);
        registry.executeRepGrant(j5);
        vm.deal(j5, 10 ether);
        vm.prank(j5);
        registry.becomeJuror{value: 0.5 ether}();

        uint256 pid = _project();
        uint256 wid = _work(pid);
        vm.prank(validator);
        registry.validateWork(wid, 0, 0, false); // reject -> спор автора
        uint256 did = _open(wid, pid, author);
        vrfRegistry.ensureVrfSeed(did);
        mock.fulfillRandomWords(vrfRegistry.vrfRequestIdOf(did), address(registry));

        uint256 reqId0 = vrfRegistry.vrfRequestIdOf(did);
        assertTrue(reqId0 != 0, "round0 request");
        assertEq(uint256(vrfRegistry.vrfRoundOf(did)), 0, "round0 tracked");

        _assign(did);
        _voteAll(did, true);
        registry.resolveDispute(did); // RESOLVED_PENDING_APPEAL

        // cost ДО vm.prank (prank съедается статикколлом в value-выражении)
        uint256 cost = registry.appealDeposit(pid, 0);
        vm.deal(validator, cost + 1 ether); // харнесс не финансирует validator
        vm.prank(validator);
        registry.appeal{value: cost}(did);

        // раунд стал 1, а запись ещё про раунд 0 -> после maturation _seed
        // требует ensure (статус снова OPEN, но слово не запрошено)
        assertEq(uint256(vrfRegistry.vrfRoundOf(did)), 0, "request still round0");
        uint256 sb1 = registry.disputeSeedBlock(did);
        vm.roll(sb1 + 1);
        vm.expectRevert(SeedVRFRegistry.PendingVrfSeed.selector);
        registry.assignJury(did);

        vrfRegistry.ensureVrfSeed(did);
        uint256 reqId1 = vrfRegistry.vrfRequestIdOf(did);
        assertTrue(reqId1 != 0 && reqId1 != reqId0, "fresh request for round1");
        assertEq(uint256(vrfRegistry.vrfRoundOf(did)), 1, "round1 tracked");

        mock.fulfillRandomWords(reqId1, address(registry));
        _assign(did);
        assertEq(registry.disputeJurySize(did), 5, "round1 jury = 5");
    }

    // 6) rawFulfillRandomWords — только координатор.
    function test_OnlyCoordinatorCanFulfill() public {
        uint256[] memory words = new uint256[](1);
        words[0] = 7;
        vm.expectRevert(SeedVRFRegistry.OnlyCoordinator.selector);
        vrfRegistry.rawFulfillRandomWords(1, words);
    }

    // 7) Слово 0 (вероятность 2^-256) не ломает sentinel "не исполнено".
    //    Официальный мок: fulfillRandomWordsWithOverride подставляет слова.
    function test_ZeroWordMappedToOne() public {
        uint256 did = _dispute(false);
        vrfRegistry.ensureVrfSeed(did);
        uint256 reqId = vrfRegistry.vrfRequestIdOf(did);

        uint256[] memory zero = new uint256[](1);
        zero[0] = 0;
        mock.fulfillRandomWordsWithOverride(reqId, address(registry), zero);
        assertEq(vrfRegistry.vrfWordOf(reqId), 1, "zero word -> 1");
    }

    // 8) Без ensure seed'а жёстко требует VRF-путь (нельзя проскочить на
    //    blockhash, не зафиксировав неудачу запроса).
    function test_AssignWithoutEnsureReverts() public {
        uint256 did = _dispute(false);
        uint256 sb = registry.disputeSeedBlock(did);
        vm.roll(sb + 1);
        vm.expectRevert(SeedVRFRegistry.PendingVrfSeed.selector);
        registry.assignJury(did);
    }

    // 9) Нативная оплата: extraArgs nativePayment=true -> мок берёт плату
    //    с native-баланса подписки. Проверяем сквозной путь ensure->fulfill.
    function test_NativePaymentPath() public {
        // отдельная подписка + реестр с nativePayment=true: оплата идёт
        // с native-баланса подписки (не LINK)
        uint256 natSub = mock.createSubscription();
        SeedVRFRegistry natReg =
            new SeedVRFRegistry(address(token), address(this), address(mock), natSub, KEYHASH, true);
        mock.addConsumer(natSub, address(natReg));
        mock.fundSubscriptionWithNative{value: 1 ether}(natSub);

        natReg.queueRepGrant(validator, 100);
        natReg.queueRepGrant(j1, 50);
        natReg.queueRepGrant(j2, 50);
        natReg.queueRepGrant(j3, 50);
        vm.warp(block.timestamp + registry.REP_GRANT_DELAY() + 1);
        natReg.executeRepGrant(validator);
        natReg.executeRepGrant(j1);
        natReg.executeRepGrant(j2);
        natReg.executeRepGrant(j3);
        vm.deal(author, 10 ether);
        vm.prank(j1);
        natReg.becomeJuror{value: 0.5 ether}();
        vm.prank(j2);
        natReg.becomeJuror{value: 0.5 ether}();
        vm.prank(j3);
        natReg.becomeJuror{value: 0.5 ether}();

        uint256 natPid;
        vm.startPrank(projectOwner);
        token.approve(address(natReg), type(uint256).max);
        natPid = natReg.registerProject(REWARD, DEPOSIT, FEE_BPS);
        vm.stopPrank();
        uint256 natWid;
        vm.prank(author);
        natWid = natReg.submitWork{value: DEPOSIT}(natPid, "ipfs://work", 0);
        vm.prank(projectOwner);
        natReg.addValidator(natPid, validator);
        vm.prank(validator);
        natReg.validateWork(natWid, 0, 0, false);
        uint256 natDid;
        {
            uint256 dep = natReg.disputeDeposit(natPid);
            vm.roll(block.number + 10);
            vm.prank(author);
            natDid = natReg.openDispute{value: dep}(natWid, "reason");
        }
        natReg.ensureVrfSeed(natDid);
        mock.fulfillRandomWords(natReg.vrfRequestIdOf(natDid), address(natReg));

        uint256 sb = natReg.disputeSeedBlock(natDid);
        vm.roll(sb + 1);
        natReg.assignJury(natDid);
        assertEq(natReg.getJury(natDid).length, 3, "native-payment jury from VRF");
    }
}
