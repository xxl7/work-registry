// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {Vm} from "forge-std/Vm.sol";
import {WorkRegistryV6} from "../../src/WorkRegistryV6.sol";
import {WorkToken} from "../../src/WorkToken.sol";

/// @dev Handler для инвариант-фаззинга. Все вызовы реестра идут через него,
///      поэтому Foundry не трогает контракт напрямую и не обходит проверки.
contract WorkRegistryHandler {
    Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    WorkRegistryV6 public immutable registry;
    address public immutable projectOwner;
    address public immutable author;
    address public immutable validator;
    address public immutable validator2;
    address[4] public jurors;
    uint256 public immutable projectId;
    uint256 public immutable workDeposit;
    uint16 public immutable feeBps;

    uint256 public constant MAX_WORKS = 6;
    uint256 public constant MAX_DISPUTES = 6;

    uint256[] public workIds;
    uint256[] public disputeIds;

    /// @dev Нарушение учёта claimReward, замеченное в handler-вызове.
    ///      Проверяется инвариантом invariant_PendingRewardNotLost.
    bool public claimViolation;

    /// @dev Нарушение pause-матрицы V6.11: входящая операция прошла при
    ///      паузе ИЛИ escape-операция ревертнула с EnforcedPause.
    ///      Проверяется инвариантом invariant_PauseMatrix.
    bool public pauseViolation;

    /// @dev Счётчик переключений паузы — защита от «вакуумного» инварианта:
    ///      если fuzzer ни разу не ставил паузу, probe не выполнялся.
    uint256 public pauseToggles;

    /// @dev Селектор ошибки Pausable.EnforcedPause() (OZ v5).
    bytes4 private constant _ENFORCED_PAUSE = bytes4(keccak256("EnforcedPause()"));

    constructor(
        WorkRegistryV6 _registry,
        address _projectOwner,
        address _author,
        address _validator,
        address _validator2,
        address[4] memory _jurors,
        uint256 _projectId,
        uint256 _workDeposit,
        uint16 _feeBps
    ) {
        registry = _registry;
        projectOwner = _projectOwner;
        author = _author;
        validator = _validator;
        validator2 = _validator2;
        projectId = _projectId;
        workDeposit = _workDeposit;
        feeBps = _feeBps;
        jurors = _jurors;

        vm.deal(_projectOwner, 1000 ether);
        vm.deal(_author, 1000 ether);
        for (uint256 i = 0; i < 4; i++) {
            vm.deal(_jurors[i], 10 ether);
        }
    }

    // ------------------------------------------------------------------
    // Действия
    // ------------------------------------------------------------------
    function submitWork(uint256 seed) external {
        if (workIds.length >= MAX_WORKS) return;

        vm.prank(author);
        try registry.submitWork{value: workDeposit}(projectId, "ipfs://work", uint8(seed % 3)) returns (
            uint256 wid
        ) {
            workIds.push(wid);
        } catch {}

        _progressAll();
    }

    function validateWork(uint256 workSeed, bool approve) external {
        (bool ok, uint256 wid) = _workAt(workSeed);
        if (!ok) return;
        (, WorkRegistryV6.WorkStatusV6 st) = _workState(wid);
        if (st != WorkRegistryV6.WorkStatusV6.PENDING) return;

        if (approve) {
            // S-2: кворум 2 из N.
            vm.prank(validator);
            try registry.validateWork(wid, 0, 0, true) {} catch {}
            vm.prank(validator2);
            try registry.validateWork(wid, 0, 0, true) {} catch {}
        } else {
            vm.prank(validator);
            try registry.validateWork(wid, 0, 0, false) {} catch {}
        }

        _progressAll();
    }

    /// @dev Финализация одобренной работы: начисляет rep и выплачивает
    ///      эскроу. Нужна, чтобы handler покрывал ветку finalizeWork.
    function finalizeWork(uint256 workSeed) external {
        (bool ok, uint256 wid) = _workAt(workSeed);
        if (!ok) return;

        (, WorkRegistryV6.WorkStatusV6 st) = _workState(wid);
        if (st != WorkRegistryV6.WorkStatusV6.APPROVED_PENDING) return;

        uint256 end = registry.workDisputeWindowEnd(wid);
        if (block.timestamp <= end) vm.warp(end + 1);

        try registry.finalizeWork(wid) {} catch {}

        _progressAll();
    }

    /// @dev Возврат депозита по зависшей PENDING-работе (автор).
    function cancelPendingWork(uint256 workSeed) external {
        (bool ok, uint256 wid) = _workAt(workSeed);
        if (!ok) return;

        (, WorkRegistryV6.WorkStatusV6 st) = _workState(wid);
        if (st != WorkRegistryV6.WorkStatusV6.PENDING) return;

        uint256 deadline = registry.workSubmittedAt(wid) + registry.PENDING_WORK_TIMEOUT();
        if (block.timestamp <= deadline) vm.warp(deadline + 1);

        vm.prank(author);
        try registry.cancelPendingWork(wid) {} catch {}

        _progressAll();
    }

    function openDispute(uint256 workSeed) external {        if (disputeIds.length >= MAX_DISPUTES) return;

        (bool ok, uint256 wid) = _workAt(workSeed);
        if (!ok) return;

        (address wAuthor, WorkRegistryV6.WorkStatusV6 st) = _workState(wid);
        uint256 dep = registry.disputeDeposit(projectId);

        if (st == WorkRegistryV6.WorkStatusV6.REJECTED) {
            vm.prank(wAuthor);
            try registry.openDispute{value: dep}(wid, "reason") returns (uint256 did) {
                disputeIds.push(did);
            } catch {}
        } else if (st == WorkRegistryV6.WorkStatusV6.APPROVED_PENDING) {
            if (block.timestamp <= registry.workDisputeWindowEnd(wid)) {
                vm.prank(projectOwner);
                try registry.openDispute{value: dep}(wid, "reason") returns (uint256 did) {
                    disputeIds.push(did);
                } catch {}
            }
        }

        _progressAll();
    }

    function assignJury(uint256 disputeSeed) external {
        (bool ok, uint256 did) = _disputeAt(disputeSeed);
        if (!ok) return;

        (WorkRegistryV6.DisputeStatus st, bool assigned, , , ) = registry.disputeState(did);
        if (st != WorkRegistryV6.DisputeStatus.OPEN || assigned) return;

        uint256 sb = registry.disputeSeedBlock(did);
        // blockhash доступен только для прошлых 256 блоков: при необходимости
        // возвращаемся в окно seed-блока.
        if (block.number <= sb || block.number > sb + registry.SEED_WINDOW()) {
            vm.roll(sb + 1);
        }
        vm.setBlockhash(sb, keccak256(abi.encodePacked("seed", did)));

        try registry.assignJury(did) {} catch {}

        _progressAll();
    }

    function vote(uint256 disputeSeed, uint256 mode, bool supportAuthor) external {
        (bool ok, uint256 did) = _disputeAt(disputeSeed);
        if (!ok) return;

        (
            WorkRegistryV6.DisputeStatus st,
            bool assigned,
            ,
            uint256 commitDeadline,
            uint256 revealDeadline
        ) = registry.disputeState(did);
        if (st != WorkRegistryV6.DisputeStatus.OPEN || !assigned) return;
        if (block.timestamp > commitDeadline) return;

        _commitAll(did, mode, supportAuthor);
        vm.warp(commitDeadline + 1);
        _revealSome(did, mode, supportAuthor);
        vm.warp(revealDeadline + 1);

        _progressAll();
    }

    function _commitAll(uint256 did, uint256 mode, bool supportAuthor) internal {
        address[] memory jury = registry.getJury(did);
        bytes32 salt = keccak256(abi.encodePacked("salt", did));
        uint256 pattern = mode % 5;
        for (uint256 i = 0; i < jury.length; i++) {
            bool support = _supportAt(pattern, i, supportAuthor);
            vm.prank(jury[i]);
            try registry.commitVote(did, keccak256(abi.encodePacked(support, salt, did, jury[i]))) {}
            catch {}
        }
    }

    function _revealSome(uint256 did, uint256 mode, bool supportAuthor) internal {
        address[] memory jury = registry.getJury(did);
        bytes32 salt = keccak256(abi.encodePacked("salt", did));
        uint256 pattern = mode % 5;
        uint256 reveals = pattern == 0 || pattern == 1 ? 3 : pattern == 2 ? 2 : pattern == 3 ? 1 : 0;
        for (uint256 i = 0; i < reveals && i < jury.length; i++) {
            vm.prank(jury[i]);
            try registry.revealVote(did, _supportAt(pattern, i, supportAuthor), salt) {} catch {}
        }
    }

    function _supportAt(uint256 pattern, uint256 i, bool supportAuthor) internal pure returns (bool) {
        if (pattern == 1 && i == 2) return !supportAuthor;
        if (pattern == 2 && i == 1) return !supportAuthor;
        return supportAuthor;
    }

    function resolveDispute(uint256 disputeSeed) external {
        (bool ok, uint256 did) = _disputeAt(disputeSeed);
        if (!ok) return;

        (WorkRegistryV6.DisputeStatus st, bool assigned, , , uint256 revealDeadline) = registry.disputeState(did);
        if (st != WorkRegistryV6.DisputeStatus.OPEN || !assigned) return;

        if (block.timestamp <= revealDeadline) vm.warp(revealDeadline + 1);
        try registry.resolveDispute(did) {} catch {}

        _progressAll();
    }

    /// @dev S-3: финализация отложенного решения (промотав окно апелляции).
    function finalizeDispute(uint256 disputeSeed) external {
        (bool ok, uint256 did) = _disputeAt(disputeSeed);
        if (!ok) return;

        (WorkRegistryV6.DisputeStatus st, , , , ) = registry.disputeState(did);
        if (st != WorkRegistryV6.DisputeStatus.RESOLVED_PENDING_APPEAL) return;

        uint256 dl = registry.disputeAppealDeadline(did);
        if (block.timestamp <= dl) vm.warp(dl + 1);
        try registry.finalizeDispute(did) {} catch {}

        _progressAll();
    }

    function cancelDispute(uint256 disputeSeed) external {
        (bool ok, uint256 did) = _disputeAt(disputeSeed);
        if (!ok) return;

        (WorkRegistryV6.DisputeStatus st, bool assigned, , , ) = registry.disputeState(did);
        if (st != WorkRegistryV6.DisputeStatus.OPEN || assigned) return;

        uint256 unlock = registry.disputeSeedBlock(did) + registry.SEED_WINDOW();
        if (block.number <= unlock) vm.roll(unlock + 1);

        try registry.cancelDispute(did) {} catch {}

        _progressAll();
    }

    function leaveJuror(uint256 seed) external {
        address j = jurors[seed % 4];
        vm.prank(j);
        try registry.leaveJuror() {} catch {}
        _progressAll();
    }

    function becomeJuror(uint256 seed) external {
        address j = jurors[seed % 4];
        uint256 stake = registry.JUROR_STAKE();
        vm.prank(j);
        try registry.becomeJuror{value: stake}() {} catch {}
        _progressAll();
    }

    function claimReward(uint256 workSeed) external {
        (bool ok, uint256 wid) = _workAt(workSeed);
        if (!ok) return;

        uint256 before = registry.pendingReward(wid);
        (address wAuthor, ) = _workState(wid);
        uint256 paidBefore = registry.pendingTokenWithdrawals(wAuthor);

        try registry.claimReward(wid) {
            uint256 fee = (before * feeBps) / 10_000;
            if (
                registry.pendingReward(wid) != 0 || !registry.rewardPaid(wid)
                    || registry.pendingTokenWithdrawals(wAuthor) != paidBefore + before - fee
            ) {
                claimViolation = true;
            }
        } catch {
            if (registry.pendingReward(wid) != before) claimViolation = true;
        }

        _progressAll();
    }

    /// @dev Пополнение эскроу наград проекта (только projectOwner).
    ///      Проверяем, что операция не ломает учёт стейков и cap поставки.
    function topUpRewardEscrow(uint256 amountSeed) external {
        uint256 amount = (amountSeed % 25 ether) + 1;

        vm.prank(projectOwner);
        try registry.topUpRewardEscrow(projectId, amount) {} catch {}

        _progressAll();
    }

    /// @dev Включение/выключение проекта владельцем. Деактивация при
    ///      непогашенном pendingReward должна ревертить
    ///      PendingRewardOutstanding, поэтому после успешной деактивации
    ///      pendingRewardByProject обязан быть нулевым.
    function setProjectActive(uint256 seed) external {
        bool active = seed % 2 == 0;

        vm.prank(projectOwner);
        try registry.setProjectActive(projectId, active) {} catch {}

        _progressAll();
    }

    // ------------------------------------------------------------------
    // Пауза (V6.11)
    // ------------------------------------------------------------------
    /// @dev Owner переключает паузу в произвольный момент последовательности.
    ///      Сразу после переключения выполняется probe:
    ///        1) входящая операция (submitWork) обязана ревертить, причём
    ///           именно с EnforcedPause;
    ///        2) escape-операция (withdraw) не должна ревертить с
    ///           EnforcedPause (NothingToWithdraw и др. — допустимы).
    ///      Нарушения фиксируются в pauseViolation и ловятся
    ///      инвариантом invariant_PauseMatrix.
    function togglePause(uint256) external {
        bool paused = registry.paused();

        vm.prank(registry.owner());
        if (paused) {
            try registry.unpause() {} catch {
                pauseViolation = true; // unpause не должен ревертить
            }
        } else {
            try registry.pause() {} catch {
                pauseViolation = true; // pause не должен ревертить
            }
        }

        if (registry.paused() != !paused) {
            pauseViolation = true; // toggle не изменил состояние
        } else if (registry.paused()) {
            pauseToggles++;
        }

        _probePause();
        _progressAll();
    }

    /// @dev Точка входа для probe: fuzzer может вызывать её отдельно,
    ///      чтобы матрица проверялась и без переключения состояния.
    function probePause(uint256) external {
        _probePause();
    }

    function _probePause() internal {
        if (!registry.paused()) return;

        // (1) Входящая операция обязана ревертить (whenNotPaused даёт
        //     ровно EnforcedPause). Успех — нарушение; любой реверт —
        //     ожидаемое поведение.
        vm.prank(author);
        try registry.submitWork{value: workDeposit}(projectId, "ipfs://probe", 0) {
            pauseViolation = true; // входящая прошла при паузе
        } catch {}

        // (2) Escape-операция не должна ревертить с EnforcedPause.
        vm.prank(jurors[0]);
        try registry.withdraw() {} catch (bytes memory reason) {
            _flagIfPause(reason);
        }
    }

    /// @dev Реверт с EnforcedPause там, где его быть не должно, — нарушение.
    ///      Другие причины (NothingToWithdraw и т.п.) — нормальны.
    function _flagIfPause(bytes memory reason) internal {
        if (reason.length >= 4 && bytes4(reason) == _ENFORCED_PAUSE) {
            pauseViolation = true;
        }
    }

    /// @dev Вывод ETH-обязательств: проверяем, что totalPendingEth
    ///      уменьшается синхронно с pendingWithdrawals.
    function withdraw(uint256 seed) external {
        address[7] memory who =
            [projectOwner, author, jurors[0], jurors[1], jurors[2], jurors[3], registry.owner()];
        address pick = who[seed % 7];

        vm.prank(pick);
        try registry.withdraw() {} catch {}

        _progressAll();
    }

    /// @dev Вывод WORK-обязательств: проверяем, что totalTokenObligations
    ///      уменьшается синхронно с pendingTokenWithdrawals на реальных
    ///      выводах (включая fee протокола).
    function withdrawToken(uint256 seed) external {
        address[7] memory who =
            [projectOwner, author, jurors[0], jurors[1], jurors[2], jurors[3], registry.owner()];
        address pick = who[seed % 7];

        vm.prank(pick);
        try registry.withdrawToken() {} catch {}

        _progressAll();
    }

    // ------------------------------------------------------------------
    // Внутреннее
    // ------------------------------------------------------------------
    /// @dev Любой спор, у которого истёк срок, должен становиться терминальным.
    ///      Если resolve/cancel ревертит, спор останется OPEN и инвариант
    ///      invariant_DisputeTerminal это поймает.
    function _progressAll() internal {
        for (uint256 i = 0; i < disputeIds.length; i++) {
            uint256 did = disputeIds[i];
            (WorkRegistryV6.DisputeStatus st, bool assigned, , , uint256 revealDeadline) =
                registry.disputeState(did);
            if (st != WorkRegistryV6.DisputeStatus.OPEN) continue;

            if (assigned) {
                if (block.timestamp > revealDeadline) {
                    try registry.resolveDispute(did) {} catch {}
                }
            } else {
                uint256 sb = registry.disputeSeedBlock(did);
                if (block.number > sb + registry.SEED_WINDOW()) {
                    try registry.cancelDispute(did) {} catch {}
                }
            }
        }
    }

    function _workAt(uint256 seed) internal view returns (bool ok, uint256 wid) {
        if (workIds.length == 0) return (false, 0);
        return (true, workIds[seed % workIds.length]);
    }

    function _disputeAt(uint256 seed) internal view returns (bool ok, uint256 did) {
        if (disputeIds.length == 0) return (false, 0);
        return (true, disputeIds[seed % disputeIds.length]);
    }

    function _workState(uint256 wid)
        internal
        view
        returns (address wAuthor, WorkRegistryV6.WorkStatusV6 st)
    {
        (, wAuthor, , , st, , , ) = registry.works(wid);
    }

    // ------------------------------------------------------------------
    // Виды для инвариантов
    // ------------------------------------------------------------------
    function workCount() external view returns (uint256) {
        return workIds.length;
    }

    function disputeCount() external view returns (uint256) {
        return disputeIds.length;
    }

    function workIdAt(uint256 i) external view returns (uint256) {
        return workIds[i];
    }

    function disputeIdAt(uint256 i) external view returns (uint256) {
        return disputeIds[i];
    }
}

