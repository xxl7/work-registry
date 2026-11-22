// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import "forge-std/Test.sol";
import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "../src/WorkToken.sol";
import "../src/WorkRegistryV6.sol";

/// @dev ERC20 с 1% fee-on-transfer: получатель всегда получает меньше
///      номинала. Нужен только для проверки защиты эскроу.
contract FeeOnTransferToken is ERC20 {
    uint256 public constant FEE_BPS = 100;

    constructor() ERC20("Fee Token", "FEE") {
        _mint(msg.sender, 1_000_000 ether);
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from == address(0) || to == address(0)) {
            super._update(from, to, value);
            return;
        }

        uint256 fee = (value * FEE_BPS) / 10_000;
        if (fee > 0) super._update(from, address(0xdead), fee);
        super._update(from, to, value - fee);
    }
}

contract WorkRegistryV6Test is Test {
    WorkToken token;
    WorkRegistryV6 registry;

    address projectOwner = address(0xA11CE);
    address author      = address(0xB0B);
    address validator   = address(0xCA401);
    address j1          = address(0x1111);
    address j2          = address(0x2222);
    address j3          = address(0x3333);
    address j4          = address(0x4444);

    uint256 constant REWARD  = 100 ether;
    uint256 constant DEPOSIT = 0.001 ether;
    uint16  constant FEE_BPS = 200;

    function setUp() public {
        token = new WorkToken(address(this));
        registry = new WorkRegistryV6(address(token), address(this));
        token.grantRole(token.MINTER_ROLE(), address(registry));

        // Эскроу наград: владелец проекта получает WORK и заранее даёт
        // approve реестру (registerProject делает safeTransferFrom).
        token.transfer(projectOwner, 1_000_000 ether);
        vm.prank(projectOwner);
        token.approve(address(registry), type(uint256).max);

        // Репутация выдаётся через таймлок: очередь -> задержка -> исполнение
        registry.queueRepGrant(validator, 100);
        registry.queueRepGrant(j1, 50);
        registry.queueRepGrant(j2, 50);
        registry.queueRepGrant(j3, 50);
        registry.queueRepGrant(j4, 50);
        vm.warp(block.timestamp + registry.REP_GRANT_DELAY() + 1);
        registry.executeRepGrant(validator);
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

        vm.prank(j1); registry.becomeJuror{value: 0.05 ether}();
        vm.prank(j2); registry.becomeJuror{value: 0.05 ether}();
        vm.prank(j3); registry.becomeJuror{value: 0.05 ether}();
        vm.prank(j4); registry.becomeJuror{value: 0.05 ether}();
    }

    // ------------------------------------------------------------------
    // Хелперы
    // ------------------------------------------------------------------
    function _project(uint256 reward) internal returns (uint256 pid) {
        vm.prank(projectOwner);
        pid = registry.registerProject(reward, DEPOSIT, FEE_BPS, WorkRegistryV6.ValidationMode.DELEGATED);
        vm.prank(projectOwner);
        registry.addValidator(pid, validator);
    }

    function _project() internal returns (uint256 pid) {
        return _project(REWARD);
    }

    function _work(uint256 pid) internal returns (uint256 wid) {
        vm.prank(author);
        wid = registry.submitWork{value: DEPOSIT}(pid, "ipfs://work", 0);
    }

    function _open(uint256 wid, uint256 pid, address who) internal returns (uint256 did) {
        uint256 dep = registry.disputeDeposit(pid);
        vm.prank(who);
        did = registry.openDispute{value: dep}(wid, "reason");
    }

    function _hash(bool supportAuthor, bytes32 salt, uint256 disputeId, address juror)
        internal pure returns (bytes32)
    {
        return keccak256(abi.encodePacked(supportAuthor, salt, disputeId, juror));
    }

    /// @dev Имитируем созревание seed-блока и назначаем жюри.
    function _assign(uint256 did) internal {
        uint256 seedBlock = registry.disputeSeedBlock(did);
        vm.roll(seedBlock + 1);
        vm.setBlockhash(seedBlock, keccak256(abi.encodePacked("seed", did)));
        registry.assignJury(did);
    }

    /// @dev Все трое голосуют одинаково, затем время прокручивается.
    function _voteAll(uint256 did, bool supportAuthor) internal {
        address[3] memory jury = registry.getJury(did);
        bytes32 salt = keccak256("salt");
        for (uint256 i = 0; i < 3; i++) {
            vm.prank(jury[i]);
            registry.commitVote(did, _hash(supportAuthor, salt, did, jury[i]));
        }
        vm.warp(block.timestamp + registry.COMMIT_WINDOW() + 1);
        for (uint256 i = 0; i < 3; i++) {
            vm.prank(jury[i]);
            registry.revealVote(did, supportAuthor, salt);
        }
        vm.warp(block.timestamp + registry.REVEAL_WINDOW() + 1);
    }

    function _status(uint256 wid) internal view returns (WorkRegistryV6.WorkStatusV6 s) {
        (,,,, s,,,) = registry.works(wid);
    }

    function _escrow(uint256 wid) internal view returns (uint256 e) {
        (,,,,,,, e) = registry.works(wid);
    }

    function _projectEscrow(uint256 pid) internal view returns (uint256 e) {
        (,,,,,, e,) = registry.projects(pid);
    }

    function _topUp(uint256 pid, uint256 amount) internal {
        vm.prank(projectOwner);
        registry.topUpRewardEscrow(pid, amount);
    }

    // ------------------------------------------------------------------
    // H-3: депозит возвращается при approve
    // ------------------------------------------------------------------
    function test_DepositRefundedOnApprove() public {
        uint256 pid = _project();
        uint256 wid = _work(pid);

        vm.prank(validator);
        registry.validateWork(wid, 0, 0, true);

        assertEq(registry.pendingWithdrawals(author), DEPOSIT, "deposit credited");
        assertEq(token.balanceOf(address(registry)), REWARD, "escrow funded at registration");
        assertEq(_projectEscrow(pid), 0, "project escrow spent");
        assertEq(_escrow(wid), REWARD, "work escrow reserved");
        assertEq(token.balanceOf(author), 0, "no push transfer");
        assertEq(registry.rep(author), 30, "author rep");
        assertEq(registry.rep(validator), 101, "validator rep");
    }

    // ------------------------------------------------------------------
    // H-4: победа автора над REJECTED минтит и платит ровно один раз
    // ------------------------------------------------------------------
    function test_AuthorWinsRejectedDispute() public {
        uint256 pid = _project();
        uint256 wid = _work(pid);

        vm.prank(validator);
        registry.validateWork(wid, 0, 0, false);

        uint256 depositBefore = registry.pendingWithdrawals(author);
        uint256 dep = registry.disputeDeposit(pid);

        uint256 did = _open(wid, pid, author);
        _assign(did);

        address[3] memory jury = registry.getJury(did);
        assertTrue(jury[0] != author && jury[0] != projectOwner && jury[0] != validator);

        _voteAll(did, true);
        registry.resolveDispute(did);

        uint256 fee = (REWARD * FEE_BPS) / 10_000;
        assertEq(registry.pendingTokenWithdrawals(author), REWARD - fee, "author reward credited");
        assertEq(registry.pendingTokenWithdrawals(address(this)), fee, "protocol fee credited");
        assertTrue(registry.rewardPaid(wid), "rewardPaid set");
        assertTrue(registry.disputeResolved(wid), "disputeResolved set");
        assertEq(
            registry.pendingWithdrawals(author),
            depositBefore + dep / 2,
            "deposit + winner half"
        );
    }

    // ------------------------------------------------------------------
    // C-1: повторный спор запрещён
    // ------------------------------------------------------------------
    function test_SecondDisputeReverts() public {
        uint256 pid = _project();
        uint256 wid = _work(pid);

        vm.prank(validator);
        registry.validateWork(wid, 0, 0, false);

        uint256 did = _open(wid, pid, author);
        _assign(did);
        _voteAll(did, true);
        registry.resolveDispute(did);

        uint256 dep = registry.disputeDeposit(pid);
        vm.prank(author);
        vm.expectRevert(WorkRegistryV6.InvalidStatus.selector);
        registry.openDispute{value: dep}(wid, "again");
    }

    // ------------------------------------------------------------------
    // C-5: один арбитр — один спор, выход заблокирован
    // ------------------------------------------------------------------
    function test_JurorStakeLockedDuringDispute() public {
        uint256 pid = _project();
        uint256 wid = _work(pid);

        vm.prank(validator);
        registry.validateWork(wid, 0, 0, false);

        uint256 did = _open(wid, pid, author);
        _assign(did);
        address[3] memory jury = registry.getJury(did);

        for (uint256 i = 0; i < 3; i++) {
            assertEq(registry.lockedStakes(jury[i]), 0.05 ether);
            vm.prank(jury[i]);
            vm.expectRevert(WorkRegistryV6.StakeLocked.selector);
            registry.leaveJuror();
        }
    }

    // ------------------------------------------------------------------
    // Нехватка эскроу не блокирует спор и не запирает стейки
    // ------------------------------------------------------------------
    function test_DeferredRewardWhenEscrowShortfall() public {
        uint256 pid = _project();

        // Первая работа забирает весь эскроу проекта.
        uint256 first = _work(pid);
        vm.prank(validator);
        registry.validateWork(first, 0, 0, true);
        assertEq(_projectEscrow(pid), 0, "escrow spent by first work");

        // Вторая работа отклонена; автор выигрывает спор, но эскроу пуст.
        uint256 wid = _work(pid);
        vm.prank(validator);
        registry.validateWork(wid, 0, 0, false);

        uint256 did = _open(wid, pid, author);
        _assign(did);
        address[3] memory jury = registry.getJury(did);

        vm.expectRevert(WorkRegistryV6.NothingToWithdraw.selector);
        registry.claimReward(wid);

        _voteAll(did, true);
        registry.resolveDispute(did);

        assertEq(uint256(_status(wid)), uint256(WorkRegistryV6.WorkStatusV6.APPROVED), "approved");
        assertEq(registry.pendingReward(wid), REWARD, "reward deferred");
        assertFalse(registry.rewardPaid(wid), "not paid yet");
        assertTrue(registry.disputeResolved(wid), "dispute closed");

        for (uint256 i = 0; i < 3; i++) {
            assertEq(registry.lockedStakes(jury[i]), 0, "stake unlocked");
            vm.prank(jury[i]);
            registry.leaveJuror();
        }

        vm.expectRevert(WorkRegistryV6.InsufficientRewardEscrow.selector);
        registry.claimReward(wid);
        assertEq(registry.pendingReward(wid), REWARD, "still pending");

        _topUp(pid, REWARD);
        uint256 authorBefore = registry.pendingTokenWithdrawals(author);
        uint256 ownerBefore = registry.pendingTokenWithdrawals(address(this));
        registry.claimReward(wid);

        uint256 fee = (REWARD * FEE_BPS) / 10_000;
        assertEq(registry.pendingReward(wid), 0, "pending cleared");
        assertTrue(registry.rewardPaid(wid), "rewardPaid");
        assertEq(registry.pendingTokenWithdrawals(author), authorBefore + REWARD - fee, "author payout");
        assertEq(registry.pendingTokenWithdrawals(address(this)), ownerBefore + fee, "protocol fee");
    }

    // ------------------------------------------------------------------
    // Спор по одобренной работе: эскроу уже зарезервирован
    // ------------------------------------------------------------------
    function test_DisputeAllowedForApprovedPending() public {
        uint256 pid = _project();
        uint256 wid = _work(pid);

        vm.prank(validator);
        registry.validateWork(wid, 0, 0, true);
        assertEq(_escrow(wid), REWARD, "escrow reserved at approve");
        assertEq(_projectEscrow(pid), 0, "project escrow spent");

        // Заказчик может оспорить одобрение
        uint256 did = _open(wid, pid, projectOwner);
        _assign(did);
        _voteAll(did, true);
        registry.resolveDispute(did);

        // Автор победил: зарезервированный escrow выплачивается
        assertEq(uint256(_status(wid)), uint256(WorkRegistryV6.WorkStatusV6.APPROVED));
        assertEq(registry.pendingReward(wid), 0, "no deferral");
        assertTrue(registry.rewardPaid(wid), "paid");
        assertTrue(registry.disputeResolved(wid), "dispute closed");
        assertEq(registry.rep(author), 30, "rep granted once");

        uint256 fee = (REWARD * FEE_BPS) / 10_000;
        assertEq(registry.pendingTokenWithdrawals(author), REWARD - fee, "author paid");
    }

    // ------------------------------------------------------------------
    // CANCELLED по одобрению: escrow освобождается автору, не REJECTED
    // ------------------------------------------------------------------
    function test_CancelledDisputeReleasesReservedEscrow() public {
        uint256 pid = _project();
        uint256 wid = _work(pid);

        vm.prank(validator);
        registry.validateWork(wid, 0, 0, true);

        uint256 did = _open(wid, pid, projectOwner);
        _assign(did);

        address[3] memory jury = registry.getJury(did);
        bytes32 salt = keccak256("salt");
        for (uint256 i = 0; i < 3; i++) {
            vm.prank(jury[i]);
            registry.commitVote(did, _hash(i != 1, salt, did, jury[i]));
        }
        vm.warp(block.timestamp + registry.COMMIT_WINDOW() + 1);
        vm.prank(jury[0]);
        registry.revealVote(did, true, salt);
        vm.prank(jury[1]);
        registry.revealVote(did, false, salt);
        vm.warp(block.timestamp + registry.REVEAL_WINDOW() + 1);

        registry.resolveDispute(did);

        assertEq(uint256(_status(wid)), uint256(WorkRegistryV6.WorkStatusV6.APPROVED), "not rejected");
        assertEq(registry.pendingReward(wid), 0, "no deferral");
        assertTrue(registry.rewardPaid(wid), "escrow released");
        assertTrue(registry.disputeResolved(wid), "closed");

        uint256 fee = (REWARD * FEE_BPS) / 10_000;
        assertEq(registry.pendingTokenWithdrawals(author), REWARD - fee, "author paid");
    }

    // ------------------------------------------------------------------
    // claimReward: двойная нехватка эскроу не теряет награду
    // ------------------------------------------------------------------
    function test_ClaimRewardTwiceFailsThenSucceeds() public {
        uint256 pid = _project();

        // Первая работа забирает эскроу; вторая после спора остаётся без него
        uint256 first = _work(pid);
        vm.prank(validator);
        registry.validateWork(first, 0, 0, true);
        assertEq(_projectEscrow(pid), 0, "escrow spent");

        uint256 wid = _work(pid);
        vm.prank(validator);
        registry.validateWork(wid, 0, 0, false);

        uint256 did = _open(wid, pid, author);
        _assign(did);
        _voteAll(did, true);
        registry.resolveDispute(did);

        assertEq(uint256(_status(wid)), uint256(WorkRegistryV6.WorkStatusV6.APPROVED));
        assertEq(registry.pendingReward(wid), REWARD, "reward pending");
        assertFalse(registry.rewardPaid(wid), "not paid");

        // Первая попытка: реверт, pendingReward цел
        vm.expectRevert(WorkRegistryV6.InsufficientRewardEscrow.selector);
        registry.claimReward(wid);
        assertEq(registry.pendingReward(wid), REWARD, "intact after failure 1");
        assertFalse(registry.rewardPaid(wid), "still unpaid after failure 1");

        // Вторая попытка: эскроу всё ещё пуст, pendingReward снова цел
        vm.expectRevert(WorkRegistryV6.InsufficientRewardEscrow.selector);
        registry.claimReward(wid);
        assertEq(registry.pendingReward(wid), REWARD, "intact after failure 2");
        assertFalse(registry.rewardPaid(wid), "still unpaid after failure 2");

        // Пополнили эскроу: выплата ровно один раз
        _topUp(pid, REWARD);
        uint256 authorBefore = registry.pendingTokenWithdrawals(author);
        uint256 ownerBefore = registry.pendingTokenWithdrawals(address(this));
        registry.claimReward(wid);

        uint256 fee = (REWARD * FEE_BPS) / 10_000;
        assertEq(registry.pendingReward(wid), 0, "pending cleared");
        assertTrue(registry.rewardPaid(wid), "paid once");
        assertEq(registry.pendingTokenWithdrawals(author), authorBefore + REWARD - fee, "author payout");
        assertEq(registry.pendingTokenWithdrawals(address(this)), ownerBefore + fee, "protocol fee");

        // Повторный claim: NothingToWithdraw, балансы не меняются
        vm.expectRevert(WorkRegistryV6.NothingToWithdraw.selector);
        registry.claimReward(wid);
        assertEq(registry.pendingTokenWithdrawals(author), authorBefore + REWARD - fee, "no double pay");
        assertEq(registry.pendingTokenWithdrawals(address(this)), ownerBefore + fee, "no double fee");
    }

    // ------------------------------------------------------------------
    // (б): выбор жюри по будущему blockhash
    // ------------------------------------------------------------------
    function test_AssignJuryRequiresMatureSeed() public {
        uint256 pid = _project();
        uint256 wid = _work(pid);

        vm.prank(validator);
        registry.validateWork(wid, 0, 0, false);

        uint256 did = _open(wid, pid, author);

        vm.expectRevert(WorkRegistryV6.SeedNotReady.selector);
        registry.assignJury(did);

        uint256 seedBlock = registry.disputeSeedBlock(did);
        assertEq(seedBlock, block.number + registry.SEED_DELAY(), "future seed block");

        for (uint256 i = 0; i < 4; i++) {
            assertEq(registry.lockedStakes(registry.activeJurors(i)), 0, "not locked yet");
        }

        vm.roll(seedBlock + 1);
        vm.setBlockhash(seedBlock, keccak256("seed"));
        registry.assignJury(did);

        address[3] memory jury = registry.getJury(did);
        for (uint256 i = 0; i < 3; i++) {
            assertEq(registry.lockedStakes(jury[i]), 0.05 ether, "stake reserved");
            assertTrue(jury[i] != author && jury[i] != projectOwner && jury[i] != validator, "no stakeholders");
        }

        vm.expectRevert(WorkRegistryV6.JuryAlreadyAssigned.selector);
        registry.assignJury(did);
    }

    function test_SeedExpiredThenCancelAndReopen() public {
        uint256 pid = _project();
        uint256 wid = _work(pid);

        vm.prank(validator);
        registry.validateWork(wid, 0, 0, false);

        uint256 dep = registry.disputeDeposit(pid);
        uint256 did = _open(wid, pid, author);

        uint256 seedBlock = registry.disputeSeedBlock(did);
        vm.roll(seedBlock + registry.SEED_WINDOW() + 1);
        vm.setBlockhash(seedBlock, keccak256("seed"));

        vm.expectRevert(WorkRegistryV6.SeedExpired.selector);
        registry.assignJury(did);

        uint256 before = registry.pendingWithdrawals(author);
        registry.cancelDispute(did);

        assertEq(registry.pendingWithdrawals(author), before + dep, "deposit refunded");
        assertEq(uint256(_status(wid)), uint256(WorkRegistryV6.WorkStatusV6.REJECTED), "status restored");
        assertFalse(registry.disputeResolved(wid), "decision was never made");

        uint256 newDid = _open(wid, pid, author);
        assertTrue(newDid != did, "new dispute id");
    }

    function test_CancelDisputeRestoresApprovedPending() public {
        uint256 pid = _project();
        uint256 wid = _work(pid);

        vm.prank(validator);
        registry.validateWork(wid, 0, 0, true);

        uint256 dep = registry.disputeDeposit(pid);
        uint256 did = _open(wid, pid, projectOwner);

        uint256 seedBlock = registry.disputeSeedBlock(did);
        vm.roll(seedBlock + registry.SEED_WINDOW() + 1);
        vm.setBlockhash(seedBlock, keccak256("seed"));

        uint256 before = registry.pendingWithdrawals(projectOwner);
        registry.cancelDispute(did);

        assertEq(uint256(_status(wid)), uint256(WorkRegistryV6.WorkStatusV6.APPROVED_PENDING), "restored");
        assertEq(registry.pendingWithdrawals(projectOwner), before + dep, "refund");
        assertFalse(registry.disputeResolved(wid), "no decision");

        vm.warp(registry.workDisputeWindowEnd(wid) + 1);
        registry.finalizeWork(wid);

        uint256 fee = (REWARD * FEE_BPS) / 10_000;
        assertEq(registry.pendingTokenWithdrawals(author), REWARD - fee, "author paid");
    }

    // ------------------------------------------------------------------
    // (в): депозит спора масштабируется от награды
    // ------------------------------------------------------------------
    function test_DisputeDepositScalesWithReward() public {
        assertEq(registry.disputeDeposit(_project(1 ether)), 0.01 ether, "min deposit");
        assertEq(registry.disputeDeposit(_project(100 ether)), 0.5 ether, "0.5% of reward");
        assertEq(registry.disputeDeposit(_project(1000 ether)), 5 ether, "0.5% at MAX_REWARD");
    }

    // ------------------------------------------------------------------
    // (в, финал): экономика спора и порог безубыточности подкупа
    // ------------------------------------------------------------------
    function test_DisputeEconomicsBreakeven() public {
        // Порог: 2 * (jurorPayout + JUROR_STAKE) + deposit/2 == reward.
        // В области минимального депозита выплата фиксирована:
        //   2 * (1666666666666666 + 5e16) + 5e15 = 108333333333333332
        uint256 expectedBreakeven = 108_333_333_333_333_332;

        _assertEconomics(1 ether, 0.01 ether, 0.005 ether, expectedBreakeven);
        _assertEconomics(100 ether, 0.5 ether, 0.25 ether, expectedBreakeven);
        _assertEconomics(1000 ether, 5 ether, 2.5 ether, expectedBreakeven);

        // Ниже порога подкуп невыгоден (проверка самой границы).
        (uint256 dTiny, , uint256 payTiny, uint256 beTiny) =
            registry.disputeEconomics(_project(0.05 ether));
        assertEq(beTiny, expectedBreakeven, "tiny: breakeven");
        assertGt(2 * (payTiny + 0.05 ether) + dTiny / 2, 0.05 ether, "tiny: bribe unprofitable");
    }

    /// @dev Проверяет экономику проекта и выгодность подкупа большинства.
    function _assertEconomics(
        uint256 reward,
        uint256 expectedDeposit,
        uint256 expectedPool,
        uint256 expectedBreakeven
    ) internal {
        (uint256 d, uint256 pool, uint256 pay, uint256 be) =
            registry.disputeEconomics(_project(reward));

        assertEq(d, expectedDeposit, "deposit");
        assertEq(pool, expectedPool, "juror pool");
        assertEq(pay, expectedPool / 3, "juror payout");
        assertEq(be, expectedBreakeven, "breakeven");
        assertLt(2 * (pay + 0.05 ether) + d / 2, reward, "bribe profitable");
    }

    // ------------------------------------------------------------------
    // (г): таймлок на выдачу репутации
    // ------------------------------------------------------------------
    function test_RepGrantTimelock() public {
        address user = address(0x9999);

        registry.queueRepGrant(user, 10);

        vm.expectRevert(WorkRegistryV6.TimelockNotReady.selector);
        registry.executeRepGrant(user);

        vm.warp(block.timestamp + registry.REP_GRANT_DELAY() + 1);
        registry.executeRepGrant(user);
        assertEq(registry.rep(user), 10, "rep executed after delay");

        vm.expectRevert(WorkRegistryV6.NothingToRetry.selector);
        registry.executeRepGrant(user);

        registry.queueRepGrant(user, 5);
        registry.cancelRepGrant(user);
        vm.warp(block.timestamp + registry.REP_GRANT_DELAY() + 1);
        vm.expectRevert(WorkRegistryV6.NothingToRetry.selector);
        registry.executeRepGrant(user);
    }

    function test_QueueRepGrantRevertsWhenActive() public {
        address user = address(0x8888);

        registry.queueRepGrant(user, 100);
        (uint256 queued, uint256 eta) = registry.pendingRepGrants(user);
        assertEq(queued, 100, "first grant queued");
        assertGt(eta, 0, "eta set");

        // Активную очередь нельзя ни перезаписать, ни просуммировать.
        vm.expectRevert(WorkRegistryV6.PendingRepGrantExists.selector);
        registry.queueRepGrant(user, 10);
        (queued,) = registry.pendingRepGrants(user);
        assertEq(queued, 100, "queue unchanged after revert");

        // Явная отмена очищает очередь, после чего можно поставить новую.
        registry.cancelRepGrant(user);
        (queued,) = registry.pendingRepGrants(user);
        assertEq(queued, 0, "queue cleared");

        registry.queueRepGrant(user, 10);
        vm.warp(block.timestamp + registry.REP_GRANT_DELAY() + 1);
        registry.executeRepGrant(user);
        assertEq(registry.rep(user), 10, "only new grant executed");
    }

    function test_ExecuteRepGrantAddsToExisting() public {
        // author получает 30 rep за одобренную работу (validateWork)
        uint256 pid = _project();
        uint256 wid = _work(pid);

        vm.prank(validator);
        registry.validateWork(wid, 0, 0, true);
        assertEq(registry.rep(author), 30, "rep from work");

        // Очередь на 50 rep не должна перезаписать эти 30
        registry.queueRepGrant(author, 50);
        vm.warp(block.timestamp + registry.REP_GRANT_DELAY() + 1);
        registry.executeRepGrant(author);

        assertEq(registry.rep(author), 80, "30 + 50 = 80, not 50");
    }

    function test_ExecuteRepGrantRevertsWithoutQueue() public {
        address user = address(0x7777);

        // Очереди нет вообще
        vm.expectRevert(WorkRegistryV6.NothingToRetry.selector);
        registry.executeRepGrant(user);

        // Очередь исполнена один раз
        registry.queueRepGrant(user, 10);
        vm.warp(block.timestamp + registry.REP_GRANT_DELAY() + 1);
        registry.executeRepGrant(user);
        assertEq(registry.rep(user), 10, "first execution");

        // Повторный вызов без новой очереди — реверт, rep не меняется
        vm.expectRevert(WorkRegistryV6.NothingToRetry.selector);
        registry.executeRepGrant(user);
        assertEq(registry.rep(user), 10, "rep unchanged");
    }

    function test_RepGrantedOnceAcrossCancelAndReopen() public {
        uint256 pid = _project();
        uint256 wid = _work(pid);

        vm.prank(validator);
        registry.validateWork(wid, 0, 0, true);
        assertEq(registry.rep(author), 30, "author +30 on approve");
        assertEq(registry.rep(validator), 101, "validator +1 on approve");
        assertTrue(registry.repGranted(wid), "repGranted set on approve");

        uint256 dep = registry.disputeDeposit(pid);

        // Первый спор остаётся без жюри и отменяется по таймауту.
        vm.prank(projectOwner);
        uint256 did = registry.openDispute{value: dep}(wid, "first");
        uint256 seedBlock = registry.disputeSeedBlock(did);
        vm.roll(seedBlock + registry.SEED_WINDOW() + 1);
        registry.cancelDispute(did);

        assertEq(uint256(_status(wid)), uint256(WorkRegistryV6.WorkStatusV6.APPROVED_PENDING));
        assertEq(registry.rep(author), 30, "no regrant on cancel");
        assertEq(registry.rep(validator), 101, "no regrant to validator on cancel");

        // Повторный спор в том же временном окне: победа автора.
        vm.prank(projectOwner);
        uint256 did2 = registry.openDispute{value: dep}(wid, "second");
        _assign(did2);
        _voteAll(did2, true);
        registry.resolveDispute(did2);

        assertEq(uint256(_status(wid)), uint256(WorkRegistryV6.WorkStatusV6.APPROVED));
        assertEq(registry.rep(author), 30, "still 30, not 60");
        // Валидатор наказан слэшем (101 -> 51), а не получил ещё +1.
        assertEq(registry.rep(validator), 51, "validator slashed, not regranted");
    }

    function test_RepGrantedOnceOnApproveAndFinalize() public {
        uint256 pid = _project();
        uint256 wid = _work(pid);

        vm.prank(validator);
        registry.validateWork(wid, 0, 0, true);

        // Approve резервирует эскроу и сразу начисляет rep ровно один раз.
        assertEq(registry.rep(author), 30, "author +30 on approve");
        assertEq(registry.rep(validator), 101, "validator +1 on approve");
        assertTrue(registry.repGranted(wid), "repGranted set on approve");
        assertEq(registry.repGrantCount(wid), 1, "one grant");

        vm.warp(registry.workDisputeWindowEnd(wid) + 1);
        registry.finalizeWork(wid);

        assertEq(registry.rep(author), 30, "no regrant on finalize");
        assertEq(registry.rep(validator), 101, "validator unchanged on finalize");
        assertEq(registry.repGrantCount(wid), 1, "still one grant");

        vm.expectRevert(WorkRegistryV6.InvalidStatus.selector);
        registry.finalizeWork(wid);
    }

    // ------------------------------------------------------------------
    // Пункт 8A: эскроу награды проекта
    // ------------------------------------------------------------------
    function test_RegisterProjectRequiresRewardEscrow() public {
        address newcomer = address(0xBEEF);
        token.transfer(newcomer, REWARD);

        // Без approve реестр не может списать награду.
        vm.prank(newcomer);
        vm.expectRevert();
        registry.registerProject(REWARD, DEPOSIT, FEE_BPS, WorkRegistryV6.ValidationMode.DELEGATED);

        // С approve регистрация переводит reward в эскроу реестра.
        vm.prank(newcomer);
        token.approve(address(registry), REWARD);
        vm.prank(newcomer);
        uint256 pid = registry.registerProject(REWARD, DEPOSIT, FEE_BPS, WorkRegistryV6.ValidationMode.DELEGATED);

        assertEq(_projectEscrow(pid), REWARD, "project escrow funded");
        assertEq(token.balanceOf(address(registry)), REWARD, "tokens held by registry");
        assertEq(token.balanceOf(newcomer), 0, "owner paid reward");
    }

    /// @dev Fee-on-transfer токен: реестр получает 99 из 100, поэтому
    ///      регистрация ревертит вместо создания необеспеченного эскроу.
    function test_RegisterProjectRejectsFeeOnTransfer() public {
        FeeOnTransferToken feeToken = new FeeOnTransferToken();
        WorkRegistryV6 feeRegistry = new WorkRegistryV6(address(feeToken), address(this));

        feeToken.approve(address(feeRegistry), type(uint256).max);

        vm.expectRevert(
            abi.encodeWithSelector(
                WorkRegistryV6.TokenTransferShortfall.selector, 99 ether, REWARD
            )
        );
        feeRegistry.registerProject(REWARD, DEPOSIT, FEE_BPS, WorkRegistryV6.ValidationMode.DELEGATED);
    }

    function test_ApproveSpendsEscrowNotMint() public {
        uint256 pid = _project();
        uint256 supplyBefore = token.totalSupply();
        uint256 registryBalanceBefore = token.balanceOf(address(registry));

        uint256 wid = _work(pid);
        assertEq(_projectEscrow(pid), REWARD, "escrow reserved at registration");

        vm.prank(validator);
        registry.validateWork(wid, 0, 0, true);

        // Approve списывает эскроу, но не минтит: предложение не меняется.
        assertEq(_projectEscrow(pid), 0, "project escrow spent");
        assertEq(_escrow(wid), REWARD, "reward reserved for work");
        assertEq(token.totalSupply(), supplyBefore, "no new supply");
        assertEq(token.balanceOf(address(registry)), registryBalanceBefore, "no token movement");

        // Фактический баланс реестра падает на reward только при выплате.
        vm.warp(registry.workDisputeWindowEnd(wid) + 1);
        registry.finalizeWork(wid);
        vm.prank(author);
        registry.withdrawToken();
        registry.withdrawToken(); // fee принадлежит owner == address(this)

        assertEq(token.balanceOf(address(registry)), 0, "registry balance falls by reward");
        assertEq(token.totalSupply(), supplyBefore, "supply still unchanged");
    }

    function test_ApproveRevertsWhenEscrowInsufficient() public {
        uint256 pid = _project();

        // Первая работа расходует весь эскроу.
        uint256 first = _work(pid);
        vm.prank(validator);
        registry.validateWork(first, 0, 0, true);
        assertEq(_projectEscrow(pid), 0, "escrow spent");

        // Вторая работа не может быть одобрена без пополнения.
        uint256 second = _work(pid);
        vm.prank(validator);
        vm.expectRevert(WorkRegistryV6.InsufficientRewardEscrow.selector);
        registry.validateWork(second, 0, 0, true);

        // Отклонение не требует эскроу и работает как раньше.
        vm.prank(validator);
        registry.validateWork(second, 0, 0, false);
        assertEq(uint256(_status(second)), uint256(WorkRegistryV6.WorkStatusV6.REJECTED));
    }

    function test_TopUpRewardEscrowOnlyProjectOwner() public {
        uint256 pid = _project();

        vm.prank(author);
        vm.expectRevert(WorkRegistryV6.NotProjectOwner.selector);
        registry.topUpRewardEscrow(pid, 10 ether);

        _topUp(pid, 10 ether);
        assertEq(_projectEscrow(pid), REWARD + 10 ether, "escrow topped up");
    }

    function test_ProjectCloseReturnsEscrowViaPull() public {
        uint256 pid = _project();

        vm.prank(projectOwner);
        registry.setProjectActive(pid, false);

        // Возврат идёт в pendingTokenWithdrawals, а не прямым transfer.
        assertEq(_projectEscrow(pid), 0, "escrow cleared");
        assertEq(registry.pendingTokenWithdrawals(projectOwner), REWARD, "escrow credited");
        assertEq(token.balanceOf(address(registry)), REWARD, "tokens still in registry");
        assertEq(token.balanceOf(projectOwner), 1_000_000 ether - REWARD, "not pushed");

        vm.prank(projectOwner);
        registry.withdrawToken();

        assertEq(registry.pendingTokenWithdrawals(projectOwner), 0, "pull cleared");
        assertEq(token.balanceOf(projectOwner), 1_000_000 ether, "escrow returned");
    }

    // ------------------------------------------------------------------
    // Деактивация блокируется отложенной наградой
    // ------------------------------------------------------------------
    function test_ProjectDeactivationBlockedByPendingReward() public {
        uint256 pid = _project();

        // Первая работа забирает весь эскроу проекта.
        uint256 first = _work(pid);
        vm.prank(validator);
        registry.validateWork(first, 0, 0, true);
        assertEq(_projectEscrow(pid), 0, "escrow spent by first work");

        // Вторая работа отклонена; автор выигрывает спор, эскроу пуст,
        // поэтому награда откладывается и учитывается по проекту.
        uint256 second = _work(pid);
        vm.prank(validator);
        registry.validateWork(second, 0, 0, false);

        uint256 did = _open(second, pid, author);

        // Пока спор открыт, деактивация тоже запрещена: его разрешение
        // после возврата эскроу могло бы отложить новую награду.
        vm.prank(projectOwner);
        vm.expectRevert(WorkRegistryV6.OpenDisputeOutstanding.selector);
        registry.setProjectActive(pid, false);

        _assign(did);
        _voteAll(did, true);
        registry.resolveDispute(did);

        assertEq(registry.pendingReward(second), REWARD, "reward deferred");
        assertEq(registry.pendingRewardByProject(pid), REWARD, "project pending tracked");

        // Деактивация при непогашенном обязательстве запрещена.
        vm.prank(projectOwner);
        vm.expectRevert(WorkRegistryV6.PendingRewardOutstanding.selector);
        registry.setProjectActive(pid, false);

        // Включение не блокируется даже при pendingReward.
        vm.prank(projectOwner);
        registry.setProjectActive(pid, true);

        // Пополняем эскроу с запасом и гасим обязательство.
        uint256 extra = 10 ether;
        _topUp(pid, REWARD + extra);
        registry.claimReward(second);

        assertEq(registry.pendingReward(second), 0, "pending cleared");
        assertEq(registry.pendingRewardByProject(pid), 0, "project pending cleared");
        assertEq(_projectEscrow(pid), extra, "only surplus remains in escrow");

        // Ещё одна отклонённая работа: после деактивации открыть по ней
        // спор нельзя, иначе награда могла бы отложиться у проекта без
        // эскроу.
        uint256 third = _work(pid);
        vm.prank(validator);
        registry.validateWork(third, 0, 0, false);

        // Теперь деактивация разрешена, остаток уходит через pull.
        uint256 ownerBefore = registry.pendingTokenWithdrawals(projectOwner);
        vm.prank(projectOwner);
        registry.setProjectActive(pid, false);

        assertEq(_projectEscrow(pid), 0, "escrow cleared on deactivation");
        assertEq(registry.pendingTokenWithdrawals(projectOwner), ownerBefore + extra, "surplus credited");

        uint256 lateDeposit = registry.disputeDeposit(pid);
        vm.prank(author);
        vm.expectRevert(WorkRegistryV6.ProjectInactive.selector);
        registry.openDispute{value: lateDeposit}(third, "late");

        uint256 balanceBefore = token.balanceOf(projectOwner);
        vm.prank(projectOwner);
        registry.withdrawToken();
        assertEq(token.balanceOf(projectOwner), balanceBefore + extra, "surplus withdrawn via pull");
    }

    // ------------------------------------------------------------------
    // Pull-выплаты ERC20
    // ------------------------------------------------------------------
    function test_WithdrawToken() public {
        uint256 pid = _project();
        uint256 wid = _work(pid);

        vm.prank(validator);
        registry.validateWork(wid, 0, 0, true);

        vm.warp(block.timestamp + registry.DISPUTE_WINDOW() + 1);
        registry.finalizeWork(wid);

        uint256 fee = (REWARD * FEE_BPS) / 10_000;
        assertEq(registry.pendingTokenWithdrawals(author), REWARD - fee);

        vm.prank(author);
        registry.withdrawToken();
        assertEq(token.balanceOf(author), REWARD - fee);
        assertEq(registry.pendingTokenWithdrawals(author), 0);
    }
}
