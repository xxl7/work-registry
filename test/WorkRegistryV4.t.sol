// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console} from "forge-std/Test.sol";
import {WorkRegistryV4} from "../src/WorkRegistryV4.sol";
import {WorkToken} from "../src/WorkToken.sol";

contract WorkRegistryV4Test is Test {
    WorkRegistryV4 public registry;
    WorkToken public token;

    address public owner = address(0x1);
    address public author = address(0x2);
    address public validator = address(0x3);
    address public juror1 = address(0x4);
    address public juror2 = address(0x5);
    address public juror3 = address(0x6);
    address public juror4 = address(0x7);
    address public juror5 = address(0x8);
    address public juror6 = address(0x9);

    uint256 public constant DEPOSIT = 0.001 ether;
    uint256 public constant REWARD = 100 ether;
    uint256 public constant DISPUTE_DEPOSIT = 0.002 ether;

    function setUp() public {
        vm.startPrank(owner);
        token = new WorkToken(owner, owner);
        registry = new WorkRegistryV4(address(token), owner);
        
        // Выдаем роль минтера контракту
        token.grantRole(keccak256("MINTER_ROLE"), address(registry));

        // Выдаем REP всем участникам
        registry.grantRep(author, 100);
        registry.grantRep(validator, 100);
        registry.grantRep(juror1, 100);
        registry.grantRep(juror2, 100);
        registry.grantRep(juror3, 100);
        registry.grantRep(juror4, 100);
        registry.grantRep(juror5, 100);
        registry.grantRep(juror6, 100);
        vm.stopPrank();

        // Арбитры вносят стейк и попадают в пул
        address[6] memory jurors = [juror1, juror2, juror3, juror4, juror5, juror6];
        for (uint i = 0; i < 6; i++) {
            vm.deal(jurors[i], 1 ether);
            vm.prank(jurors[i]);
            registry.becomeJuror{value: 0.01 ether}();
        }
    }

    function test_juror_staking() public view {
        assertEq(registry.activeJurors(0), juror1);
        assertEq(registry.activeJurors(1), juror2);
        assertEq(registry.activeJurors(2), juror3);
        assertTrue(registry.isJuror(juror1));
        assertEq(registry.jurorStake(juror1), 0.01 ether);
    }

    function test_validator_is_slashed_on_customer_win() public {
        // 1. Создаем проект
        vm.deal(owner, 1 ether); // <--- ДАЕМ БАЛАНС ЗАКАЗЧИКУ
        vm.prank(owner);
        registry.registerProject(REWARD, DEPOSIT, 100, WorkRegistryV4.ValidationMode.DELEGATED);
        
        // Добавляем валидатора в проект
        vm.prank(owner);
        registry.addValidator(0, validator);

        // 2. Автор подает работу
        vm.deal(author, 1 ether);
        vm.prank(author);
        registry.submitWork{value: DEPOSIT}(0, "ipfs://work", 3);

        // 3. Валидатор одобряет
        vm.prank(validator);
        registry.validateWork(0, 3, 100, true);

        // 4. Заказчик открывает спор (в окне 24ч)
        vm.prank(owner);
        registry.openDispute{value: DISPUTE_DEPOSIT}(0, "ipfs://dispute");

        // 5. Жюри голосует ЗА ВАЛИДАТОРА (Заказчик выигрывает) через Commit-Reveal
        uint256 disputeId = 0;
        // Получаем реальное жюри, которое выбрал контракт
        address[3] memory jury = registry.getJury(disputeId);
        bytes32 salt1 = keccak256("salt1");
        bytes32 salt2 = keccak256("salt2");
        bytes32 salt3 = keccak256("salt3");

        // Commit фаза (голосуют все 3 члена жюри "За Валидатора")
        vm.prank(jury[0]);
        registry.commitVote(disputeId, keccak256(abi.encodePacked(false, salt1, disputeId, jury[0])));
        vm.prank(jury[1]);
        registry.commitVote(disputeId, keccak256(abi.encodePacked(false, salt2, disputeId, jury[1])));
        vm.prank(jury[2]);
        registry.commitVote(disputeId, keccak256(abi.encodePacked(false, salt3, disputeId, jury[2])));

        vm.warp(block.timestamp + 2 days + 1);

        // Reveal фаза
        vm.prank(jury[0]);
        registry.revealVote(disputeId, false, salt1);
        vm.prank(jury[1]);
        registry.revealVote(disputeId, false, salt2);
        vm.prank(jury[2]);
        registry.revealVote(disputeId, false, salt3);

        // Прокручиваем время (Reveal -> Resolve)
        vm.warp(block.timestamp + 1 days + 1);

        // Запоминаем REP до резолва
        uint256 validatorRepBefore = registry.rep(validator);
        uint256 authorRepBefore = registry.rep(author);

        // 6. Резолв
        registry.resolveDispute(disputeId);

        // Проверяем, что Заказчик выиграл, и ОБА (Автор и Валидатор) потеряли REP
        assertEq(registry.rep(validator), validatorRepBefore - (validatorRepBefore / 2), "Validator REP should be slashed");
        assertEq(registry.rep(author), authorRepBefore - (authorRepBefore / 2), "Author REP should be slashed");
    }

    function test_absent_juror_is_slashed_to_treasury() public {
        // (Создаем спор, как в предыдущем тесте)
        vm.deal(owner, 1 ether); // <--- ДАЕМ БАЛАНС ЗАКАЗЧИКУ
        vm.prank(owner);
        registry.registerProject(REWARD, DEPOSIT, 100, WorkRegistryV4.ValidationMode.DELEGATED);
        
        // Добавляем валидатора в проект
        vm.prank(owner);
        registry.addValidator(0, validator);
        vm.deal(author, 1 ether);
        vm.prank(author);
        registry.submitWork{value: DEPOSIT}(0, "ipfs://work", 3);
        vm.prank(validator);
        registry.validateWork(0, 3, 100, true);
        vm.prank(owner);
        registry.openDispute{value: DISPUTE_DEPOSIT}(0, "ipfs://dispute");

        // juror3 НЕ голосует вообще
        uint256 treasuryBalanceBefore = address(owner).balance;
        
        // Прокручиваем время до резолва
        vm.warp(block.timestamp + 3 days + 1);

        registry.resolveDispute(0);

        // Проверяем, что стейк juror3 ушел в Treasury (owner)
        assertGt(address(owner).balance, treasuryBalanceBefore, "Treasury should receive slashed stake");
        assertFalse(registry.isJuror(juror3), "Absent juror should be removed from pool");
        assertEq(registry.jurorStake(juror3), 0, "Absent juror stake should be zeroed");
    }
    function test_tie_breaks_by_initiator() public {
        // Создаем спор (инициатор - Заказчик)
        vm.deal(owner, 1 ether);
        vm.prank(owner);
        registry.registerProject(REWARD, DEPOSIT, 100, WorkRegistryV4.ValidationMode.DELEGATED);
        vm.prank(owner);
        registry.addValidator(0, validator);
        
        vm.deal(author, 1 ether);
        vm.prank(author);
        registry.submitWork{value: DEPOSIT}(0, "ipfs://work", 3);
        
        vm.prank(validator);
        registry.validateWork(0, 3, 100, true);
        
        vm.prank(owner);
        registry.openDispute{value: DISPUTE_DEPOSIT}(0, "ipfs://dispute");

        // Получаем реальное жюри
        address[3] memory jury = registry.getJury(0);
        bytes32 salt1 = keccak256("salt1");
        bytes32 salt2 = keccak256("salt2");
        
        // Голосуют двое из трех: Первый За Автора, Второй За Валидатора (Ничья 1:1)
        vm.prank(jury[0]);
        registry.commitVote(0, keccak256(abi.encodePacked(true, salt1, uint256(0), jury[0]))); // true = За Автора
        vm.prank(jury[1]);
        registry.commitVote(0, keccak256(abi.encodePacked(false, salt2, uint256(0), jury[1]))); // false = За Валидатора

        vm.warp(block.timestamp + 2 days + 1);
        
        vm.prank(jury[0]);
        registry.revealVote(0, true, salt1);
        vm.prank(jury[1]);
        registry.revealVote(0, false, salt2);

        vm.warp(block.timestamp + 1 days + 1);

        // Так как инициатор спора = Заказчик (owner), при ничьей должен победить Заказчик.
        // То есть статус спора должен стать RESOLVED_VALIDATOR (3), а Автор слэшится.
        uint256 authorRepBefore = registry.rep(author);
        
        registry.resolveDispute(0);
        
        // Проверяем, что Автор слэшнут (Валидатор выиграл, так как инициатор - Заказчик)
        assertEq(registry.rep(author), authorRepBefore - (authorRepBefore / 2), "Author should be slashed on tie");
    }
function test_getters_work() public {
        // Создаем проект и спор (быстро)
        vm.deal(owner, 1 ether);
        vm.prank(owner);
        registry.registerProject(REWARD, DEPOSIT, 100, WorkRegistryV4.ValidationMode.DELEGATED);
        vm.prank(owner);
        registry.addValidator(0, validator);
        vm.deal(author, 1 ether);
        vm.prank(author);
        registry.submitWork{value: DEPOSIT}(0, "ipfs://work", 3);
        vm.prank(validator);
        registry.validateWork(0, 3, 100, true);
        vm.prank(owner);
        registry.openDispute{value: DISPUTE_DEPOSIT}(0, "ipfs://dispute");

        // Проверяем, что жюри выбрано (массив из 3 адресов)
        address[3] memory jury = registry.getJury(0);
        assertTrue(jury[0] != address(0), "Jury[0] should be set");
        assertTrue(jury[1] != address(0), "Jury[1] should be set");
        assertTrue(jury[2] != address(0), "Jury[2] should be set");

        // Проверяем, что коммитов изначально нет
        assertEq(registry.getCommit(0, jury[0]), bytes32(0), "Initial commit should be 0");
}

function test_jury_excludes_stakeholders() public {
        // Создаем проект
        vm.deal(owner, 1 ether);
        vm.prank(owner);
        registry.registerProject(REWARD, DEPOSIT, 100, WorkRegistryV4.ValidationMode.DELEGATED);
        
        // Валидатор 2 (validator) добавлен
        vm.prank(owner);
        registry.addValidator(0, validator);

        // Автор подает работу
        vm.deal(author, 1 ether);
        vm.prank(author);
        registry.submitWork{value: DEPOSIT}(0, "ipfs://work", 3);

        // Валидатор одобряет
        vm.prank(validator);
        registry.validateWork(0, 3, 100, true);

        // Заказчик открывает спор
        vm.prank(owner);
        registry.openDispute{value: DISPUTE_DEPOSIT}(0, "ipfs://dispute");

        // Получаем выбранное жюри
        address[3] memory jury = registry.getJury(0);

        // Проверяем, что в жюри НЕТ автора, заказчика или валидатора
        for (uint i = 0; i < 3; i++) {
            assertTrue(jury[i] != author, "Author should not be in jury");
            assertTrue(jury[i] != owner, "Owner should not be in jury");
            assertTrue(jury[i] != validator, "Validator should not be in jury");
        }
}
}