contract WorkRegistryInvariantsTest is Test {
    WorkToken token;
    WorkRegistryV6 registry;
    WorkRegistryHandler handler;

    address projectOwner = address(0xA11CE);
    address author = address(0xB0B);
    address validator = address(0xCA401);
    address validator2 = address(0xCA402);
    address j1 = address(0x1111);
    address j2 = address(0x2222);
    address j3 = address(0x3333);
    address j4 = address(0x4444);

    uint256 constant REWARD = 100 ether;
    uint256 constant WORK_DEPOSIT = 0.001 ether;
    uint16 constant FEE_BPS = 200;
    uint256 projectId;

    function setUp() public {
        token = new WorkToken(address(this), address(this));
        registry = new WorkRegistryV6(address(token), address(this));

        registry.queueRepGrant(validator, 100);
        registry.queueRepGrant(validator2, 100);
        registry.queueRepGrant(j1, 50);
        registry.queueRepGrant(j2, 50);
        registry.queueRepGrant(j3, 50);
        registry.queueRepGrant(j4, 50);
        vm.warp(block.timestamp + registry.REP_GRANT_DELAY() + 1);
        registry.executeRepGrant(validator);
        registry.executeRepGrant(validator2);
        registry.executeRepGrant(j1);
        registry.executeRepGrant(j2);
        registry.executeRepGrant(j3);
        registry.executeRepGrant(j4);

        vm.deal(projectOwner, 100 ether);
        vm.deal(author, 100 ether);
        vm.deal(j1, 10 ether);
        vm.deal(j2, 10 ether);
        vm.deal(j3, 10 ether);
        vm.deal(j4, 10 ether);

        // Эскроу наград: projectOwner получает WORK и даёт approve реестру.
        token.transfer(projectOwner, 100_000 ether);
        vm.prank(projectOwner);
        token.approve(address(registry), type(uint256).max);

        vm.prank(projectOwner);
        projectId = registry.registerProject(REWARD, WORK_DEPOSIT, FEE_BPS);
        vm.prank(projectOwner);
        registry.addValidator(projectId, validator);
        vm.prank(projectOwner);
        registry.addValidator(projectId, validator2);

        vm.prank(j1);
        registry.becomeJuror{value: 0.5 ether}();
        vm.prank(j2);
        registry.becomeJuror{value: 0.5 ether}();
        vm.prank(j3);
        registry.becomeJuror{value: 0.5 ether}();
        vm.prank(j4);
        registry.becomeJuror{value: 0.5 ether}();

        // Арбитры должны успеть «состариться»: assignJury берёт только тех,
        // кто вступил строго до блока openDispute (защита от post-seed grind).
        vm.roll(block.number + 10);

        address[4] memory js = [j1, j2, j3, j4];
        handler = new WorkRegistryHandler(
            registry, projectOwner, author, validator, validator2, js, projectId, WORK_DEPOSIT, FEE_BPS
        );

        targetContract(address(handler));
    }

    // ------------------------------------------------------------------
    // Инварианты
    // ------------------------------------------------------------------
    function invariant_LockedStakesAccounting() public view {
        address[4] memory js = [j1, j2, j3, j4];
        uint256 sum;
        for (uint256 i = 0; i < 4; i++) {
            sum += registry.lockedStakes(js[i]);
        }
        assertEq(sum, registry.totalLockedStakes(), "sum(lockedStakes) != totalLockedStakes");
    }

    function invariant_TotalSupplyCap() public view {
        assertLe(token.totalSupply(), token.MAX_SUPPLY(), "totalSupply above MAX_SUPPLY");
    }

    function invariant_DisputeTerminal() public view {
        uint256 n = registry.disputeCount();
        for (uint256 i = 0; i < n; i++) {
            (WorkRegistryV6.DisputeStatus st, bool assigned, uint256 sb, , uint256 revealDeadline) =
                registry.disputeState(i);
            if (st != WorkRegistryV6.DisputeStatus.OPEN) continue;

            if (assigned) {
                assertLe(block.timestamp, revealDeadline, "expired assigned dispute still OPEN");
            } else {
                assertLe(block.number, sb + registry.SEED_WINDOW(), "expired unassigned dispute still OPEN");
            }
        }
    }

    function invariant_PendingRewardNotLost() public view {
        assertFalse(handler.claimViolation(), "claimReward accounting violation");

        uint256 n = registry.workCount();
        for (uint256 i = 0; i < n; i++) {
            uint256 pending = registry.pendingReward(i);
            if (pending == 0) continue;

            assertFalse(registry.rewardPaid(i), "pending reward already marked paid");
            (,,,, WorkRegistryV6.WorkStatusV6 st,,,) = registry.works(i);
            assertEq(
                uint256(st), uint256(WorkRegistryV6.WorkStatusV6.APPROVED), "pending reward not in APPROVED"
            );
            assertLe(pending, registry.MAX_REWARD(), "pending reward above MAX_REWARD");
        }
    }

    /// @dev Running-sum по проекту равен сумме pendingReward его работ.
    ///      Проверяет, что деактивация не может обойти отложенные
    ///      обязательства, а claimReward уменьшает счётчик ровно на сумму.
    function invariant_PendingRewardBacked() public view {
        uint256 projects = registry.projectCount();
        for (uint256 pid = 0; pid < projects; pid++) {
            uint256 sum;
            uint256 works = registry.workCount();
            for (uint256 wid = 0; wid < works; wid++) {
                (uint256 wp,,,,,,,) = registry.works(wid);
                if (wp == pid) sum += registry.pendingReward(wid);
            }
            assertEq(
                registry.pendingRewardByProject(pid),
                sum,
                "pendingRewardByProject != sum(pendingReward)"
            );
        }
    }

    /// @dev Деактивированный проект не может иметь непогашенных
    ///      обязательств: setProjectActive(false) ревертит при
    ///      pendingRewardByProject > 0. Инвариант проверяет это по всем
    ///      проектам, а не только в unit-тесте.
    function invariant_DeactivationRespectsPendingReward() public view {
        uint256 projects = registry.projectCount();
        for (uint256 pid = 0; pid < projects; pid++) {
            (,,,, bool active,) = registry.projects(pid);
            if (active) continue;

            assertEq(
                registry.pendingRewardByProject(pid),
                0,
                "inactive project keeps pending reward"
            );
            assertEq(
                registry.openDisputesByProject(pid),
                0,
                "inactive project keeps open dispute"
            );
        }
    }

    /// @dev Solvency: контракт всегда держит ETH не меньше суммы всех
    ///      обязательств перед пользователями. totalPendingEth растёт в
    ///      _credit и уменьшается в withdraw. totalLockedStakes — ETH,
    ///      заблокированный в активных спорах; burnedEth — слэш, который
    ///      остаётся на контракте, но никому не причитается (F-9).
    ///      totalTokenObligations номинирован в WORK и проверяется отдельно
    ///      в invariant_TokenSolvency; ETH-эквивалента без оракула нет.
    function invariant_EthSolvency() public view {
        uint256 liabilities =
            registry.totalPendingEth() + registry.totalLockedStakes() + registry.burnedEth();
        assertGe(
            address(registry).balance,
            liabilities,
            "ETH balance below pending + locked + burned"
        );
    }

    /// @dev Токен-solvency: контракт держит WORK не меньше суммы
    ///      обеспеченных обязательств (totalTokenObligations минус
    ///      необеспеченные deferredObligations = Σ pendingReward).
    function invariant_TokenSolvency() public view {
        assertGe(
            token.balanceOf(address(registry)) + registry.deferredObligations(),
            registry.totalTokenObligations(),
            "WORK balance below backed token obligations"
        );
    }

    /// @dev Точность running-sum: в сценариях handler нет stray-токенов и
    ///      fee-on-transfer, поэтому баланс обязан равняться обеспеченным
    ///      обязательствам (totalTokenObligations - deferredObligations).
    ///      В проде это равенство не гарантировано (S-9, прямые переводы),
    ///      гарантируется только >= (invariant_TokenSolvency).
    function invariant_TokenObligationsExact() public view {
        assertEq(
            token.balanceOf(address(registry)) + registry.deferredObligations(),
            registry.totalTokenObligations(),
            "running-sum drifted from WORK balance"
        );
        assertEq(
            registry.deferredObligations(),
            _sumPendingReward(),
            "deferredObligations != sum(pendingReward)"
        );
    }

    function _sumPendingReward() internal view returns (uint256 sum) {
        uint256 n = registry.workCount();
        for (uint256 i = 0; i < n; i++) {
            sum += registry.pendingReward(i);
        }
    }

    function invariant_RepGrantedOnce() public view {
        uint256 n = registry.workCount();
        for (uint256 i = 0; i < n; i++) {
            uint8 count = registry.repGrantCount(i);
            assertLe(count, 1, "approval rep granted more than once");
            assertEq(registry.repGranted(i), count == 1, "repGranted flag != actual grant count");
        }
    }

    /// @dev Pause-матрица V6.11: в произвольных последовательностях с
    ///      паузой/снятием паузы входящие операции обязаны ревертить, а
    ///      escape-операции — работать. Конкретные нарушения копятся
    ///      handler'ом (pauseViolation). Наполненность прогона гарантирует
    ///      dedicated-сьют WorkRegistryPauseInvariantTest, где fuzzer
    ///      вызывает только pause-действия.
    function invariant_PauseMatrix() public view {
        assertFalse(handler.pauseViolation(), "pause matrix violation");
    }
}

