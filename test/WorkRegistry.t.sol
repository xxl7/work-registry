// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import "forge-std/Test.sol";
import "../src/WorkToken.sol";
import "../src/WorkRegistryV2.sol";

contract WorkRegistryTest is Test {
    WorkToken token;
    WorkRegistryV2 registry;

    address founder = address(0xF0);
    address treasury = address(0xBEEF);
    address alice = address(0xA11CE);
    address bob = address(0xB0B);
    address carol = address(0xCA401);

    uint256 constant DEPOSIT = 0.001 ether;

    function setUp() public {
        // 1. Токен: 10M уходят на founder (в тесте — просто адрес)
        token = new WorkToken(address(this), founder);

        // 2. Registry
        registry = new WorkRegistryV2(address(token), treasury);

        // 3. Дать registry роль минтера
        token.grantRole(token.MINTER_ROLE(), address(registry));

        // 4. Alice с ETH для залогов
        vm.deal(alice, 10 ether);
        vm.deal(bob, 10 ether);
        vm.deal(carol, 10 ether);
    }

    // ---------- Хелперы ----------
    function _registerDelegated(uint16 feeBps) internal returns (uint256 pid) {
        vm.prank(alice);
        pid = registry.registerProject("Test", "uri", WorkRegistryV2.ValidationMode.DELEGATED, feeBps);
    }

    function _registerSelf() internal returns (uint256 pid) {
        vm.prank(alice);
        pid = registry.registerProject("Self", "uri", WorkRegistryV2.ValidationMode.SELF, 0);
    }

    function _makeValidator(uint256 pid, address validator) internal {
        registry.grantRep(validator, 100);
        vm.prank(alice); // owner проекта
        registry.addValidator(pid, validator);
    }

    function _submit(uint256 pid, address author, bytes32 hash) internal returns (uint256 wid) {
        vm.prank(author);
        wid = registry.submitWork{value: DEPOSIT}(pid, hash, "uri");
    }

    // ---------- Тесты ----------

    function test_SubmitAndApprove_Delegated() public {
        uint256 pid = _registerDelegated(100); // 1%
        _makeValidator(pid, bob);

        uint256 wid = _submit(pid, carol, bytes32("hash"));

        uint256 balBefore = carol.balance;
        vm.prank(bob);
        registry.validateWork(wid, 3, 100, true);

        // Залог вернулся
        assertEq(carol.balance, balBefore + DEPOSIT);

        // Автору сминчено 100 WORK минус 1% = 99 WORK
        assertEq(token.balanceOf(carol), 99e18);
        // Treasury получил 1 WORK
        assertEq(token.balanceOf(treasury), 1e18);

        // REP автору: 10 * 3 * 100 / 100 = 30
        assertEq(registry.rep(carol), 30);
        // REP валидатору: +1
        assertEq(registry.rep(bob), 101); // 100 (grant) + 1
    }

    function test_Reject_DepositToTreasury() public {
        uint256 pid = _registerDelegated(0);
        _makeValidator(pid, bob);

        uint256 wid = _submit(pid, carol, bytes32("hash"));

        uint256 treasuryBefore = treasury.balance;
        vm.prank(bob);
        registry.validateWork(wid, 3, 100, false);

        assertEq(treasury.balance, treasuryBefore + DEPOSIT);
        assertEq(token.balanceOf(carol), 0);
        // REP автору не начислен
        assertEq(registry.rep(carol), 0);
    }

    function test_SelfMode_OnlyOwner() public {
        uint256 pid = _registerSelf();

        uint256 wid = _submit(pid, carol, bytes32("hash"));

        // bob не owner — не может валидировать
        vm.prank(bob);
        vm.expectRevert(WorkRegistryV2.NotAValidator.selector);
        registry.validateWork(wid, 3, 100, true);

        // alice (owner проекта) — может
        vm.prank(alice);
        registry.validateWork(wid, 3, 100, true);
        assertEq(token.balanceOf(carol), 100e18); // SELF: fee = 0
    }

    function test_Delegated_NonValidatorReverts() public {
        uint256 pid = _registerDelegated(0);
        // bob НЕ назначен валидатором

        uint256 wid = _submit(pid, carol, bytes32("hash"));

        vm.prank(bob);
        vm.expectRevert(WorkRegistryV2.NotAValidator.selector);
        registry.validateWork(wid, 3, 100, true);
    }

    function test_AddValidator_LowRepReverts() public {
        uint256 pid = _registerDelegated(0);
        // bob с REP 0
        vm.prank(alice);
        vm.expectRevert(WorkRegistryV2.NotAValidator.selector);
        registry.addValidator(pid, bob);
    }

    function test_SlashValidator() public {
        uint256 pid = _registerDelegated(0);
        _makeValidator(pid, bob); // bob: 100 REP

        // owner слэшит bob: 50 REP, 0.5 ETH
        vm.deal(address(registry), 1 ether);
        uint256 treasuryBefore = treasury.balance;

        registry.slashValidator(bob, 50, 0.5 ether);

        assertEq(registry.rep(bob), 50);
        assertEq(treasury.balance, treasuryBefore + 0.5 ether);
    }

    function test_SetDepositAmount_OnlyOwner() public {
        vm.prank(bob);
        vm.expectRevert();
        registry.setDepositAmount(0.002 ether);

        registry.setDepositAmount(0.002 ether);
        assertEq(registry.depositAmount(), 0.002 ether);
    }

    function test_Pause_BlocksSubmitAndValidate() public {
        uint256 pid = _registerDelegated(0);
        _makeValidator(pid, bob);

        registry.pause();

        vm.prank(carol);
        vm.expectRevert();
        registry.submitWork{value: DEPOSIT}(pid, bytes32("hash"), "uri");

        registry.unpause();
        uint256 wid = _submit(pid, carol, bytes32("hash"));

        registry.pause();
        vm.prank(bob);
        vm.expectRevert();
        registry.validateWork(wid, 3, 100, true);
    }

    function test_ChangeMode_Timelock() public {
        uint256 pid = _registerDelegated(0);

        // Смена режима — ок
        vm.prank(alice);
        registry.changeMode(pid, WorkRegistryV2.ValidationMode.SELF);

        // Сразу ещё раз — revert (таймлок 7 дней)
        vm.prank(alice);
        vm.expectRevert(WorkRegistryV2.TimelockActive.selector);
        registry.changeMode(pid, WorkRegistryV2.ValidationMode.DELEGATED);

        // Через 7 дней — ок
        vm.warp(block.timestamp + 7 days + 1);
        vm.prank(alice);
        registry.changeMode(pid, WorkRegistryV2.ValidationMode.DELEGATED);
    }

    function test_ValidateTwice_Reverts() public {
        uint256 pid = _registerDelegated(0);
        _makeValidator(pid, bob);

        uint256 wid = _submit(pid, carol, bytes32("hash"));

        vm.prank(bob);
        registry.validateWork(wid, 3, 100, true);

        vm.prank(bob);
        vm.expectRevert(WorkRegistryV2.AlreadySettled.selector);
        registry.validateWork(wid, 3, 100, true);
    }

    function test_CannotValidateOwnWork() public {
        uint256 pid = _registerDelegated(0);
        _makeValidator(pid, bob);

        // bob сам подаёт и сам пытается валидировать
        uint256 wid = _submit(pid, bob, bytes32("hash"));

        vm.prank(bob);
        vm.expectRevert(WorkRegistryV2.CannotValidateOwnWork.selector);
        registry.validateWork(wid, 3, 100, true);
    }

    function test_ExactDepositRequired() public {
        uint256 pid = _registerDelegated(0);

        vm.prank(carol);
        vm.expectRevert(WorkRegistryV2.ExactDepositRequired.selector);
        registry.submitWork{value: 0.0005 ether}(pid, bytes32("hash"), "uri");
    }

    function test_FeeTooHighReverts() public {
        vm.prank(alice);
        vm.expectRevert(WorkRegistryV2.FeeTooHigh.selector);
        registry.registerProject("Bad", "uri", WorkRegistryV2.ValidationMode.DELEGATED, 201); // > 2%
    }
}
