// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import "forge-std/Test.sol";
import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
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

/// @dev ERC20 с fee только на ВЫХОДЕ из реестра (from == registry): провяет
///      S-9 `_pushExact` в withdrawToken, не мешая registerProject/_pullExact.
contract FeeOnTransferOutToken is ERC20 {
    address public registry;

    constructor() ERC20("FeeOut", "FOT") {
        _mint(msg.sender, 1_000_000 ether);
    }

    function setRegistry(address r) external {
        registry = r;
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from == registry && from != address(0) && to != address(0)) {
            uint256 fee = value / 100;
            if (fee > 0) super._update(from, address(0xdead), fee);
            super._update(from, to, value - fee);
        } else {
            super._update(from, to, value);
        }
    }
}

/// @dev V6.11 hook demo: `_seed` override (будущий Chainlink VRF). Возвращает
///      фиксированный ненулевой сид, поэтому assignJury работает без
///      blockhash — доказывает, что абстракция seed действительно виртуальна.
contract SeedOverrideRegistry is WorkRegistryV6 {
    uint256 public immutable FIXED_SEED;

    constructor(address _token, address _owner, uint256 _seed_) WorkRegistryV6(_token, _owner) {
        FIXED_SEED = _seed_;
    }

    function _seed(uint256) internal view override returns (uint256) {
        return FIXED_SEED;
    }
}