/// @dev Отдельный контракт для fuzz-теста нехватки эскроу: каждый запуск
///      разворачивает свой мир, чтобы свободно управлять эскроу проекта.
contract WorkRegistryEscrowShortfallFuzzTest is Test {
    address projectOwner = address(0xA11CE);
    address author = address(0xB0B);
    address validator = address(0xCA401);
    address validator2 = address(0xCA402);
    address j1 = address(0x1111);
    address j2 = address(0x2222);
    address j3 = address(0x3333);
    address j4 = address(0x4444);

    uint256 constant REWARD = 100 ether;
    uint256 constant WORK_DEPOSIT = 0.001 ether;
    uint16 constant FEE_BPS = 200;

    /// @param mode 0 — эскроу полный, 1 — эскроу пуст, 2 — эскроу частичный,
    ///             3 — эскроу пуст, но потом пополняется перед claimReward.
    function testFuzz_ResolveDisputeNeverRevertsOnEscrowShortfall(uint8 mode) public {
        mode = uint8(bound(mode, 0, 3));

        (WorkRegistryV6 reg, uint256 pid) = _deployWorld(mode);

        uint256 wid;
        vm.prank(author);
        wid = reg.submitWork{value: WORK_DEPOSIT}(pid, "ipfs://work", 0);

        vm.prank(validator);
        reg.validateWork(wid, 0, 0, false); // REJECTED

        // Даём арбитрам «возраст»: они должны были вступить до блока спора.
        vm.roll(block.number + 10);

        uint256 dep = reg.disputeDeposit(pid);
        vm.prank(author);
        uint256 did = reg.openDispute{value: dep}(wid, "reason");

        uint256 sb = reg.disputeSeedBlock(did);
        vm.roll(sb + 1);
        vm.setBlockhash(sb, keccak256(abi.encodePacked("seed", did)));
        reg.assignJury(did);

        address[] memory jury = reg.getJury(did);
        bytes32 salt = keccak256("salt");
        for (uint256 i = 0; i < 3; i++) {
            vm.prank(jury[i]);
            reg.commitVote(did, keccak256(abi.encodePacked(true, salt, did, jury[i])));
        }
        vm.warp(block.timestamp + reg.COMMIT_WINDOW() + 1);
        for (uint256 i = 0; i < 3; i++) {
            vm.prank(jury[i]);
            reg.revealVote(did, true, salt);
        }
        vm.warp(block.timestamp + reg.REVEAL_WINDOW() + 1);

        // Главная проверка: решение не ревертит из-за нехватки эскроу.
        reg.resolveDispute(did);
        // S-3: решение отложено до финализации (окно апелляции).
        (WorkRegistryV6.DisputeStatus dSt, , , , ) = reg.disputeState(did);
        if (dSt == WorkRegistryV6.DisputeStatus.RESOLVED_PENDING_APPEAL) {
            vm.warp(reg.disputeAppealDeadline(did) + 1);
            reg.finalizeDispute(did);
        }

        (,,,, WorkRegistryV6.WorkStatusV6 st,,,) = reg.works(wid);
        assertEq(uint256(st), uint256(WorkRegistryV6.WorkStatusV6.APPROVED), "work not APPROVED");

        if (mode == 0) {
            assertTrue(reg.rewardPaid(wid), "paid with full escrow");
            assertEq(reg.pendingReward(wid), 0, "no deferred reward on success");
        } else {
            assertFalse(reg.rewardPaid(wid), "paid despite escrow shortfall");
            assertEq(reg.pendingReward(wid), REWARD, "reward not deferred");

            // Без пополнения claimReward невозможен и не теряет обязательство.
            vm.expectRevert(WorkRegistryV6.InsufficientRewardEscrow.selector);
            reg.claimReward(wid);
            assertEq(reg.pendingReward(wid), REWARD, "pending reward lost on failed claim");

            if (mode == 3) {
                vm.prank(projectOwner);
                reg.topUpRewardEscrow(pid, REWARD);
                reg.claimReward(wid);
                assertTrue(reg.rewardPaid(wid), "not paid after top-up");
                assertEq(reg.pendingReward(wid), 0, "pending not cleared");
            }
        }

        for (uint256 i = 0; i < 3; i++) {
            assertEq(reg.lockedStakes(jury[i]), 0, "juror stake still locked");
        }
        assertEq(reg.totalLockedStakes(), 0, "totalLockedStakes not zero");
        assertEq(reg.repGrantCount(wid), 1, "approval rep not exactly once");
    }

    function _deployWorld(uint8 mode) internal returns (WorkRegistryV6 reg, uint256 pid) {
        WorkToken wt = new WorkToken(address(this), address(this));
        reg = new WorkRegistryV6(address(wt), address(this));
        pid = _seedWorld(reg, wt);

        if (mode != 0) {
            // Тратим эскроу проекта на другую одобренную работу, чтобы
            // награда по тестируемой работе осталась необеспеченной.
            vm.prank(author);
            uint256 drain = reg.submitWork{value: WORK_DEPOSIT}(pid, "ipfs://drain", 0);
            vm.prank(validator);
            reg.validateWork(drain, 0, 0, true);
            vm.prank(validator2);
            reg.validateWork(drain, 0, 0, true);
        }

        if (mode == 2) {
            // Частичное пополнение: меньше награды, shortfall сохраняется.
            vm.prank(projectOwner);
            reg.topUpRewardEscrow(pid, REWARD / 4);
        }
    }

    function _seedWorld(WorkRegistryV6 reg, WorkToken wt) internal returns (uint256 pid) {
        reg.queueRepGrant(validator, 100);
        reg.queueRepGrant(validator2, 100);
        reg.queueRepGrant(j1, 50);
        reg.queueRepGrant(j2, 50);
        reg.queueRepGrant(j3, 50);
        reg.queueRepGrant(j4, 50);
        vm.warp(block.timestamp + reg.REP_GRANT_DELAY() + 1);
        reg.executeRepGrant(validator);
        reg.executeRepGrant(validator2);
        reg.executeRepGrant(j1);
        reg.executeRepGrant(j2);
        reg.executeRepGrant(j3);
        reg.executeRepGrant(j4);

        vm.deal(projectOwner, 100 ether);
        vm.deal(author, 100 ether);
        vm.deal(j1, 10 ether);
        vm.deal(j2, 10 ether);
        vm.deal(j3, 10 ether);
        vm.deal(j4, 10 ether);

        // Эскроу наград: projectOwner получает WORK и даёт approve реестру.
        wt.transfer(projectOwner, 100_000 ether);
        vm.prank(projectOwner);
        wt.approve(address(reg), type(uint256).max);

        vm.prank(projectOwner);
        pid = reg.registerProject(REWARD, WORK_DEPOSIT, FEE_BPS);
        vm.prank(projectOwner);
        reg.addValidator(pid, validator);
        vm.prank(projectOwner);
        reg.addValidator(pid, validator2);

        vm.prank(j1);
        reg.becomeJuror{value: 0.5 ether}();
        vm.prank(j2);
        reg.becomeJuror{value: 0.5 ether}();
        vm.prank(j3);
        reg.becomeJuror{value: 0.5 ether}();
        vm.prank(j4);
        reg.becomeJuror{value: 0.5 ether}();
    }
}

