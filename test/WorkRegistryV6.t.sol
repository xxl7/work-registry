// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import "forge-std/Test.sol";
import "../src/WorkToken.sol";
import "../src/WorkRegistryV6.sol";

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

    // ------------------------------------------------------------------
    // H-3: депозит возвращается при approve
    // ------------------------------------------------------------------
    function test_DepositRefundedOnApprove() public {
        uint256 pid = _project();
        uint256 wid = _work(pid);

        vm.prank(validator);
        registry.validateWork(wid, 0, 0, true);

        assertEq(registry.pendingWithdrawals(author), DEPOSIT, "deposit credited");
        assertEq(token.balanceOf(address(registry)), REWARD, "escrow minted");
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
    // Fallback: сбой минта не блокирует спор и не запирает стейки
    // ------------------------------------------------------------------
    function test_DeferredRewardWhenMintFails() public {
        uint256 pid = _project();
        uint256 wid = _work(pid);

        vm.prank(validator);
        registry.validateWork(wid, 0, 0, false);

        uint256 did = _open(wid, pid, author);
        _assign(did);
        address[3] memory jury = registry.getJury(did);

        token.revokeRole(token.MINTER_ROLE(), address(registry));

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

        vm.expectRevert(WorkRegistryV6.MintFailedRevert.selector);
        registry.claimReward(wid);
        assertEq(registry.pendingReward(wid), REWARD, "still pending");

        token.grantRole(token.MINTER_ROLE(), address(registry));
        registry.claimReward(wid);

        uint256 fee = (REWARD * FEE_BPS) / 10_000;
        assertEq(registry.pendingReward(wid), 0, "pending cleared");
        assertTrue(registry.rewardPaid(wid), "rewardPaid");
        assertEq(registry.pendingTokenWithdrawals(author), REWARD - fee, "author payout");
        assertEq(registry.pendingTokenWithdrawals(address(this)), fee, "protocol fee");
    }

    // ------------------------------------------------------------------
    // Минт упал на validateWork: после окна — отложенная выплата, а не лимб
    // ------------------------------------------------------------------
    function test_SettleFailedMintAfterWindow() public {
        uint256 pid = _project();
        uint256 wid = _work(pid);

        token.revokeRole(token.MINTER_ROLE(), address(registry));

        vm.prank(validator);
        registry.validateWork(wid, 0, 0, true);

        assertEq(uint256(_status(wid)), uint256(WorkRegistryV6.WorkStatusV6.APPROVED_PENDING));
        assertTrue(registry.mintFailed(wid), "mint failed");
        assertEq(registry.pendingWithdrawals(author), DEPOSIT, "deposit refunded");
        assertEq(registry.rep(author), 0, "no rep on failed mint");

        vm.expectRevert(WorkRegistryV6.DisputeWindowOpen.selector);
        registry.settleFailedMint(wid);

        vm.warp(registry.workDisputeWindowEnd(wid) + 1);
        registry.settleFailedMint(wid);

        assertEq(uint256(_status(wid)), uint256(WorkRegistryV6.WorkStatusV6.APPROVED), "approved");
        assertEq(registry.pendingReward(wid), REWARD, "reward deferred");
        assertEq(registry.rep(author), 30, "author rep granted once");
        assertEq(registry.rep(validator), 101, "validator rep granted once");

        vm.expectRevert(WorkRegistryV6.InvalidStatus.selector);
        registry.settleFailedMint(wid);

        vm.expectRevert(WorkRegistryV6.MintFailedRevert.selector);
        registry.claimReward(wid);
        assertEq(registry.pendingReward(wid), REWARD, "still pending");

        token.grantRole(token.MINTER_ROLE(), address(registry));
        registry.claimReward(wid);

        uint256 fee = (REWARD * FEE_BPS) / 10_000;
        assertEq(registry.pendingReward(wid), 0, "pending cleared");
        assertTrue(registry.rewardPaid(wid), "rewardPaid");
        assertEq(registry.pendingTokenWithdrawals(author), REWARD - fee, "author payout");
        assertEq(registry.pendingTokenWithdrawals(address(this)), fee, "protocol fee");
    }

    // ------------------------------------------------------------------
    // mintFailed: спор по одобрению разрешён (priorStatus = APPROVED_PENDING)
    // ------------------------------------------------------------------
    function test_DisputeAllowedForFailedMintApproval() public {
        uint256 pid = _project();
        uint256 wid = _work(pid);

        token.revokeRole(token.MINTER_ROLE(), address(registry));

        vm.prank(validator);
        registry.validateWork(wid, 0, 0, true);
        assertTrue(registry.mintFailed(wid), "mint failed");
        assertEq(_escrow(wid), 0, "no escrow");

        // Заказчик может оспорить одобрение, несмотря на сбой минта
        uint256 did = _open(wid, pid, projectOwner);
        _assign(did);
        _voteAll(did, true);
        registry.resolveDispute(did);

        // Автор победил: минт всё ещё сломан -> отложенная награда
        assertEq(uint256(_status(wid)), uint256(WorkRegistryV6.WorkStatusV6.APPROVED));
        assertEq(registry.pendingReward(wid), REWARD, "reward deferred");
        assertTrue(registry.disputeResolved(wid), "dispute closed");
        assertEq(registry.rep(author), 30, "rep granted once");

        token.grantRole(token.MINTER_ROLE(), address(registry));
        registry.claimReward(wid);

        uint256 fee = (REWARD * FEE_BPS) / 10_000;
        assertEq(registry.pendingTokenWithdrawals(author), REWARD - fee, "author paid");
    }

    // ------------------------------------------------------------------
    // CANCELLED по mintFailed-одобрению: награда откладывается, не REJECTED
    // ------------------------------------------------------------------
    function test_CancelledDisputeOnFailedMintDefersReward() public {
        uint256 pid = _project();
        uint256 wid = _work(pid);

        token.revokeRole(token.MINTER_ROLE(), address(registry));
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
        assertEq(registry.pendingReward(wid), REWARD, "reward deferred");
        assertTrue(registry.disputeResolved(wid), "closed");

        token.grantRole(token.MINTER_ROLE(), address(registry));
        registry.claimReward(wid);

        uint256 fee = (REWARD * FEE_BPS) / 10_000;
        assertEq(registry.pendingTokenWithdrawals(author), REWARD - fee, "author paid");
    }

    // ------------------------------------------------------------------
    // claimReward: двойной сбой минта не теряет награду
    // ------------------------------------------------------------------
    function test_ClaimRewardTwiceFailsThenSucceeds() public {
        uint256 pid = _project();
        uint256 wid = _work(pid);

        // Минт сломан на approve -> pendingReward после окна спора
        token.revokeRole(token.MINTER_ROLE(), address(registry));
        vm.prank(validator);
        registry.validateWork(wid, 0, 0, true);

        vm.warp(registry.workDisputeWindowEnd(wid) + 1);
        registry.settleFailedMint(wid);

        assertEq(uint256(_status(wid)), uint256(WorkRegistryV6.WorkStatusV6.APPROVED));
        assertEq(registry.pendingReward(wid), REWARD, "reward pending");
        assertFalse(registry.rewardPaid(wid), "not paid");

        // Первый сбой: реверт, pendingReward цел
        vm.expectRevert(WorkRegistryV6.MintFailedRevert.selector);
        registry.claimReward(wid);
        assertEq(registry.pendingReward(wid), REWARD, "intact after failure 1");
        assertFalse(registry.rewardPaid(wid), "still unpaid after failure 1");

        // Второй сбой: минт всё ещё сломан, pendingReward снова цел
        vm.expectRevert(WorkRegistryV6.MintFailedRevert.selector);
        registry.claimReward(wid);
        assertEq(registry.pendingReward(wid), REWARD, "intact after failure 2");
        assertFalse(registry.rewardPaid(wid), "still unpaid after failure 2");

        // Восстановили минт: выплата ровно один раз
        token.grantRole(token.MINTER_ROLE(), address(registry));
        registry.claimReward(wid);

        uint256 fee = (REWARD * FEE_BPS) / 10_000;
        assertEq(registry.pendingReward(wid), 0, "pending cleared");
        assertTrue(registry.rewardPaid(wid), "paid once");
        assertEq(registry.pendingTokenWithdrawals(author), REWARD - fee, "author payout");
        assertEq(registry.pendingTokenWithdrawals(address(this)), fee, "protocol fee");

        // Повторный claim: NothingToWithdraw, балансы не меняются
        vm.expectRevert(WorkRegistryV6.NothingToWithdraw.selector);
        registry.claimReward(wid);
        assertEq(registry.pendingTokenWithdrawals(author), REWARD - fee, "no double pay");
        assertEq(registry.pendingTokenWithdrawals(address(this)), fee, "no double fee");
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

    function test_RepGrantedAfterRetryMintFinalize() public {
        uint256 pid = _project();
        uint256 wid = _work(pid);

        // Минт падает на approve: rep не начисляется, пока выплаты нет
        token.revokeRole(token.MINTER_ROLE(), address(registry));
        vm.prank(validator);
        registry.validateWork(wid, 0, 0, true);
        assertEq(registry.rep(author), 0, "no rep while mint failed");

        // retryMint восстанавливает escrow, но rep ещё не фиксируется
        token.grantRole(token.MINTER_ROLE(), address(registry));
        registry.retryMint(wid);
        assertEq(registry.rep(author), 0, "retryMint grants nothing yet");

        // Терминальное одобрение: ровно одно начисление
        vm.warp(registry.workDisputeWindowEnd(wid) + 1);
        registry.finalizeWork(wid);

        assertEq(registry.rep(author), 30, "author +30 once on finalize");
        assertEq(registry.rep(validator), 101, "validator +1 once on finalize");
        assertTrue(registry.repGranted(wid), "repGranted set");

        vm.expectRevert(WorkRegistryV6.InvalidStatus.selector);
        registry.finalizeWork(wid);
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