contract WorkRegistryV6Test is Test {
    WorkToken token;
    WorkRegistryV6 registry;

    address projectOwner = address(0xA11CE);
    address author      = address(0xB0B);
    address validator   = address(0xCA401);
    address validator2  = address(0xCA402);
    address j1          = address(0x1111);
    address j2          = address(0x2222);
    address j3          = address(0x3333);
    address j4          = address(0x4444);

    uint256 constant REWARD  = 100 ether;
    uint256 constant DEPOSIT = 0.001 ether;
    uint16  constant FEE_BPS = 200;

    function setUp() public {
        token = new WorkToken(address(this), address(this));
        registry = new WorkRegistryV6(address(token), address(this));

        token.transfer(projectOwner, 1_000_000 ether);
        vm.prank(projectOwner);
        token.approve(address(registry), type(uint256).max);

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

        vm.prank(j1); registry.becomeJuror{value: 0.5 ether}();
        vm.prank(j2); registry.becomeJuror{value: 0.5 ether}();
        vm.prank(j3); registry.becomeJuror{value: 0.5 ether}();
        vm.prank(j4); registry.becomeJuror{value: 0.5 ether}();
    }

    // ------------------------------------------------------------------
    // Хелперы
    // ------------------------------------------------------------------
    function _project(uint256 reward) internal returns (uint256 pid) {
        vm.prank(projectOwner);
        pid = registry.registerProject(reward, DEPOSIT, FEE_BPS);
        vm.prank(projectOwner);
        registry.addValidator(pid, validator);
        vm.prank(projectOwner);
        registry.addValidator(pid, validator2);
    }

    /// @dev S-2: одобрение требует кворум 2 из N.
    function _approve(uint256 workId) internal {
        vm.prank(validator);
        registry.validateWork(workId, 0, 0, true);
        vm.prank(validator2);
        registry.validateWork(workId, 0, 0, true);
    }

    function _project() internal returns (uint256 pid) {
        return _project(REWARD);
    }

    function _work(uint256 pid) internal returns (uint256 wid) {
        vm.prank(author);
        wid = registry.submitWork{value: DEPOSIT}(pid, "ipfs://work", 0);
    }

    /// @dev Перед открытием спора прокручиваем блоки: арбитры должны были
    ///      вступить до момента openDispute (защита от post-seed grind).
    function _open(uint256 wid, uint256 pid, address who) internal returns (uint256 did) {
        uint256 dep = registry.disputeDeposit(pid);
        vm.roll(block.number + 10);
        vm.prank(who);
        did = registry.openDispute{value: dep}(wid, "reason");
    }

    function _hash(bool supportAuthor, bytes32 salt, uint256 disputeId, address juror)
        internal pure returns (bytes32)
    {
        return keccak256(abi.encodePacked(supportAuthor, salt, disputeId, juror));
    }

    function _assign(uint256 did) internal {
        uint256 seedBlock = registry.disputeSeedBlock(did);
        vm.roll(seedBlock + 1);
        vm.setBlockhash(seedBlock, keccak256(abi.encodePacked("seed", did)));
        registry.assignJury(did);
    }

    function _voteAll(uint256 did, bool supportAuthor) internal {
        address[] memory jury = registry.getJury(did);
        bytes32 salt = keccak256("salt");
        for (uint256 i = 0; i < jury.length; i++) {
            vm.prank(jury[i]);
            registry.commitVote(did, _hash(supportAuthor, salt, did, jury[i]));
        }
        vm.warp(block.timestamp + registry.COMMIT_WINDOW() + 1);
        for (uint256 i = 0; i < jury.length; i++) {
            vm.prank(jury[i]);
            registry.revealVote(did, supportAuthor, salt);
        }
        vm.warp(block.timestamp + registry.REVEAL_WINDOW() + 1);
    }

    function _status(uint256 wid) internal view returns (WorkRegistryV6.WorkStatusV6 s) {
        (,,,, s,,,) = registry.works(wid);
    }

    function _validatorOf(uint256 wid) internal view returns (address v) {
        (,,,,,, v,) = registry.works(wid);
    }

    function _escrow(uint256 wid) internal view returns (uint256 e) {
        (,,,,,,, e) = registry.works(wid);
    }

    function _projectEscrow(uint256 pid) internal view returns (uint256 e) {
        (,,,,, e) = registry.projects(pid);
    }

    function _projectActive(uint256 pid) internal view returns (bool a) {
        (,,,, a,) = registry.projects(pid);
    }

    function _topUp(uint256 pid, uint256 amount) internal {
        vm.prank(projectOwner);
        registry.topUpRewardEscrow(pid, amount);
    }

    /// @dev S-3: решает спор и, если решение отложено (ждём апелляцию),
    ///      проматывает окно апелляции и финализирует.
    function _resolve(uint256 did) internal {
        registry.resolveDispute(did);
        (WorkRegistryV6.DisputeStatus st,,,,) = registry.disputeState(did);
        if (st == WorkRegistryV6.DisputeStatus.RESOLVED_PENDING_APPEAL) {
            vm.warp(registry.disputeAppealDeadline(did) + 1);
            registry.finalizeDispute(did);
        }
    }

    // ------------------------------------------------------------------
    // H-3: депозит возвращается при approve, rep — только при finalize
    // ------------------------------------------------------------------
    function test_DepositRefundedOnApprove() public {
        uint256 pid = _project();
        uint256 wid = _work(pid);

        _approve(wid);

        assertEq(registry.pendingWithdrawals(author), DEPOSIT, "deposit credited");
        assertEq(token.balanceOf(address(registry)), REWARD, "escrow funded at registration");
        assertEq(_projectEscrow(pid), 0, "project escrow spent");
        assertEq(_escrow(wid), REWARD, "work escrow reserved");
        assertEq(token.balanceOf(author), 0, "no push transfer");
        assertEq(registry.rep(author), 0, "rep deferred to finalize");
        assertEq(registry.rep(validator), 100, "validator rep not yet granted");

        vm.warp(registry.workDisputeWindowEnd(wid) + 1);
        registry.finalizeWork(wid);
        assertEq(registry.rep(author), 30, "author rep on finalize");
        assertEq(registry.rep(validator), 101, "validator rep on finalize");
    }

    // ------------------------------------------------------------------
    // H-4: победа автора над REJECTED платит ровно один раз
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

        address[] memory jury = registry.getJury(did);
        assertTrue(jury[0] != author && jury[0] != projectOwner && jury[0] != validator);

        _voteAll(did, true);
        _resolve(did);

        uint256 fee = (REWARD * FEE_BPS) / 10_000;
        assertEq(registry.pendingTokenWithdrawals(author), REWARD - fee, "author reward credited");
        assertEq(registry.pendingTokenWithdrawals(address(this)), fee, "protocol fee credited");
        assertTrue(registry.rewardPaid(wid), "rewardPaid set");
        assertTrue(registry.disputeResolved(wid), "disputeResolved set");
        // F-2: unallocated (округление jurorPool) теперь идёт победителю.
        uint256 jurorPoolF = dep / 10;
        uint256 unallocated = jurorPoolF - 3 * (jurorPoolF / 3);
        assertEq(
            registry.pendingWithdrawals(author),
            depositBefore + dep / 2 + dep / 5 + unallocated,
            "deposit + winner half + 20% cut"
        );
        assertEq(registry.rep(author), 30, "author rep granted");
        assertEq(registry.rep(validator), 50, "wrong rejection slashed, no +1");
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
        _resolve(did);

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
        address[] memory jury = registry.getJury(did);

        for (uint256 i = 0; i < 3; i++) {
            assertEq(registry.lockedStakes(jury[i]), 0.5 ether);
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

        uint256 first = _work(pid);
        _approve(first);
        assertEq(_projectEscrow(pid), 0, "escrow spent by first work");

        uint256 wid = _work(pid);
        vm.prank(validator);
        registry.validateWork(wid, 0, 0, false);

        uint256 did = _open(wid, pid, author);
        _assign(did);
        address[] memory jury = registry.getJury(did);

        vm.expectRevert(WorkRegistryV6.NothingToWithdraw.selector);
        registry.claimReward(wid);

        _voteAll(did, true);
        _resolve(did);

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

        _approve(wid);
        assertEq(_escrow(wid), REWARD, "escrow reserved at approve");
        assertEq(_projectEscrow(pid), 0, "project escrow spent");

        uint256 did = _open(wid, pid, projectOwner);
        _assign(did);
        _voteAll(did, true);
        _resolve(did);

        assertEq(uint256(_status(wid)), uint256(WorkRegistryV6.WorkStatusV6.APPROVED));
        assertEq(registry.pendingReward(wid), 0, "no deferral");
        assertTrue(registry.rewardPaid(wid), "paid");
        assertTrue(registry.disputeResolved(wid), "dispute closed");
        assertEq(registry.rep(author), 30, "rep granted once");
        assertEq(registry.rep(validator), 101, "correct approval: +1, no slash");

        uint256 fee = (REWARD * FEE_BPS) / 10_000;
        assertEq(registry.pendingTokenWithdrawals(author), REWARD - fee, "author paid");
    }

    // ------------------------------------------------------------------
    // Валидатор проиграл спор по одобрению: слэш + escrow возвращается
    // владельцу проекта (не протоколу)
    // ------------------------------------------------------------------
    function test_ValidatorLosesApprovedDisputeEscrowReturnedToProject() public {
        uint256 pid = _project();
        uint256 wid = _work(pid);

        _approve(wid);

        uint256 did = _open(wid, pid, projectOwner);
        _assign(did);
        _voteAll(did, false);
        _resolve(did);

        assertEq(uint256(_status(wid)), uint256(WorkRegistryV6.WorkStatusV6.REJECTED), "rejected");
        assertEq(_projectEscrow(pid), REWARD, "escrow returned to project");
        assertEq(registry.pendingTokenWithdrawals(address(this)), 0, "protocol got no escrow");
        assertEq(registry.rep(validator), 50, "wrong approval slashed");
        assertEq(registry.rep(author), 0, "author not rewarded");
        assertFalse(registry.rewardPaid(wid), "not paid");
    }

    // ------------------------------------------------------------------
    // CANCELLED по одобрению: escrow освобождается автору, не REJECTED
    // ------------------------------------------------------------------
    function test_CancelledDisputeReleasesReservedEscrow() public {
        uint256 pid = _project();
        uint256 wid = _work(pid);

        _approve(wid);

        uint256 did = _open(wid, pid, projectOwner);
        _assign(did);

        address[] memory jury = registry.getJury(did);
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

        _resolve(did);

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

        uint256 first = _work(pid);
        _approve(first);
        assertEq(_projectEscrow(pid), 0, "escrow spent");

        uint256 wid = _work(pid);
        vm.prank(validator);
        registry.validateWork(wid, 0, 0, false);

        uint256 did = _open(wid, pid, author);
        _assign(did);
        _voteAll(did, true);
        _resolve(did);

        assertEq(uint256(_status(wid)), uint256(WorkRegistryV6.WorkStatusV6.APPROVED));
        assertEq(registry.pendingReward(wid), REWARD, "reward pending");
        assertFalse(registry.rewardPaid(wid), "not paid");

        vm.expectRevert(WorkRegistryV6.InsufficientRewardEscrow.selector);
        registry.claimReward(wid);
        assertEq(registry.pendingReward(wid), REWARD, "intact after failure 1");
        assertFalse(registry.rewardPaid(wid), "still unpaid after failure 1");

        vm.expectRevert(WorkRegistryV6.InsufficientRewardEscrow.selector);
        registry.claimReward(wid);
        assertEq(registry.pendingReward(wid), REWARD, "intact after failure 2");

        _topUp(pid, REWARD);
        uint256 authorBefore = registry.pendingTokenWithdrawals(author);
        uint256 ownerBefore = registry.pendingTokenWithdrawals(address(this));
        registry.claimReward(wid);

        uint256 fee = (REWARD * FEE_BPS) / 10_000;
        assertEq(registry.pendingReward(wid), 0, "pending cleared");
        assertTrue(registry.rewardPaid(wid), "paid once");
        assertEq(registry.pendingTokenWithdrawals(author), authorBefore + REWARD - fee, "author payout");
        assertEq(registry.pendingTokenWithdrawals(address(this)), ownerBefore + fee, "protocol fee");

        vm.expectRevert(WorkRegistryV6.NothingToWithdraw.selector);
        registry.claimReward(wid);
        assertEq(registry.pendingTokenWithdrawals(author), authorBefore + REWARD - fee, "no double pay");
    }

    // ------------------------------------------------------------------
    // A-6: claimReward разрешён при открытом споре по другой работе.
    // Эскроу спора изолирован в w.escrow и не расходуется.
    // ------------------------------------------------------------------
    function test_ClaimRewardAllowedDuringOtherOpenDispute() public {
        uint256 pid = _project();

        // Валидатор должен пережить слэш в споре по W1 и провалидировать W2.
        registry.queueRepGrant(validator, 100);
        vm.warp(block.timestamp + registry.REP_GRANT_DELAY() + 1);
        registry.executeRepGrant(validator);

        // W0 забирает эскроу, поэтому выплата по W1 уходит в deferred.
        uint256 w0 = _work(pid);
        _approve(w0);
        assertEq(_projectEscrow(pid), 0, "escrow drained");

        uint256 w1 = _work(pid);
        vm.prank(validator);
        registry.validateWork(w1, 0, 0, false);

        uint256 d1 = _open(w1, pid, author);
        _assign(d1);
        _voteAll(d1, true);
        _resolve(d1);

        assertEq(registry.pendingReward(w1), REWARD, "W1 deferred");
        assertEq(uint256(_status(w1)), uint256(WorkRegistryV6.WorkStatusV6.APPROVED), "W1 approved");

        // W2 одобряется: его награда изолируется в w.escrow.
        _topUp(pid, REWARD);
        uint256 w2 = _work(pid);
        _approve(w2);
        assertEq(_escrow(w2), REWARD, "W2 escrow reserved");
        assertEq(_projectEscrow(pid), 0, "project escrow drained by W2");

        // Свободный эскроу для выплаты W1.
        _topUp(pid, REWARD);
        assertEq(_projectEscrow(pid), REWARD, "free escrow funded");

        // W2 остаётся в открытом споре.
        uint256 d2 = _open(w2, pid, projectOwner);
        _assign(d2);
        assertEq(registry.openDisputesByProject(pid), 1, "W2 dispute open");
        assertEq(_escrow(w2), REWARD, "W2 escrow untouched");

        // A-6: выплата W1 при открытом споре по W2 должна пройти.
        uint256 authorBefore = registry.pendingTokenWithdrawals(author);
        uint256 fee = (REWARD * FEE_BPS) / 10_000;
        registry.claimReward(w1);

        assertEq(registry.pendingReward(w1), 0, "W1 claimed");
        assertEq(registry.pendingTokenWithdrawals(author), authorBefore + REWARD - fee, "W1 paid");
        assertEq(_escrow(w2), REWARD, "open dispute escrow preserved");
        assertEq(_projectEscrow(pid), 0, "free escrow consumed");

        // Решение по W2 не затронуто и выплачивается штатно.
        _voteAll(d2, true);
        _resolve(d2);
        assertEq(registry.openDisputesByProject(pid), 0, "W2 dispute closed");
        assertEq(
            registry.pendingTokenWithdrawals(author),
            authorBefore + 2 * (REWARD - fee),
            "W1 and W2 both paid"
        );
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

        address[] memory jury = registry.getJury(did);
        for (uint256 i = 0; i < 3; i++) {
            assertEq(registry.lockedStakes(jury[i]), 0.5 ether, "stake reserved");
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

        _approve(wid);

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
    // (в, финал): экономика спора: платит только большинство, стейк
    // раскрывшего не под риском. #7: breakevenReward убран из view.
    // ------------------------------------------------------------------
    function test_DisputeEconomics() public {
        _assertEconomics(1 ether, 0.01 ether, 0.001 ether, 0.0005 ether);
        _assertEconomics(100 ether, 0.5 ether, 0.05 ether, 0.025 ether);
        _assertEconomics(1000 ether, 5 ether, 0.5 ether, 0.25 ether);
    }

    function _assertEconomics(
        uint256 reward,
        uint256 expectedDeposit,
        uint256 expectedPool,
        uint256 expectedPayout
    ) internal {
        (uint256 d, uint256 pool, uint256 pay) = registry.disputeEconomics(_project(reward));

        assertEq(d, expectedDeposit, "deposit");
        assertEq(pool, expectedPool, "juror pool");
        assertEq(pay, expectedPayout, "majority payout");
        // 2 * payout + deposit/2 < reward => подкуп выгоден при 1 WORK == 1 ETH
        assertLt(2 * pay + d / 2, reward, "bribe profitable above breakeven");
    }

    // ------------------------------------------------------------------
    // S-3: disputeBreakeven = (2 * jurorPayout + deposit / 2) * (MAX_APPEALS+1).
    // Апелляции повышают порог: 0 инстанций 1x, 1 апелляция 2x, 2 — 3x.
    // ------------------------------------------------------------------
    function test_DisputeBreakeven() public {
        assertEq(registry.disputeBreakeven(_project(1 ether)), 0.024 ether, "breakeven reward=1");
        assertEq(registry.disputeBreakeven(_project(10 ether)), 0.12 ether, "breakeven reward=10");
        assertEq(registry.disputeBreakeven(_project(100 ether)), 1.2 ether, "breakeven reward=100");
        assertEq(registry.disputeBreakeven(_project(1000 ether)), 12 ether, "breakeven reward=1000");

        // Согласованность: perInstance = jurorPool(10%) + effWinner(70%) = 80%.
        (uint256 d,, ) = registry.disputeEconomics(_project(100 ether));
        uint256 perInstance = (d * 8_000) / 10_000;
        assertEq(
            perInstance * (registry.MAX_APPEALS() + 1),
            registry.disputeBreakeven(_project(100 ether)),
            "matches economics with appeals"
        );
    }

    // ------------------------------------------------------------------
    // S-3: апелляция 3 -> 5 -> 7 арбитров и рост bribeCost
    // ------------------------------------------------------------------
    function test_AppealRaisesJuryAndBreakeven() public {
        // Добираем арбитров до 7 (round 2 требует 7).
        address[3] memory more = [address(0x5555), address(0x6666), address(0x7777)];
        vm.deal(validator, 10 ether); // проигравшая сторона вносит апелляционный депозит
        for (uint256 i = 0; i < 3; i++) {
            registry.queueRepGrant(more[i], 50);
        }
        vm.warp(block.timestamp + registry.REP_GRANT_DELAY() + 1);
        uint256 stake = registry.JUROR_STAKE();
        for (uint256 i = 0; i < 3; i++) {
            registry.executeRepGrant(more[i]);
            vm.deal(more[i], 10 ether);
            vm.prank(more[i]);
            registry.becomeJuror{value: stake}();
        }

        uint256 pid = _project();
        uint256 wid = _work(pid);

        vm.prank(validator);
        registry.validateWork(wid, 0, 0, false); // REJECTED, validatorOf = validator

        uint256 base = registry.disputeDeposit(pid);
        uint256 singleRound = (base * 8_000) / 10_000;
        assertEq(
            registry.disputeBreakeven(pid),
            singleRound * (registry.MAX_APPEALS() + 1),
            "breakeven accounts for appeals"
        );
        assertGt(registry.disputeBreakeven(pid), singleRound, "appeals raise bribeCost");

        uint256 did = _open(wid, pid, author);
        _assign(did);
        assertEq(registry.disputeJurySize(did), 3, "round0 jury = 3");
        _voteAll(did, true);
        registry.resolveDispute(did);
        (WorkRegistryV6.DisputeStatus st0, , , , ) = registry.disputeState(did);
        assertEq(uint256(st0), uint256(WorkRegistryV6.DisputeStatus.RESOLVED_PENDING_APPEAL), "pending appeal");

        // Апелляция 1 (проигравшая сторона = validator): 5 арбитров, взнос 2*base.
        uint256 cost1 = registry.appealDeposit(pid, 0);
        assertEq(cost1, base * 2, "appeal cost round1");
        vm.prank(validator);
        registry.appeal{value: cost1}(did);
        assertEq(registry.disputeJurySize(did), 5, "round1 jury = 5");
        assertEq(uint256(registry.disputeRound(did)), 1, "round = 1");

        _assign(did);
        _voteAll(did, true);
        registry.resolveDispute(did);

        // Апелляция 2: 7 арбитров, взнос 4*base.
        uint256 cost2 = registry.appealDeposit(pid, 1);
        assertEq(cost2, base * 4, "appeal cost round2");
        vm.prank(validator);
        registry.appeal{value: cost2}(did);
        assertEq(registry.disputeJurySize(did), 7, "round2 jury = 7");
        assertEq(uint256(registry.disputeRound(did)), 2, "round = 2");

        _assign(did);
        _voteAll(did, true);
        registry.resolveDispute(did); // round == MAX_APPEALS => финализация
        (WorkRegistryV6.DisputeStatus st2, , , , ) = registry.disputeState(did);
        assertEq(uint256(st2), uint256(WorkRegistryV6.DisputeStatus.RESOLVED_AUTHOR), "final author");
        assertTrue(registry.disputeResolved(wid), "resolved");
        assertEq(registry.openDisputesByProject(pid), 0, "counter closed");
    }

    // ------------------------------------------------------------------
    // (г): таймлок на выдачу репутации
    // ------------------------------------------------------------------
    function test_RepGrantTimelock() public {        address user = address(0x9999);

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

        vm.expectRevert(WorkRegistryV6.PendingRepGrantExists.selector);
        registry.queueRepGrant(user, 10);
        (queued,) = registry.pendingRepGrants(user);
        assertEq(queued, 100, "queue unchanged after revert");

        registry.cancelRepGrant(user);
        (queued,) = registry.pendingRepGrants(user);
        assertEq(queued, 0, "queue cleared");

        registry.queueRepGrant(user, 10);
        vm.warp(block.timestamp + registry.REP_GRANT_DELAY() + 1);
        registry.executeRepGrant(user);
        assertEq(registry.rep(user), 10, "only new grant executed");
    }

    function test_ExecuteRepGrantAddsToExisting() public {
        uint256 pid = _project();
        uint256 wid = _work(pid);

        _approve(wid);
        vm.warp(registry.workDisputeWindowEnd(wid) + 1);
        registry.finalizeWork(wid);
        assertEq(registry.rep(author), 30, "rep from work");

        registry.queueRepGrant(author, 50);
        vm.warp(block.timestamp + registry.REP_GRANT_DELAY() + 1);
        registry.executeRepGrant(author);

        assertEq(registry.rep(author), 80, "30 + 50 = 80, not 50");
    }

    function test_ExecuteRepGrantRevertsWithoutQueue() public {
        address user = address(0x7777);

        vm.expectRevert(WorkRegistryV6.NothingToRetry.selector);
        registry.executeRepGrant(user);

        registry.queueRepGrant(user, 10);
        vm.warp(block.timestamp + registry.REP_GRANT_DELAY() + 1);
        registry.executeRepGrant(user);
        assertEq(registry.rep(user), 10, "first execution");

        vm.expectRevert(WorkRegistryV6.NothingToRetry.selector);
        registry.executeRepGrant(user);
        assertEq(registry.rep(user), 10, "rep unchanged");
    }

    function test_RepGrantedOnceAcrossCancelAndReopen() public {
        uint256 pid = _project();
        uint256 wid = _work(pid);

        _approve(wid);
        assertEq(registry.rep(author), 0, "rep deferred");
        assertFalse(registry.repGranted(wid), "not granted on approve");

        uint256 dep = registry.disputeDeposit(pid);

        vm.roll(block.number + 10);
        vm.prank(projectOwner);
        uint256 did = registry.openDispute{value: dep}(wid, "first");
        uint256 seedBlock = registry.disputeSeedBlock(did);
        vm.roll(seedBlock + registry.SEED_WINDOW() + 1);
        registry.cancelDispute(did);

        assertEq(uint256(_status(wid)), uint256(WorkRegistryV6.WorkStatusV6.APPROVED_PENDING));
        assertEq(registry.rep(author), 0, "no regrant on cancel");

        vm.roll(block.number + 10);
        vm.prank(projectOwner);
        uint256 did2 = registry.openDispute{value: dep}(wid, "second");
        _assign(did2);
        _voteAll(did2, true);
        _resolve(did2);

        assertEq(uint256(_status(wid)), uint256(WorkRegistryV6.WorkStatusV6.APPROVED));
        assertEq(registry.rep(author), 30, "still 30, not 60");
        assertEq(registry.rep(validator), 101, "correct approval: +1, no slash");
        assertEq(registry.repGrantCount(wid), 1, "granted once");
    }

    function test_RepGrantedOnceOnApproveAndFinalize() public {
        uint256 pid = _project();
        uint256 wid = _work(pid);

        _approve(wid);

        assertEq(registry.rep(author), 0, "no rep on approve");
        assertEq(registry.rep(validator), 100, "no rep on approve");
        assertFalse(registry.repGranted(wid), "not granted yet");
        assertEq(registry.repGrantCount(wid), 0, "no grant");

        vm.warp(registry.workDisputeWindowEnd(wid) + 1);
        registry.finalizeWork(wid);

        assertEq(registry.rep(author), 30, "author +30 on finalize");
        assertEq(registry.rep(validator), 101, "validator +1 on finalize");
        assertTrue(registry.repGranted(wid), "repGranted set");
        assertEq(registry.repGrantCount(wid), 1, "one grant");

        vm.expectRevert(WorkRegistryV6.InvalidStatus.selector);
        registry.finalizeWork(wid);
    }

    // ------------------------------------------------------------------
    // Пункт 8A: эскроу награды проекта
    // ------------------------------------------------------------------
    function test_RegisterProjectRequiresRewardEscrow() public {
        address newcomer = address(0xBEEF);
        token.transfer(newcomer, REWARD);

        vm.prank(newcomer);
        vm.expectRevert();
        registry.registerProject(REWARD, DEPOSIT, FEE_BPS);

        vm.prank(newcomer);
        token.approve(address(registry), REWARD);
        vm.prank(newcomer);
        uint256 pid = registry.registerProject(REWARD, DEPOSIT, FEE_BPS);

        assertEq(_projectEscrow(pid), REWARD, "project escrow funded");
        assertEq(token.balanceOf(address(registry)), REWARD, "tokens held by registry");
        assertEq(token.balanceOf(newcomer), 0, "owner paid reward");
    }

    function test_RegisterProjectRejectsFeeOnTransfer() public {
        FeeOnTransferToken feeToken = new FeeOnTransferToken();
        WorkRegistryV6 feeRegistry = new WorkRegistryV6(address(feeToken), address(this));

        feeToken.approve(address(feeRegistry), type(uint256).max);

        vm.expectRevert(
            abi.encodeWithSelector(
                WorkRegistryV6.TokenTransferShortfall.selector, 99 ether, REWARD
            )
        );
        feeRegistry.registerProject(REWARD, DEPOSIT, FEE_BPS);
    }

    function test_ApproveSpendsEscrowNotMint() public {
        uint256 pid = _project();
        uint256 supplyBefore = token.totalSupply();
        uint256 registryBalanceBefore = token.balanceOf(address(registry));

        uint256 wid = _work(pid);
        assertEq(_projectEscrow(pid), REWARD, "escrow reserved at registration");

        _approve(wid);

        assertEq(_projectEscrow(pid), 0, "project escrow spent");
        assertEq(_escrow(wid), REWARD, "reward reserved for work");
        assertEq(token.totalSupply(), supplyBefore, "no new supply");
        assertEq(token.balanceOf(address(registry)), registryBalanceBefore, "no token movement");

        vm.warp(registry.workDisputeWindowEnd(wid) + 1);
        registry.finalizeWork(wid);
        vm.prank(author);
        registry.withdrawToken();
        registry.withdrawToken();

        assertEq(token.balanceOf(address(registry)), 0, "registry balance falls by reward");
        assertEq(token.totalSupply(), supplyBefore, "supply still unchanged");
    }

    function test_ApproveRevertsWhenEscrowInsufficient() public {
        uint256 pid = _project();

        uint256 first = _work(pid);
        _approve(first);
        assertEq(_projectEscrow(pid), 0, "escrow spent");

        uint256 second = _work(pid);
        vm.prank(validator);
        registry.validateWork(second, 0, 0, true);
        vm.prank(validator2);
        vm.expectRevert(WorkRegistryV6.InsufficientRewardEscrow.selector);
        registry.validateWork(second, 0, 0, true);

        vm.prank(validator);
        registry.validateWork(second, 0, 0, false);
        assertEq(uint256(_status(second)), uint256(WorkRegistryV6.WorkStatusV6.REJECTED));
    }

    // ------------------------------------------------------------------
    // S-2: кворум одобрения 2 из N
    // ------------------------------------------------------------------
    function test_ValidatorQuorum() public {
        uint256 pid = _project();
        uint256 wid = _work(pid);

        // 1 подпись -> работа остаётся PENDING.
        vm.prank(validator);
        registry.validateWork(wid, 0, 0, true);
        assertEq(uint256(_status(wid)), uint256(WorkRegistryV6.WorkStatusV6.PENDING), "1 sig stays PENDING");
        assertEq(registry.approvalCount(wid), 1, "one approval");
        assertTrue(registry.validatorApprovals(wid, validator), "approval recorded");

        // Повторная подпись того же валидатора запрещена.
        vm.prank(validator);
        vm.expectRevert(WorkRegistryV6.AlreadyVoted.selector);
        registry.validateWork(wid, 0, 0, true);

        // 2-я подпись от другого валидатора -> APPROVED_PENDING.
        vm.prank(validator2);
        registry.validateWork(wid, 0, 0, true);
        assertEq(
            uint256(_status(wid)),
            uint256(WorkRegistryV6.WorkStatusV6.APPROVED_PENDING),
            "2 sigs approve"
        );
        assertEq(registry.approvalCount(wid), 2, "two approvals");
    }

    // ------------------------------------------------------------------
    // S-2: self-revoke закрывает зависание PENDING при 1 подписи из 2
    // ------------------------------------------------------------------
    function test_ValidatorCanRevokeOwnApproval() public {
        uint256 pid = _project();
        uint256 wid = _work(pid);

        // A подписал -> 1 подпись, PENDING.
        vm.prank(validator);
        registry.validateWork(wid, 0, 0, true);
        assertEq(registry.approvalCount(wid), 1, "one approval");
        assertEq(uint256(_status(wid)), uint256(WorkRegistryV6.WorkStatusV6.PENDING), "PENDING");
        assertEq(_validatorOf(wid), validator, "validatorOf = A");

        // A отзывает -> 0 подписей, validatorOf сброшен.
        vm.prank(validator);
        registry.revokeValidatorApproval(wid);
        assertEq(registry.approvalCount(wid), 0, "approval count 0");
        assertFalse(registry.validatorApprovals(wid, validator), "flag cleared");
        assertEq(_validatorOf(wid), address(0), "validatorOf reset");
        assertEq(uint256(_status(wid)), uint256(WorkRegistryV6.WorkStatusV6.PENDING), "still PENDING");

        // B подписывает -> 1 подпись, validatorOf = B.
        vm.prank(validator2);
        registry.validateWork(wid, 0, 0, true);
        assertEq(registry.approvalCount(wid), 1, "one approval again");
        assertEq(_validatorOf(wid), validator2, "validatorOf = B");

        // A подписывает снова -> кворум -> APPROVED_PENDING.
        vm.prank(validator);
        registry.validateWork(wid, 0, 0, true);
        assertEq(registry.approvalCount(wid), 2, "quorum");
        assertEq(
            uint256(_status(wid)),
            uint256(WorkRegistryV6.WorkStatusV6.APPROVED_PENDING),
            "APPROVED_PENDING"
        );
        assertEq(_validatorOf(wid), validator2, "rep goes to active approver");

        // Реп за одобрение уходит B, а не отозвавшему A.
        vm.warp(registry.workDisputeWindowEnd(wid) + 1);
        registry.finalizeWork(wid);
        assertEq(registry.rep(validator2), 101, "B got approval rep");
        assertEq(registry.rep(validator), 100, "revoked A got no rep");
    }

    function test_RevokeAfterQuorumReverts() public {
        uint256 pid = _project();
        uint256 wid = _work(pid);

        _approve(wid); // 2 подписи -> APPROVED_PENDING
        assertEq(
            uint256(_status(wid)),
            uint256(WorkRegistryV6.WorkStatusV6.APPROVED_PENDING),
            "APPROVED_PENDING"
        );

        vm.prank(validator);
        vm.expectRevert(WorkRegistryV6.InvalidStatus.selector);
        registry.revokeValidatorApproval(wid);
    }

    function test_RevokeNonApproverReverts() public {
        uint256 pid = _project();
        uint256 wid = _work(pid);

        vm.prank(validator);
        vm.expectRevert(WorkRegistryV6.NothingToRetry.selector);
        registry.revokeValidatorApproval(wid);
    }

    // ------------------------------------------------------------------
    // S-9: withdrawToken использует _pushExact (fee-on-transfer -> revert)
    // ------------------------------------------------------------------
    function test_WithdrawTokenRejectsFeeOnTransfer() public {
        FeeOnTransferOutToken ft = new FeeOnTransferOutToken();
        WorkRegistryV6 reg = new WorkRegistryV6(address(ft), address(this));
        ft.setRegistry(address(reg));

        address ownerP = address(0xAA001);
        address auth = address(0xBB001);

        ft.transfer(ownerP, 1000 ether);
        vm.prank(ownerP);
        ft.approve(address(reg), type(uint256).max);

        reg.queueRepGrant(validator, 100);
        reg.queueRepGrant(validator2, 100);
        vm.warp(block.timestamp + reg.REP_GRANT_DELAY() + 1);
        reg.executeRepGrant(validator);
        reg.executeRepGrant(validator2);

        vm.prank(ownerP);
        uint256 pid = reg.registerProject(100 ether, 0.001 ether, 200);
        vm.prank(ownerP);
        reg.addValidator(pid, validator);
        vm.prank(ownerP);
        reg.addValidator(pid, validator2);

        vm.deal(auth, 1 ether);
        vm.prank(auth);
        uint256 wid = reg.submitWork{value: 0.001 ether}(pid, "ipfs://x", 0);
        vm.prank(validator);
        reg.validateWork(wid, 0, 0, true);
        vm.prank(validator2);
        reg.validateWork(wid, 0, 0, true);
        vm.warp(reg.workDisputeWindowEnd(wid) + 1);
        reg.finalizeWork(wid);

        uint256 pend = reg.pendingTokenWithdrawals(auth);
        assertGt(pend, 0, "author credited");

        // _pushExact ловит недополучение и ревертит весь withdrawToken.
        vm.prank(auth);
        vm.expectRevert(
            abi.encodeWithSelector(WorkRegistryV6.TokenTransferShortfall.selector, pend - pend / 100, pend)
        );
        reg.withdrawToken();
        assertEq(reg.pendingTokenWithdrawals(auth), pend, "obligation intact after revert");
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
    // #5: реактивация требует эскроу
    // ------------------------------------------------------------------
    function test_ReactivationRequiresEscrow() public {
        uint256 pid = _project();

        vm.prank(projectOwner);
        registry.setProjectActive(pid, false);

        vm.prank(projectOwner);
        vm.expectRevert(WorkRegistryV6.InsufficientRewardEscrow.selector);
        registry.setProjectActive(pid, true);

        _topUp(pid, REWARD);
        vm.prank(projectOwner);
        registry.setProjectActive(pid, true);
        assertEq(_projectEscrow(pid), REWARD, "reactivated with escrow");
    }

    // ------------------------------------------------------------------
    // #5: деактивация не обгоняет окно спора по отклонённой работе
    // ------------------------------------------------------------------
    function test_DeactivationBlockedDuringRejectWindow() public {
        uint256 pid = _project();
        uint256 wid = _work(pid);

        vm.prank(validator);
        registry.validateWork(wid, 0, 0, false);

        vm.prank(projectOwner);
        vm.expectRevert(WorkRegistryV6.DisputeWindowOpen.selector);
        registry.setProjectActive(pid, false);

        vm.warp(registry.workDisputeWindowEnd(wid) + 1);
        vm.prank(projectOwner);
        registry.setProjectActive(pid, false);
        assertEq(_projectEscrow(pid), 0, "escrow refunded after window");
    }

    // ------------------------------------------------------------------
    // Деактивация блокируется отложенной наградой
    // ------------------------------------------------------------------
    function test_ProjectDeactivationBlockedByPendingReward() public {
        uint256 pid = _project();

        uint256 first = _work(pid);
        _approve(first);
        assertEq(_projectEscrow(pid), 0, "escrow spent by first work");

        uint256 second = _work(pid);
        vm.prank(validator);
        registry.validateWork(second, 0, 0, false);

        uint256 did = _open(second, pid, author);

        vm.prank(projectOwner);
        vm.expectRevert(WorkRegistryV6.OpenDisputeOutstanding.selector);
        registry.setProjectActive(pid, false);

        _assign(did);
        _voteAll(did, true);
        _resolve(did);

        assertEq(registry.pendingReward(second), REWARD, "reward deferred");
        assertEq(registry.pendingRewardByProject(pid), REWARD, "project pending tracked");

        vm.prank(projectOwner);
        vm.expectRevert(WorkRegistryV6.PendingRewardOutstanding.selector);
        registry.setProjectActive(pid, false);

        vm.prank(projectOwner);
        registry.setProjectActive(pid, true);

        uint256 extra = 10 ether;
        _topUp(pid, REWARD + extra);
        registry.claimReward(second);

        assertEq(registry.pendingReward(second), 0, "pending cleared");
        assertEq(registry.pendingRewardByProject(pid), 0, "project pending cleared");
        assertEq(_projectEscrow(pid), extra, "only surplus remains in escrow");

        // Валидатор был слэшнут за проигранный спор: восстанавливаем rep,
        // иначе validateWork ниже упрётся в RepTooLow.
        registry.queueRepGrant(validator, 100);
        vm.warp(block.timestamp + registry.REP_GRANT_DELAY() + 1);
        registry.executeRepGrant(validator);

        uint256 third = _work(pid);
        vm.prank(validator);
        registry.validateWork(third, 0, 0, false);

        // Окно спора по third ещё открыто — деактивация запрещена.
        vm.prank(projectOwner);
        vm.expectRevert(WorkRegistryV6.DisputeWindowOpen.selector);
        registry.setProjectActive(pid, false);

        vm.warp(registry.workDisputeWindowEnd(third) + 1);

        uint256 ownerBefore = registry.pendingTokenWithdrawals(projectOwner);
        vm.prank(projectOwner);
        registry.setProjectActive(pid, false);

        assertEq(_projectEscrow(pid), 0, "escrow cleared on deactivation");
        assertEq(registry.pendingTokenWithdrawals(projectOwner), ownerBefore + extra, "surplus credited");

        uint256 lateDeposit = registry.disputeDeposit(pid);
        vm.prank(author);
        vm.expectRevert(WorkRegistryV6.DisputeWindowClosed.selector);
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

        _approve(wid);

        vm.warp(block.timestamp + registry.DISPUTE_WINDOW() + 1);
        registry.finalizeWork(wid);

        uint256 fee = (REWARD * FEE_BPS) / 10_000;
        assertEq(registry.pendingTokenWithdrawals(author), REWARD - fee);

        vm.prank(author);
        registry.withdrawToken();
        assertEq(token.balanceOf(author), REWARD - fee);
        assertEq(registry.pendingTokenWithdrawals(author), 0);
    }

    // ==================================================================
    // #1: cancelPendingWork
    // ==================================================================
    function test_CancelPendingWorkAfterDeactivation() public {
        uint256 pid = _project();
        uint256 wid = _work(pid);

        vm.prank(projectOwner);
        registry.setProjectActive(pid, false);

        uint256 before = registry.pendingWithdrawals(author);
        vm.prank(author);
        registry.cancelPendingWork(wid);

        assertEq(registry.pendingWithdrawals(author), before + DEPOSIT, "deposit refunded");
        assertEq(uint256(_status(wid)), uint256(WorkRegistryV6.WorkStatusV6.CANCELLED), "cancelled");

        vm.prank(validator);
        vm.expectRevert(WorkRegistryV6.InvalidStatus.selector);
        registry.validateWork(wid, 0, 0, true);
    }

    function test_CancelPendingWorkAfterTimeout() public {
        uint256 pid = _project();
        uint256 wid = _work(pid);

        vm.prank(author);
        vm.expectRevert(WorkRegistryV6.DisputeWindowOpen.selector);
        registry.cancelPendingWork(wid);

        vm.warp(block.timestamp + registry.PENDING_WORK_TIMEOUT() + 1);
        vm.prank(author);
        registry.cancelPendingWork(wid);
        assertEq(uint256(_status(wid)), uint256(WorkRegistryV6.WorkStatusV6.CANCELLED), "cancelled");
    }

    function test_CancelPendingWorkOnlyAuthor() public {
        uint256 pid = _project();
        uint256 wid = _work(pid);

        vm.prank(projectOwner);
        registry.setProjectActive(pid, false);

        vm.prank(validator);
        vm.expectRevert(WorkRegistryV6.NotAuthorOrOwner.selector);
        registry.cancelPendingWork(wid);
    }

    // ==================================================================
    // #4: защита жюри от post-seed grind
    // ==================================================================
    function test_AddValidatorBlockedDuringOpenDispute() public {
        uint256 pid = _project();
        uint256 wid = _work(pid);

        vm.prank(validator);
        registry.validateWork(wid, 0, 0, false);
        _open(wid, pid, author);

        vm.prank(projectOwner);
        vm.expectRevert(WorkRegistryV6.OpenDisputeOutstanding.selector);
        registry.addValidator(pid, address(0xABCD));

        vm.prank(projectOwner);
        vm.expectRevert(WorkRegistryV6.OpenDisputeOutstanding.selector);
        registry.removeValidator(pid, validator);
    }

    function test_NewJurorExcludedFromExistingDispute() public {
        uint256 pid = _project();
        uint256 wid = _work(pid);

        // Оставляем ровно 3 «старых» арбитра.
        vm.prank(j4);
        registry.leaveJuror();

        vm.prank(validator);
        registry.validateWork(wid, 0, 0, false);
        uint256 did = _open(wid, pid, author);

        // Новый арбитр вступает уже после openDispute.
        address newJ = address(0x5555);
        registry.queueRepGrant(newJ, 50);
        vm.warp(block.timestamp + registry.REP_GRANT_DELAY() + 1);
        registry.executeRepGrant(newJ);
        vm.deal(newJ, 1 ether);
        vm.prank(newJ);
        registry.becomeJuror{value: 0.5 ether}();

        _assign(did);

        address[] memory jury = registry.getJury(did);
        for (uint256 i = 0; i < 3; i++) {
            assertTrue(jury[i] == j1 || jury[i] == j2 || jury[i] == j3, "only pre-existing jurors");
        }
    }

    // ==================================================================
    // #6: актуальная rep валидатора и фильтр жюри
    // ==================================================================
    function test_ValidateWorkRequiresLiveRep() public {
        uint256 pid = _project();
        uint256 wid = _work(pid);

        _approve(wid);

        uint256 did = _open(wid, pid, projectOwner);
        _assign(did);
        _voteAll(did, false);
        _resolve(did);

        assertEq(registry.rep(validator), 50, "validator slashed below VALIDATOR_REP");

        uint256 second = _work(pid);
        vm.prank(validator);
        vm.expectRevert(WorkRegistryV6.RepTooLow.selector);
        registry.validateWork(second, 0, 0, true);
    }

    function test_AssignJurySkipsLowRep() public {
        uint256 pid = _project();

        // Второй валидатор, чтобы отклонить работу после слэша первого.
        address validator2 = address(0xCA402);
        registry.queueRepGrant(validator2, 100);
        vm.warp(block.timestamp + registry.REP_GRANT_DELAY() + 1);
        registry.executeRepGrant(validator2);
        vm.prank(projectOwner);
        registry.addValidator(pid, validator2);

        // j1 — автор одобренной работы, проигрывает спор => rep 50 -> 25.
        vm.prank(j1);
        uint256 wid1 = registry.submitWork{value: DEPOSIT}(pid, "j1", 0);
        _approve(wid1);

        uint256 did1 = _open(wid1, pid, projectOwner);
        _assign(did1);
        _voteAll(did1, false);
        _resolve(did1);
        assertEq(registry.rep(j1), 25, "j1 rep slashed below MIN_JURY_REP");

        vm.prank(j4);
        registry.leaveJuror();

        uint256 wid2 = _work(pid);
        vm.prank(validator2);
        registry.validateWork(wid2, 0, 0, false);

        uint256 did2 = _open(wid2, pid, author);
        uint256 seedBlock = registry.disputeSeedBlock(did2);
        vm.roll(seedBlock + 1);
        vm.setBlockhash(seedBlock, keccak256("seed2"));
        vm.expectRevert(WorkRegistryV6.NotEnoughJurors.selector);
        registry.assignJury(did2);
    }

    // ==================================================================
    // #8: нет кворума — возврат инициатору и продление окна
    // ==================================================================
    function test_NoQuorumRefundsInitiatorAndExtendsWindow() public {
        uint256 pid = _project();
        uint256 wid = _work(pid);

        vm.prank(validator);
        registry.validateWork(wid, 0, 0, false);

        uint256 dep = registry.disputeDeposit(pid);
        uint256 before = registry.pendingWithdrawals(author);
        uint256 did = _open(wid, pid, author);
        uint256 oldEnd = registry.workDisputeWindowEnd(wid);

        _assign(did);
        address[] memory jury = registry.getJury(did);
        bytes32 salt = keccak256("salt");
        for (uint256 i = 0; i < 3; i++) {
            vm.prank(jury[i]);
            registry.commitVote(did, _hash(true, salt, did, jury[i]));
        }
        vm.warp(block.timestamp + registry.COMMIT_WINDOW() + 1);
        // Раскрывается только один арбитр => totalVotes = 1.
        vm.prank(jury[0]);
        registry.revealVote(did, true, salt);
        vm.warp(block.timestamp + registry.REVEAL_WINDOW() + 1);

        _resolve(did);

        uint256 jurorPool = (dep * 1000) / 10_000;
        uint256 per = jurorPool / 3;
        uint256 unallocated = jurorPool - per;
        uint256 stake = registry.JUROR_STAKE();
        // S-3: при 1 reveal инициатор получает unallocated; winner-share и
        // протокольный cut сжигаются, стейк неявившихся — тоже.
        assertEq(
            registry.pendingWithdrawals(author),
            before + unallocated,
            "unallocated only"
        );
        assertEq(registry.burnedEth(), dep / 2 + 2 * stake, "slashes burned");
        assertEq(uint256(_status(wid)), uint256(WorkRegistryV6.WorkStatusV6.REJECTED), "status restored");
        assertFalse(registry.disputeResolved(wid), "can be disputed again");
        assertGt(registry.workDisputeWindowEnd(wid), oldEnd, "window extended");
        assertEq(registry.openDisputesByProject(pid), 0, "counter closed");
    }

    function test_CancelDisputeExtendsWindow() public {
        uint256 pid = _project();
        uint256 wid = _work(pid);

        vm.prank(validator);
        registry.validateWork(wid, 0, 0, false);

        uint256 did = _open(wid, pid, author);
        uint256 oldEnd = registry.workDisputeWindowEnd(wid);

        vm.warp(block.timestamp + 1 hours);
        uint256 seedBlock = registry.disputeSeedBlock(did);
        vm.roll(seedBlock + registry.SEED_WINDOW() + 1);
        registry.cancelDispute(did);

        assertEq(registry.workDisputeWindowEnd(wid), block.timestamp + registry.DISPUTE_WINDOW(), "extended");
        assertGt(registry.workDisputeWindowEnd(wid), oldEnd, "later than before");
    }

    // ==================================================================
    // V6.2 / F-6: досрочная отмена при недоборе жюри
    // ==================================================================
    function test_CancelDisputeEarlyWhenEligibleLow() public {
        uint256 pid = _project();
        uint256 wid = _work(pid);

        vm.prank(validator);
        registry.validateWork(wid, 0, 0, false);

        // Оставляем только 2 арбитров: кворум 3 из N собрать нельзя.
        // Выходим ДО открытия спора (F-13 блокирует выход в окне seed).
        vm.prank(j1);
        registry.leaveJuror();
        vm.prank(j2);
        registry.leaveJuror();

        uint256 did = _open(wid, pid, author);

        uint256 seedBlock = registry.disputeSeedBlock(did);
        vm.roll(seedBlock + 1);
        vm.setBlockhash(seedBlock, keccak256("seed-low"));

        vm.expectRevert(WorkRegistryV6.NotEnoughJurors.selector);
        registry.assignJury(did);

        uint256 before = registry.pendingWithdrawals(author);
        uint256 dep = registry.disputeDeposit(pid);
        // Ждём не SEED_WINDOW, а только зрелость seed-блока.
        registry.cancelDispute(did);

        assertEq(registry.pendingWithdrawals(author), before + dep, "deposit refunded");
        assertEq(uint256(_status(wid)), uint256(WorkRegistryV6.WorkStatusV6.REJECTED), "status restored");
        assertEq(registry.openDisputesByProject(pid), 0, "counter closed");
    }

    // ==================================================================
    // V6.2 / F-7: терминальное решение сбрасывает reject-window
    // ==================================================================
    function test_RejectWindowEndResetAfterTerminalResolve() public {
        uint256 pid = _project();
        uint256 wid = _work(pid);

        vm.prank(validator);
        registry.validateWork(wid, 0, 0, false);

        assertGt(registry.projectLastRejectWindowEnd(pid), 0, "reject window set");

        uint256 did = _open(wid, pid, author);
        _assign(did);
        _voteAll(did, true);
        _resolve(did);

        assertTrue(registry.disputeResolved(wid), "terminal decision");
        assertEq(registry.projectLastRejectWindowEnd(pid), 0, "reject window reset");
    }

    // ==================================================================
    // V6.2 / F-8: окно продлевается только один раз
    // ==================================================================
    function test_WindowExtendedOnlyOnce() public {
        uint256 pid = _project();
        uint256 wid = _work(pid);

        vm.prank(validator);
        registry.validateWork(wid, 0, 0, false);

        uint256 did1 = _open(wid, pid, author);
        uint256 seed1 = registry.disputeSeedBlock(did1);
        vm.roll(seed1 + registry.SEED_WINDOW() + 1);
        registry.cancelDispute(did1);

        uint256 endAfterFirst = registry.workDisputeWindowEnd(wid);
        assertEq(endAfterFirst, block.timestamp + registry.DISPUTE_WINDOW(), "first cancel extends");

        // Переоткрываем в продлённом окне и отменяем снова.
        uint256 did2 = _open(wid, pid, author);
        vm.warp(block.timestamp + 1 hours);

        uint256 seed2 = registry.disputeSeedBlock(did2);
        vm.roll(seed2 + registry.SEED_WINDOW() + 1);

        uint256 before = registry.pendingWithdrawals(author);
        uint256 dep = registry.disputeDeposit(pid);
        registry.cancelDispute(did2);

        assertEq(registry.workDisputeWindowEnd(wid), endAfterFirst, "second cancel does not extend");
        assertEq(registry.pendingWithdrawals(author), before + dep, "deposit still refunded");
    }

    // ==================================================================
    // V6.1 / F-1: при полном нераскрытии инициатор теряет winnerHalf
    // ==================================================================
    function test_ZeroRevealInitiatorLosesHalf() public {
        uint256 pid = _project();
        uint256 wid = _work(pid);

        vm.prank(validator);
        registry.validateWork(wid, 0, 0, false);

        uint256 dep = registry.disputeDeposit(pid);
        uint256 before = registry.pendingWithdrawals(author);
        uint256 ownerBefore = registry.pendingWithdrawals(address(this));

        uint256 did = _open(wid, pid, author);
        _assign(did);

        address[] memory jury = registry.getJury(did);
        bytes32 salt = keccak256("salt");
        for (uint256 i = 0; i < 3; i++) {
            vm.prank(jury[i]);
            registry.commitVote(did, _hash(true, salt, did, jury[i]));
        }
        vm.warp(block.timestamp + registry.COMMIT_WINDOW() + 1);
        // Никто не раскрывает => totalVotes = 0.
        vm.warp(block.timestamp + registry.REVEAL_WINDOW() + 1);

        _resolve(did);

        uint256 jurorPool = (dep * 1000) / 10_000;
        uint256 stake = registry.JUROR_STAKE();
        // S-3: возвращается только нераспределённый jurorPool; winner-share,
        // протокольный cut и стейки неявившихся сжигаются.
        assertEq(
            registry.pendingWithdrawals(author),
            before + jurorPool,
            "unallocated only"
        );
        // F-16/F-1: потерянный winnerHalf учитывается как сожжённый; protocolCut
        // (40%) уходит казне (owner реестра).
        assertEq(registry.burnedEth(), dep / 2 + 3 * stake, "slashes burned");
        assertEq(
            registry.pendingWithdrawals(address(this)),
            ownerBefore + (dep - dep / 2 - jurorPool),
            "treasury got protocolCut"
        );
        assertFalse(registry.disputeResolved(wid), "can be disputed again");
        assertEq(uint256(_status(wid)), uint256(WorkRegistryV6.WorkStatusV6.REJECTED), "status restored");
    }

    // ==================================================================
    // V6.3 / F-9: слэш неявившихся при недоборе ограничен winnerHalf
    // ==================================================================
    function test_NoQuorumRefundsUnallocatedPoolOnly() public {
        // Недобор: инициатору — только нераспределённый jurorPool, остальное
        // (winner-share, протокольный cut, стейки) сжигается.
        uint256 pid = _project(1 ether);
        uint256 wid = _work(pid);

        vm.prank(validator);
        registry.validateWork(wid, 0, 0, false);

        uint256 dep = registry.disputeDeposit(pid);
        uint256 jurorPool = (dep * 1000) / 10_000;
        uint256 stake = registry.JUROR_STAKE();
        uint256 before = registry.pendingWithdrawals(author);

        uint256 did = _open(wid, pid, author);
        _assign(did);

        address[] memory jury = registry.getJury(did);
        bytes32 salt = keccak256("salt");
        for (uint256 i = 0; i < 3; i++) {
            vm.prank(jury[i]);
            registry.commitVote(did, _hash(true, salt, did, jury[i]));
        }
        vm.warp(block.timestamp + registry.COMMIT_WINDOW() + 1);
        // Никто не раскрывает => totalVotes = 0.
        vm.warp(block.timestamp + registry.REVEAL_WINDOW() + 1);

        _resolve(did);

        assertEq(
            registry.pendingWithdrawals(author),
            before + jurorPool,
            "unallocated pool only"
        );
        assertEq(registry.burnedEth(), dep / 2 + 3 * stake, "slashes burned");
        assertEq(registry.totalLockedStakes(), 0, "stakes unlocked");
    }

    // ==================================================================
    // V6.3 / F-9: при ничьей 1-1 стейк неявившегося сжигается
    // ==================================================================
    function test_TieBurnsNonRevealerStake() public {
        uint256 pid = _project();
        uint256 wid = _work(pid);

        vm.prank(validator);
        registry.validateWork(wid, 0, 0, false);

        uint256 dep = registry.disputeDeposit(pid);
        uint256 before = registry.pendingWithdrawals(author);

        uint256 did = _open(wid, pid, author);
        _assign(did);

        address[] memory jury = registry.getJury(did);
        bytes32 salt = keccak256("salt");
        vm.prank(jury[0]);
        registry.commitVote(did, _hash(true, salt, did, jury[0]));
        vm.prank(jury[1]);
        registry.commitVote(did, _hash(false, salt, did, jury[1]));
        vm.prank(jury[2]);
        registry.commitVote(did, _hash(true, salt, did, jury[2]));

        vm.warp(block.timestamp + registry.COMMIT_WINDOW() + 1);
        vm.prank(jury[0]);
        registry.revealVote(did, true, salt);
        vm.prank(jury[1]);
        registry.revealVote(did, false, salt);
        vm.warp(block.timestamp + registry.REVEAL_WINDOW() + 1);

        _resolve(did);

        uint256 jurorPool = dep / 10;
        uint256 per = jurorPool / 3;
        uint256 unallocated = jurorPool - 2 * per;
        uint256 house = dep - dep / 2 - jurorPool;
        // S-3: слэш неявившегося + нераспределённый остаток + cut сжигаются.
        assertEq(
            registry.burnedEth(),
            registry.JUROR_STAKE() + unallocated,
            "non-revealer stake + unallocated burned"
        );
        assertEq(registry.pendingWithdrawals(author), before + dep / 2, "tie returns winnerHalf only");
        assertEq(registry.totalLockedStakes(), 0, "stakes unlocked");
    }

    // ==================================================================
    // V6.1 / F-2: слэш стейка идёт победившей стороне, не owner
    // ==================================================================
    function test_SlashGoesToWinnerNotOwner() public {
        uint256 pid = _project();
        uint256 wid = _work(pid);

        vm.prank(validator);
        registry.validateWork(wid, 0, 0, false);

        uint256 dep = registry.disputeDeposit(pid);
        uint256 before = registry.pendingWithdrawals(author);
        uint256 ownerBefore = registry.pendingWithdrawals(address(this));

        uint256 did = _open(wid, pid, author);
        _assign(did);

        address[] memory jury = registry.getJury(did);
        bytes32 salt = keccak256("salt");
        for (uint256 i = 0; i < 3; i++) {
            vm.prank(jury[i]);
            registry.commitVote(did, _hash(true, salt, did, jury[i]));
        }
        vm.warp(block.timestamp + registry.COMMIT_WINDOW() + 1);
        // 2-0 в пользу автора; jury[2] не раскрывается => слэш 0.05 ETH.
        vm.prank(jury[0]);
        registry.revealVote(did, true, salt);
        vm.prank(jury[1]);
        registry.revealVote(did, true, salt);
        vm.warp(block.timestamp + registry.REVEAL_WINDOW() + 1);

        _resolve(did);

        uint256 stake = registry.JUROR_STAKE();
        assertEq(
            registry.pendingWithdrawals(author),
            before + dep / 2 + dep / 5 + stake,
            "winner got winnerHalf + 20% cut + slashed stake"
        );
        // Казна (owner реестра) получает вторые 20% protocolCut.
        assertEq(registry.pendingWithdrawals(address(this)), ownerBefore + dep / 5, "treasury cut");
        assertEq(registry.lockedStakes(jury[2]), 0, "slashed juror unlocked");
    }

    // ==================================================================
    // V6.1 / F-3: deferred obligations учтены в solvency
    // ==================================================================
    function test_DeferredObligationsInSolvency() public {
        uint256 pid = _project();

        uint256 first = _work(pid);
        _approve(first);
        assertEq(_projectEscrow(pid), 0, "escrow spent");

        uint256 wid = _work(pid);
        vm.prank(validator);
        registry.validateWork(wid, 0, 0, false);

        uint256 did = _open(wid, pid, author);
        _assign(did);
        _voteAll(did, true);
        _resolve(did);

        assertEq(registry.pendingReward(wid), REWARD, "reward deferred");
        assertEq(registry.deferredObligations(), REWARD, "deferred tracked");
        assertEq(
            token.balanceOf(address(registry)) + registry.deferredObligations(),
            registry.totalTokenObligations(),
            "solvency with deferred"
        );

        _topUp(pid, REWARD);
        registry.claimReward(wid);

        assertEq(registry.deferredObligations(), 0, "deferred cleared");
        assertEq(
            token.balanceOf(address(registry)),
            registry.totalTokenObligations(),
            "solvency after claim"
        );
    }

    // ==================================================================
    // V6.1 / F-4: в validator-wins escrow всегда идёт в rewardEscrow
    // ==================================================================
    function test_NoDeadBranchInResolve() public {
        uint256 pid = _project();
        uint256 wid = _work(pid);

        _approve(wid);
        assertEq(_escrow(wid), REWARD, "escrow reserved");

        uint256 did = _open(wid, pid, projectOwner);
        _assign(did);
        _voteAll(did, false);
        _resolve(did);

        assertEq(_projectEscrow(pid), REWARD, "escrow returned to rewardEscrow");
        assertEq(registry.pendingTokenWithdrawals(projectOwner), 0, "no pending token to owner");
        assertEq(uint256(_status(wid)), uint256(WorkRegistryV6.WorkStatusV6.REJECTED), "rejected");
        assertEq(
            token.balanceOf(address(registry)),
            registry.totalTokenObligations(),
            "obligations exact"
        );
    }

    // ==================================================================
    // V6.5 / F-12: при totalVotes == 1 rebate ограничен winnerHalf
    // ==================================================================
    function test_TotalVotesOneRefundsUnallocatedOnly() public {
        // Малая награда; при 1 reveal недобор: инициатору — только unallocated.
        uint256 pid = _project(1 ether);
        uint256 wid = _work(pid);

        vm.prank(validator);
        registry.validateWork(wid, 0, 0, false);

        uint256 dep = registry.disputeDeposit(pid);
        uint256 jurorPool = (dep * 1000) / 10_000;
        uint256 per = jurorPool / 3;
        uint256 unallocated = jurorPool - per;
        uint256 stake = registry.JUROR_STAKE();
        uint256 before = registry.pendingWithdrawals(author);

        uint256 did = _open(wid, pid, author);
        _assign(did);

        address[] memory jury = registry.getJury(did);
        bytes32 salt = keccak256("salt");
        for (uint256 i = 0; i < 3; i++) {
            vm.prank(jury[i]);
            registry.commitVote(did, _hash(true, salt, did, jury[i]));
        }
        vm.warp(block.timestamp + registry.COMMIT_WINDOW() + 1);
        // Ровно один reveal => totalVotes == 1.
        vm.prank(jury[0]);
        registry.revealVote(did, true, salt);
        vm.warp(block.timestamp + registry.REVEAL_WINDOW() + 1);

        _resolve(did);

        // S-3: инициатору — только unallocated; остальное сжигается.
        assertEq(
            registry.pendingWithdrawals(author),
            before + unallocated,
            "unallocated only"
        );
        assertLt(registry.pendingWithdrawals(author), before + dep, "no profit over deposit");
        assertEq(registry.burnedEth(), dep / 2 + 2 * stake, "slashes burned");
        assertEq(uint256(_status(wid)), uint256(WorkRegistryV6.WorkStatusV6.REJECTED), "status restored");
        assertFalse(registry.disputeResolved(wid), "can be disputed again");
    }

    // ==================================================================
    // V6.5 / F-13 → V6.7 / A-2: выход арбитра заблокирован на весь SEED_WINDOW
    // ==================================================================
    function test_LeaveJurorBlockedDuringSeedWindow() public {
        uint256 pid = _project();
        uint256 wid = _work(pid);

        vm.prank(validator);
        registry.validateWork(wid, 0, 0, false);

        uint256 did = _open(wid, pid, author);
        uint256 seedBlock = registry.disputeSeedBlock(did);

        assertEq(registry.openDisputeCount(), 1, "one open dispute");
        assertEq(registry.lastSeedBlock(), seedBlock, "last seed tracked");
        assertEq(registry.lockedStakes(j1), 0, "juror not selected yet");

        vm.prank(j1);
        vm.expectRevert(WorkRegistryV6.DisputeWindowOpen.selector);
        registry.leaveJuror();

        // A-2: старое короткое окно SEED_DELAY + 1 истекло, но assignJury
        // ещё доступен весь SEED_WINDOW — выход по-прежнему запрещён.
        vm.roll(seedBlock + registry.SEED_DELAY() + 2);
        vm.prank(j1);
        vm.expectRevert(WorkRegistryV6.DisputeWindowOpen.selector);
        registry.leaveJuror();

        // Только после полного SEED_WINDOW выход снова разрешён.
        vm.roll(seedBlock + registry.SEED_WINDOW() + 1);
        vm.prank(j1);
        registry.leaveJuror();
        assertFalse(registry.isJuror(j1), "juror left after full seed window");
    }

    // ==================================================================
    // V6.5 / F-14: на APPROVED_PENDING unallocated идёт владельцу
    // ==================================================================
    function test_OwnerWinsUnallocated() public {
        uint256 pid = _project();
        uint256 wid = _work(pid);

        _approve(wid);

        uint256 dep = registry.disputeDeposit(pid);
        uint256 winnerHalf = dep / 2;
        uint256 jurorPool = dep / 10;
        uint256 unallocated = jurorPool - 3 * (jurorPool / 3);
        uint256 ownerBefore = registry.pendingWithdrawals(projectOwner);

        uint256 did = _open(wid, pid, projectOwner);
        _assign(did);
        _voteAll(did, false);
        _resolve(did);

        // F-14: экономический победитель — владелец проекта (инициатор),
        // а не одобривший валидатор.
        assertEq(
            registry.pendingWithdrawals(projectOwner),
            ownerBefore + winnerHalf + dep / 5 + unallocated,
            "owner got winnerHalf + 20% cut + unallocated"
        );
        assertEq(registry.pendingWithdrawals(validator), 0, "validator got no ETH");
        assertEq(uint256(_status(wid)), uint256(WorkRegistryV6.WorkStatusV6.REJECTED), "rejected");
        assertEq(_projectEscrow(pid), REWARD, "escrow returned to project");
    }

    // ==================================================================
    // V6.6 / F-18 (R5-4): на REJECTED при победе валидатора winnerHalf
    // идёт валидатору (winner), симметрично F-14 — не владельцу проекта.
    // ==================================================================
    function test_RejectedValidatorWinsGetsWinnerHalf() public {
        // reward + 400 => jurorPool нечётный, unallocated = 1 wei (нетривиально).
        uint256 pid = _project(REWARD + 400);
        uint256 wid = _work(pid);

        // Валидатор отклоняет работу => priorStatus == REJECTED.
        vm.prank(validator);
        registry.validateWork(wid, 0, 0, false);
        assertEq(uint256(_status(wid)), uint256(WorkRegistryV6.WorkStatusV6.REJECTED), "rejected");

        uint256 dep = registry.disputeDeposit(pid);
        uint256 winnerHalf = dep / 2;
        uint256 jurorPool = dep / 10;
        uint256 stake = registry.JUROR_STAKE();
        uint256 validatorBefore = registry.pendingWithdrawals(validator);
        uint256 ownerBefore = registry.pendingWithdrawals(projectOwner);

        uint256 did = _open(wid, pid, author);
        _assign(did);

        address[] memory jury = registry.getJury(did);
        bytes32 salt = keccak256("salt");
        for (uint256 i = 0; i < 3; i++) {
            vm.prank(jury[i]);
            registry.commitVote(did, _hash(false, salt, did, jury[i]));
        }
        vm.warp(block.timestamp + registry.COMMIT_WINDOW() + 1);
        // 2-0 в пользу валидатора; jury[2] не раскрывается => слэш stake.
        vm.prank(jury[0]);
        registry.revealVote(did, false, salt);
        vm.prank(jury[1]);
        registry.revealVote(did, false, salt);
        vm.warp(block.timestamp + registry.REVEAL_WINDOW() + 1);

        _resolve(did);

        uint256 per = jurorPool / 2;
        uint256 unallocated = jurorPool - 2 * per;

        // F-18: winnerHalf + unallocated + слэш неявившегося — все валидатору.
        assertEq(
            registry.pendingWithdrawals(validator),
            validatorBefore + winnerHalf + dep / 5 + unallocated + stake,
            "validator got winnerHalf + 20% cut + unallocated + slashed stake"
        );
        assertEq(registry.pendingWithdrawals(projectOwner), ownerBefore, "owner got no ETH");
        assertEq(uint256(_status(wid)), uint256(WorkRegistryV6.WorkStatusV6.REJECTED), "rejected");
        assertEq(registry.totalLockedStakes(), 0, "stakes unlocked");
    }

    // ==================================================================
    // V6.7 / A-4: нулевой депозит за работу запрещён (REP-фарм)
    // ==================================================================
    function test_RegisterProjectRejectsZeroDeposit() public {
        uint256 minDep = registry.MIN_DEPOSIT();

        vm.prank(projectOwner);
        vm.expectRevert(WorkRegistryV6.WrongDeposit.selector);
        registry.registerProject(REWARD, 0, FEE_BPS);

        vm.prank(projectOwner);
        vm.expectRevert(WorkRegistryV6.WrongDeposit.selector);
        registry.registerProject(REWARD, minDep - 1, FEE_BPS);

        vm.prank(projectOwner);
        uint256 pid = registry.registerProject(REWARD, minDep, FEE_BPS);
        assertEq(_projectEscrow(pid), REWARD, "min deposit accepted");
    }

    // ==================================================================
    // V6.5 / F-15: минимальная награда проекта
    // ==================================================================
    function test_MinRewardEnforced() public {
        uint256 minReward = registry.MIN_REWARD();

        vm.prank(projectOwner);
        vm.expectRevert(WorkRegistryV6.RewardTooLow.selector);
        registry.registerProject(minReward - 1, DEPOSIT, FEE_BPS);

        vm.prank(projectOwner);
        uint256 pid = registry.registerProject(minReward, DEPOSIT, FEE_BPS);
        assertEq(_projectEscrow(pid), minReward, "min reward accepted");
    }

    // ==================================================================
    // V6.5 / F-16: учёт burnedEth при ничьей и полном нераскрытии
    // ==================================================================
    function test_BurnedEthAccounting() public {
        uint256 stake = registry.JUROR_STAKE();

        // --- Ничья 1-1: burned = слэш неявившегося + unallocated ---
        {
            uint256 pid = _project();
            uint256 wid = _work(pid);
            vm.prank(validator);
            registry.validateWork(wid, 0, 0, false);

            uint256 dep = registry.disputeDeposit(pid);
            uint256 jurorPool = dep / 10;
            uint256 per = jurorPool / 3;
            uint256 unallocated = jurorPool - 2 * per;
            uint256 house = dep - dep / 2 - jurorPool;

            uint256 did = _open(wid, pid, author);
            _assign(did);
            address[] memory jury = registry.getJury(did);
            bytes32 salt = keccak256("salt");
            vm.prank(jury[0]);
            registry.commitVote(did, _hash(true, salt, did, jury[0]));
            vm.prank(jury[1]);
            registry.commitVote(did, _hash(false, salt, did, jury[1]));
            vm.prank(jury[2]);
            registry.commitVote(did, _hash(true, salt, did, jury[2]));
            vm.warp(block.timestamp + registry.COMMIT_WINDOW() + 1);
            vm.prank(jury[0]);
            registry.revealVote(did, true, salt);
            vm.prank(jury[1]);
            registry.revealVote(did, false, salt);
            vm.warp(block.timestamp + registry.REVEAL_WINDOW() + 1);

            _resolve(did);

            assertEq(registry.burnedEth(), stake + unallocated, "tie burn accounting");
        }

        uint256 burnedAfterTie = registry.burnedEth();

        // --- totalVotes == 0: burned += (winnerHalf + cut) + 3 stake ---
        {
            uint256 pid = _project();
            uint256 wid = _work(pid);
            vm.prank(validator);
            registry.validateWork(wid, 0, 0, false);

            uint256 dep = registry.disputeDeposit(pid);
            uint256 jurorPool = (dep * 1000) / 10_000;

            uint256 did = _open(wid, pid, author);
            _assign(did);
            address[] memory jury = registry.getJury(did);
            bytes32 salt = keccak256("salt");
            for (uint256 i = 0; i < 3; i++) {
                vm.prank(jury[i]);
                registry.commitVote(did, _hash(true, salt, did, jury[i]));
            }
            vm.warp(block.timestamp + registry.COMMIT_WINDOW() + 1);
            vm.warp(block.timestamp + registry.REVEAL_WINDOW() + 1);

            _resolve(did);

            assertEq(
                registry.burnedEth(),
                burnedAfterTie + dep / 2 + 3 * stake,
                "zero-reveal burn accounting"
            );
        }
    }

    // ==================================================================
    // V6.5 / F-17: receive() удалён — прямые ETH-переводы ревертят
    // ==================================================================
    function test_ReceiveRemoved() public {
        vm.deal(address(this), 1 ether);
        uint256 balBefore = address(registry).balance;
        (bool ok,) = address(registry).call{value: 1 ether}("");
        assertFalse(ok, "direct ETH transfer must revert");
        assertEq(address(registry).balance, balBefore, "no stray ETH accepted");
    }

    // ==================================================================
    // V6.11: геттеры commits/revealed
    // ==================================================================
    function test_CommitsGetter() public {
        uint256 pid = _project();
        uint256 wid = _work(pid);
        vm.prank(validator);
        registry.validateWork(wid, 0, 0, false); // REJECTED
        uint256 did = _open(wid, pid, author);
        _assign(did);
        address[] memory jury = registry.getJury(did);

        bytes32 salt = keccak256("salt");
        bytes32 h = _hash(true, salt, did, jury[0]);
        assertEq(registry.commits(did, jury[0]), bytes32(0), "no commit yet");
        vm.prank(jury[0]);
        registry.commitVote(did, h);
        assertEq(registry.commits(did, jury[0]), h, "commits getter");
        assertEq(registry.commits(did, jury[1]), bytes32(0), "other juror still empty");
    }

    function test_RevealedGetter() public {
        uint256 pid = _project();
        uint256 wid = _work(pid);
        vm.prank(validator);
        registry.validateWork(wid, 0, 0, false);
        uint256 did = _open(wid, pid, author);
        _assign(did);
        address[] memory jury = registry.getJury(did);

        bytes32 salt = keccak256("salt");
        for (uint256 i = 0; i < 3; i++) {
            vm.prank(jury[i]);
            registry.commitVote(did, _hash(true, salt, did, jury[i]));
        }
        assertFalse(registry.revealed(did, jury[0]), "not revealed yet");
        vm.warp(block.timestamp + registry.COMMIT_WINDOW() + 1);
        vm.prank(jury[0]);
        registry.revealVote(did, true, salt);
        assertTrue(registry.revealed(did, jury[0]), "revealed getter");
        assertFalse(registry.revealed(did, jury[1]), "other juror not revealed");
    }

    // ==================================================================
    // V6.11: Pausable — блокирует «входящие», не блокирует выход
    // ==================================================================
    function test_Pause_BlocksIncoming() public {
        uint256 pid = _project();
        uint256 widRej = _work(pid);
        vm.prank(validator);
        registry.validateWork(widRej, 0, 0, false);
        uint256 widRej2 = _work(pid);
        vm.prank(validator);
        registry.validateWork(widRej2, 0, 0, false);
        uint256 widPend = _work(pid); // остаётся PENDING

        uint256 did = _open(widRej, pid, author);
        _assign(did);
        address[] memory jury = registry.getJury(did);

        registry.pause();
        assertTrue(registry.paused(), "paused");

        vm.prank(projectOwner);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        registry.registerProject(REWARD, DEPOSIT, FEE_BPS);

        vm.prank(author);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        registry.submitWork{value: DEPOSIT}(pid, "x", 0);

        vm.prank(validator);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        registry.validateWork(widPend, 0, 0, false);

        uint256 depRej = registry.disputeDeposit(pid);
        vm.prank(author);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        registry.openDispute{value: depRej}(widRej2, "r");

        vm.prank(projectOwner);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        registry.topUpRewardEscrow(pid, 1 ether);

        vm.expectRevert(Pausable.EnforcedPause.selector);
        registry.queueRepGrant(author, 10);

        vm.expectRevert(Pausable.EnforcedPause.selector);
        registry.executeRepGrant(author);

        vm.prank(jury[0]);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        registry.commitVote(did, _hash(true, keccak256("s"), did, jury[0]));

        vm.prank(jury[0]);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        registry.revealVote(did, true, keccak256("s"));

        vm.expectRevert(Pausable.EnforcedPause.selector);
        registry.assignJury(did);

        vm.expectRevert(Pausable.EnforcedPause.selector);
        registry.appeal(did);

        vm.deal(validator, 1 ether);
        vm.prank(validator);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        registry.becomeJuror{value: 0.5 ether}();

        vm.prank(j1);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        registry.leaveJuror();

        registry.unpause();
        assertFalse(registry.paused(), "unpaused");
        // после unpause обычный поток снова работает
        vm.prank(validator);
        registry.validateWork(widPend, 0, 0, false);
        assertEq(uint256(_status(widPend)), uint256(WorkRegistryV6.WorkStatusV6.REJECTED), "works after unpause");
    }

    function test_Pause_AllowsExit() public {
        uint256 pid = _project();
        uint256 wid = _work(pid);
        vm.prank(validator);
        registry.validateWork(wid, 0, 0, false);
        uint256 did = _open(wid, pid, author);
        _assign(did);
        address[] memory jury = registry.getJury(did);
        bytes32 salt = keccak256("salt");
        for (uint256 i = 0; i < 3; i++) {
            vm.prank(jury[i]);
            registry.commitVote(did, _hash(true, salt, did, jury[i]));
        }
        vm.warp(block.timestamp + registry.COMMIT_WINDOW() + 1);
        for (uint256 i = 0; i < 3; i++) {
            vm.prank(jury[i]);
            registry.revealVote(did, true, salt);
        }
        vm.warp(block.timestamp + registry.REVEAL_WINDOW() + 1);

        // второй спор — чтобы проверить cancelDispute при паузе
        uint256 wid2 = _work(pid);
        vm.prank(validator);
        registry.validateWork(wid2, 0, 0, false);
        uint256 did2 = _open(wid2, pid, author);

        registry.pause();

        // resolve + finalize разрешены при паузе
        registry.resolveDispute(did);
        vm.warp(registry.disputeAppealDeadline(did) + 1);
        registry.finalizeDispute(did);
        assertTrue(registry.disputeResolved(wid), "finalized while paused");

        // cancelDispute разрешён при паузе (permissionless, по истечении seed)
        uint256 sb = registry.disputeSeedBlock(did2);
        vm.roll(sb + registry.SEED_WINDOW() + 1);
        uint256 before = registry.pendingWithdrawals(author);
        registry.cancelDispute(did2);
        assertEq(uint256(_status(wid2)), uint256(WorkRegistryV6.WorkStatusV6.REJECTED), "cancelled while paused");
        assertGt(registry.pendingWithdrawals(author), before, "refund credited while paused");

        // withdraw разрешён при паузе
        assertGt(registry.pendingWithdrawals(author), 0);
        vm.prank(author);
        registry.withdraw();
        assertEq(registry.pendingWithdrawals(author), 0, "withdrawn while paused");
    }

    // ==================================================================
    // V6.11: seed-абстракция (поведение не изменилось + override-хук)
    // ==================================================================
    function test_SeedAbstraction() public {
        // (1) обычный путь: seed из blockhash, жюри назначается как раньше
        uint256 pid = _project();
        uint256 wid = _work(pid);
        vm.prank(validator);
        registry.validateWork(wid, 0, 0, false);
        uint256 did = _open(wid, pid, author);
        _assign(did);
        address[] memory jury = registry.getJury(did);
        assertEq(jury.length, 3, "jury size via blockhash seed");
        for (uint256 i = 0; i < 3; i++) assertTrue(jury[i] != address(0), "seeded juror");

        // (2) override-хук будущего VRF: фиксированный ненулевой seed,
        //     assignJury работает без vm.setBlockhash
        SeedOverrideRegistry r2 = new SeedOverrideRegistry(address(token), address(this), uint256(keccak256("vrf-seed")));
        r2.queueRepGrant(validator, 100);
        r2.queueRepGrant(j1, 50);
        r2.queueRepGrant(j2, 50);
        r2.queueRepGrant(j3, 50);
        vm.warp(block.timestamp + r2.REP_GRANT_DELAY() + 1);
        r2.executeRepGrant(validator);
        r2.executeRepGrant(j1);
        r2.executeRepGrant(j2);
        r2.executeRepGrant(j3);
        vm.prank(j1);
        r2.becomeJuror{value: 0.5 ether}();
        vm.prank(j2);
        r2.becomeJuror{value: 0.5 ether}();
        vm.prank(j3);
        r2.becomeJuror{value: 0.5 ether}();

        vm.prank(projectOwner);
        token.approve(address(r2), type(uint256).max);
        vm.prank(projectOwner);
        uint256 pid2 = r2.registerProject(REWARD, DEPOSIT, FEE_BPS);
        vm.prank(projectOwner);
        r2.addValidator(pid2, validator);
        vm.prank(author);
        uint256 wid2 = r2.submitWork{value: DEPOSIT}(pid2, "ipfs://x", 0);
        vm.prank(validator);
        r2.validateWork(wid2, 0, 0, false);
        vm.roll(block.number + 10);
        uint256 dep2 = r2.disputeDeposit(pid2);
        vm.prank(author);
        uint256 did2 = r2.openDispute{value: dep2}(wid2, "r");
        vm.roll(r2.disputeSeedBlock(did2) + 1);
        // без setBlockhash: сид приходит из override
        r2.assignJury(did2);
        address[] memory jury2 = r2.getJury(did2);
        assertEq(jury2.length, 3, "override seed assigns jury");
    }
}