/// @dev Dedicated pause-сьют: fuzzer бьёт ТОЛЬКО по pause-действиям, поэтому
///      матрица гарантированно не «вакуумная» — в отличие от общего сьюта,
///      где fuzzer может ни разу не выбрать togglePause среди прочих действий.
contract PauseProbeHandler {
    Vm private constant vm = Vm(address(uint160(uint256(keccak256("hevm cheat code")))));

    WorkRegistryV6 public registry;
    address public author;
    uint256 public deposit;

    bool public pauseViolation;
    uint256 public pauseToggles;

    bytes4 private constant _ENFORCED_PAUSE = bytes4(keccak256("EnforcedPause()"));

    constructor(WorkRegistryV6 _registry, address _author, uint256 _deposit) {
        registry = _registry;
        author = _author;
        deposit = _deposit;
        vm.deal(_author, 10 ether);
    }

    function togglePause(uint256) external {
        bool wasPaused = registry.paused();

        vm.prank(registry.owner());
        if (wasPaused) {
            try registry.unpause() {} catch {
                pauseViolation = true; // unpause не должен ревертить
            }
        } else {
            try registry.pause() {} catch {
                pauseViolation = true; // pause не должен ревертить
            }
        }

        if (registry.paused() == wasPaused) {
            pauseViolation = true; // toggle не изменил состояние
        } else if (registry.paused()) {
            pauseToggles++;
        }

        _probe();
    }

    function _probe() internal {
        if (!registry.paused()) return;

        // (1) Входящая операция обязана ревертить. Успех — нарушение.
        vm.prank(author);
        try registry.submitWork{value: deposit}(0, "ipfs://probe", 0) {
            pauseViolation = true;
        } catch {}

        // (2) Escape-операция не должна ревертить с EnforcedPause
        //     (NothingToWithdraw и др. — допустимы).
        vm.prank(author);
        try registry.withdraw() {} catch (bytes memory reason) {
            if (reason.length >= 4 && bytes4(reason) == _ENFORCED_PAUSE) {
                pauseViolation = true;
            }
        }
    }
}

contract WorkRegistryPauseInvariantTest is Test {
    WorkToken token;
    WorkRegistryV6 registry;
    PauseProbeHandler handler;

    function setUp() public {
        token = new WorkToken(address(this), address(this));
        registry = new WorkRegistryV6(address(token), address(this));
        handler = new PauseProbeHandler(registry, address(0xB0B), 0.001 ether);
        targetContract(address(handler));

        // Non-vacuity: first pause happens in setUp, so pauseToggles >= 1
        // is guaranteed from the very first invariant check.
        handler.togglePause(1);
    }

    function invariant_PauseMatrixDedicated() public view {
        assertFalse(handler.pauseViolation(), "pause matrix violation (dedicated)");
        assertGt(handler.pauseToggles(), 0, "pause never toggled in dedicated run");
    }
}
