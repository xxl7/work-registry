// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {WorkRegistryV3} from "../src/WorkRegistryV3.sol";

contract MockToken {
    mapping(address => uint256) public balanceOf;
    uint256 public totalSupply;
    bool public mintReverts;

    function setMintReverts(bool v) external {
        mintReverts = v;
    }

    function mint(address to, uint256 amount) external {
        require(!mintReverts, "mint disabled");
        balanceOf[to] += amount;
        totalSupply += amount;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        require(balanceOf[msg.sender] >= amount, "bal");
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        return true;
    }
}

contract WorkRegistryV3Test is Test {
    WorkRegistryV3 reg;
    MockToken tok;

    address owner = address(0xA11CE);
    address client = address(0xC11E);
    address author = address(0xA0);
    address validator = address(0xB0);
    address juror1 = address(0xD1);
    address juror2 = address(0xD2);
    address juror3 = address(0xD3);

    function setUp() public {
        tok = new MockToken();
        reg = new WorkRegistryV3(address(tok), owner);

        vm.deal(client, 100 ether);
        vm.deal(author, 100 ether);
        vm.deal(validator, 100 ether);
        vm.deal(juror1, 100 ether);
        vm.deal(juror2, 100 ether);
        vm.deal(juror3, 100 ether);

        vm.startPrank(owner);
        reg.grantRep(validator, 100);
        reg.grantRep(juror1, 100);
        reg.grantRep(juror2, 100);
        reg.grantRep(juror3, 100);
        vm.stopPrank();
    }

    // ---------- helpers ----------
    function _mkProject() internal returns (uint256 pid) {
        vm.prank(client);
        pid = reg.registerProject(100 ether, 0.001 ether, 100, WorkRegistryV3.ValidationMode.DELEGATED);
        vm.prank(client);
        reg.addValidator(pid, validator);
    }

    function _submit(uint256 pid) internal returns (uint256 wid) {
        vm.prank(author);
        wid = reg.submitWork{value: 0.001 ether}(pid, "ipfs://x", 3);
    }

    function _openRejectDispute() internal returns (uint256 wid, uint256 did) {
        uint256 pid = _mkProject();
        wid = _submit(pid);
        vm.prank(validator);
        reg.validateWork(wid, 3, 0, false);
        vm.prank(author);
        did = reg.openDispute{value: 0.002 ether}(wid, "x");
    }

    function _openApproveDispute() internal returns (uint256 wid, uint256 did) {
        uint256 pid = _mkProject();
        wid = _submit(pid);
        vm.prank(validator);
        reg.validateWork(wid, 3, 100, true);
        vm.prank(client);
        did = reg.openDispute{value: 0.002 ether}(wid, "x");
    }

    // ---------- базовые ----------
    function test_submit_and_approve_flow() public {
        uint256 pid = _mkProject();
        uint256 wid = _submit(pid);

        vm.prank(validator);
        reg.validateWork(wid, 3, 100, true);

        (,,,,,,, uint256 escrow) = reg.works(wid);
        assertEq(escrow, 100 ether, "escrow minted");
        assertEq(tok.balanceOf(address(reg)), 100 ether, "tokens in registry");

        vm.warp(block.timestamp + 24 hours + 1);
        reg.finalizeWork(wid);

        assertEq(tok.balanceOf(author), 99 ether, "author 99");
        assertEq(tok.balanceOf(owner), 1 ether, "owner fee 1");

        (,,,, WorkRegistryV3.WorkStatusV3 st,,,) = reg.works(wid);
        assertEq(uint256(st), uint256(WorkRegistryV3.WorkStatusV3.APPROVED));
    }

    function test_finalize_before_window_reverts() public {
        uint256 pid = _mkProject();
        uint256 wid = _submit(pid);
        vm.prank(validator);
        reg.validateWork(wid, 3, 100, true);

        vm.expectRevert(WorkRegistryV3.DisputeWindowOpen.selector);
        reg.finalizeWork(wid);
    }

    function test_reject_returns_deposit() public {
        uint256 pid = _mkProject();
        uint256 wid = _submit(pid);

        uint256 before = author.balance;
        vm.prank(validator);
        reg.validateWork(wid, 3, 0, false);

        assertEq(author.balance, before + 0.001 ether, "deposit returned");
        (,,,, WorkRegistryV3.WorkStatusV3 st,,,) = reg.works(wid);
        assertEq(uint256(st), uint256(WorkRegistryV3.WorkStatusV3.REJECTED));
    }

    // ---------- матрица споров ----------
    function test_reject_then_author_dispute() public {
        uint256 pid = _mkProject();
        uint256 wid = _submit(pid);
        vm.prank(validator);
        reg.validateWork(wid, 3, 0, false);

        vm.prank(client);
        vm.expectRevert(WorkRegistryV3.NotAuthorOrOwner.selector);
        reg.openDispute{value: 0.002 ether}(wid, "x");

        vm.prank(author);
        reg.openDispute{value: 0.002 ether}(wid, "x");
    }

    function test_approve_pending_client_dispute_author_cannot() public {
        uint256 pid = _mkProject();
        uint256 wid = _submit(pid);
        vm.prank(validator);
        reg.validateWork(wid, 3, 100, true);

        vm.prank(author);
        vm.expectRevert(WorkRegistryV3.NotAuthorOrOwner.selector);
        reg.openDispute{value: 0.002 ether}(wid, "x");

        vm.prank(client);
        reg.openDispute{value: 0.002 ether}(wid, "x");
    }

    function test_open_dispute_wrong_deposit_reverts() public {
        uint256 pid = _mkProject();
        uint256 wid = _submit(pid);
        vm.prank(validator);
        reg.validateWork(wid, 3, 0, false);

        vm.prank(author);
        vm.expectRevert(WorkRegistryV3.WrongDeposit.selector);
        reg.openDispute{value: 0.001 ether}(wid, "x");
    }

    function test_open_dispute_after_window_reverts() public {
        uint256 pid = _mkProject();
        uint256 wid = _submit(pid);
        vm.prank(validator);
        reg.validateWork(wid, 3, 100, true);

        vm.warp(block.timestamp + 24 hours + 1);
        vm.prank(client);
        vm.expectRevert(WorkRegistryV3.DisputeWindowClosed.selector);
        reg.openDispute{value: 0.002 ether}(wid, "x");
    }

    // ---------- голосование ----------
    function test_vote_requires_min_rep() public {
        (, uint256 did) = _openRejectDispute();

        address poor = address(0xDEAD);
        vm.prank(poor);
        vm.expectRevert(WorkRegistryV3.RepTooLow.selector);
        reg.voteOnDispute(did, true);
    }

    function test_vote_one_per_address() public {
        (, uint256 did) = _openRejectDispute();

        vm.prank(juror1);
        reg.voteOnDispute(did, true);

        vm.prank(juror1);
        vm.expectRevert(WorkRegistryV3.AlreadyVoted.selector);
        reg.voteOnDispute(did, true);
    }

    function test_author_and_client_cannot_vote() public {
        (, uint256 did) = _openRejectDispute();

        vm.prank(author);
        vm.expectRevert(WorkRegistryV3.NotAuthorOrOwner.selector);
        reg.voteOnDispute(did, true);

        vm.prank(client);
        vm.expectRevert(WorkRegistryV3.NotAuthorOrOwner.selector);
        reg.voteOnDispute(did, false);
    }

    function test_vote_after_deadline_reverts() public {
        (, uint256 did) = _openRejectDispute();
        vm.warp(block.timestamp + 3 days + 1);

        vm.prank(juror1);
        vm.expectRevert(WorkRegistryV3.VotingClosed.selector);
        reg.voteOnDispute(did, true);
    }

    // ---------- резолв ----------
    function test_resolve_before_window_reverts() public {
        (, uint256 did) = _openRejectDispute();
        vm.expectRevert(WorkRegistryV3.DisputeWindowOpen.selector);
        reg.resolveDispute(did);
    }

    function test_author_wins_slashes_validator() public {
        (, uint256 did) = _openRejectDispute();

        vm.prank(juror1);
        reg.voteOnDispute(did, true);
        vm.prank(juror2);
        reg.voteOnDispute(did, true);
        vm.prank(juror3);
        reg.voteOnDispute(did, false);
        vm.warp(block.timestamp + 3 days + 1);

        uint256 vRepBefore = reg.rep(validator);
        reg.resolveDispute(did);
        assertEq(reg.rep(validator), vRepBefore / 2, "validator slashed 50%");
    }

    function test_validator_wins_escrow_to_treasury() public {
        (, uint256 did) = _openApproveDispute();

        vm.prank(juror1);
        reg.voteOnDispute(did, false);
        vm.prank(juror2);
        reg.voteOnDispute(did, false);
        vm.prank(juror3);
        reg.voteOnDispute(did, false);
        vm.warp(block.timestamp + 3 days + 1);

        reg.resolveDispute(did);
        assertEq(tok.balanceOf(owner), 100 ether, "escrow -> treasury");
    }

    function test_quorum_not_reached_cancelled() public {
        (, uint256 did) = _openRejectDispute();

        vm.prank(juror1);
        reg.voteOnDispute(did, true);
        vm.warp(block.timestamp + 3 days + 1);

        uint256 before = author.balance;
        reg.resolveDispute(did);

        (,,,,, WorkRegistryV3.DisputeStatus ds,,) = reg.disputes(did);
        assertEq(uint256(ds), uint256(WorkRegistryV3.DisputeStatus.CANCELLED), "cancelled");
        assertEq(author.balance, before + 0.002 ether, "deposit returned to initiator");
    }

    function test_slash_floor_zero() public {
        (, uint256 did) = _openRejectDispute();

        vm.prank(juror1);
        reg.voteOnDispute(did, false);
        vm.prank(juror2);
        reg.voteOnDispute(did, false);
        vm.prank(juror3);
        reg.voteOnDispute(did, false);
        vm.warp(block.timestamp + 3 days + 1);
        reg.resolveDispute(did);

        // автор при Reject не получал REP за вклад -> floor 0
        assertEq(reg.rep(author), 0, "no underflow");
    }

    function test_deposit_split_50_50() public {
        (, uint256 did) = _openRejectDispute();

        vm.prank(juror1);
        reg.voteOnDispute(did, true);
        vm.prank(juror2);
        reg.voteOnDispute(did, true);
        vm.prank(juror3);
        reg.voteOnDispute(did, true);
        vm.warp(block.timestamp + 3 days + 1);

        uint256 authorBefore = author.balance;
        uint256 ownerBefore = owner.balance;
        reg.resolveDispute(did);

        assertEq(author.balance - authorBefore, 0.001 ether, "winner half");
        assertEq(owner.balance - ownerBefore, 0.001 ether, "protocol half");
    }

    // ---------- retryMint ----------
    function test_retry_mint_after_role_fix() public {
        uint256 pid = _mkProject();
        uint256 wid = _submit(pid);

        tok.setMintReverts(true);
        vm.prank(validator);
        reg.validateWork(wid, 3, 100, true);
        assertTrue(reg.mintFailed(wid), "mint failed flagged");

        tok.setMintReverts(false);
        vm.prank(owner);
        reg.retryMint(wid);

        assertFalse(reg.mintFailed(wid), "flag cleared");
        assertEq(tok.balanceOf(address(reg)), 100 ether, "minted on retry");
    }

    function test_retry_mint_without_failure_reverts() public {
        uint256 pid = _mkProject();
        uint256 wid = _submit(pid);

        vm.prank(owner);
        vm.expectRevert(WorkRegistryV3.NothingToRetry.selector);
        reg.retryMint(wid);
    }

    // ---------- доступ ----------
    function test_add_validator_requires_rep() public {
        vm.prank(client);
        uint256 pid = reg.registerProject(100 ether, 0.001 ether, 100, WorkRegistryV3.ValidationMode.DELEGATED);

        address noRep = address(0xBAD);
        vm.prank(client);
        vm.expectRevert(WorkRegistryV3.NotAValidator.selector);
        reg.addValidator(pid, noRep);
    }

    function test_fee_too_high_reverts() public {
        vm.prank(client);
        vm.expectRevert(WorkRegistryV3.FeeTooHigh.selector);
        reg.registerProject(100 ether, 0.001 ether, 201, WorkRegistryV3.ValidationMode.DELEGATED);
    }

    function test_cannot_validate_own_work() public {
        // client = owner проекта, он же валидатор
        vm.prank(client);
        uint256 pid = reg.registerProject(100 ether, 0.001 ether, 100, WorkRegistryV3.ValidationMode.SELF);

        vm.prank(author);
        uint256 wid = reg.submitWork{value: 0.001 ether}(pid, "ipfs://x", 3);

        vm.prank(author); // автор пытается валидировать сам
        vm.expectRevert(WorkRegistryV3.NotAValidator.selector);
        reg.validateWork(wid, 3, 100, true);
    }
}
