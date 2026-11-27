// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {WorkToken} from "../src/WorkToken.sol";

/// @dev Аудит P14: M-1 (повторный минт сожжённых), M-2 (двухэтапный admin),
///      L-1 (конструктор / отсутствие авто-MINTER_ROLE), I-1 (custom error).
contract WorkTokenTest is Test {
    WorkToken token;

    address admin = address(0xA11);
    address founderVesting = address(0xF0);
    address newAdmin = address(0xBEEF);
    address minter = address(0x111);

    function setUp() public {
        token = new WorkToken(admin, founderVesting);
    }

    // ------------------------------------------------------------------
    // L-1 / I-1: конструктор
    // ------------------------------------------------------------------
    function test_Constructor_FounderMinted_AdminSet_NoAutoMinter() public {
        assertEq(token.balanceOf(founderVesting), token.FOUNDER_ALLOCATION(), "founder allocation");
        assertEq(token.totalMinted(), token.FOUNDER_ALLOCATION(), "totalMinted seeded");
        assertEq(token.defaultAdmin(), admin, "default admin");
        assertEq(token.owner(), admin, "owner == default admin");
        // L-1: MINTER_ROLE НЕ выдаётся initialAdmin автоматически.
        assertFalse(token.hasRole(token.MINTER_ROLE(), admin), "admin is not minter by default");
        assertEq(token.totalSupply(), token.FOUNDER_ALLOCATION(), "supply == founder allocation");
    }

    function test_Constructor_RejectsZeroAddresses() public {
        // initialAdmin == 0: базовый конструктор OZ ревертит раньше нашего кода.
        vm.expectRevert();
        new WorkToken(address(0), founderVesting);

        // founderVesting == 0: наш custom error ZeroAddress (I-1).
        vm.expectRevert(WorkToken.ZeroAddress.selector);
        new WorkToken(admin, address(0));
    }

    // ------------------------------------------------------------------
    // M-1: повторный минт сожжённых токенов запрещён (totalMinted)
    // ------------------------------------------------------------------
    function test_M1_BurnThenMintBeyondTotalMintedReverts() public {
        bytes32 minterRole = token.MINTER_ROLE();
        vm.prank(admin);
        token.grantRole(minterRole, minter);

        uint256 remaining = token.MAX_SUPPLY() - token.totalMinted();
        vm.prank(minter);
        token.mint(minter, remaining);
        assertEq(token.totalMinted(), token.MAX_SUPPLY(), "all supply minted");
        assertEq(token.totalSupply(), token.MAX_SUPPLY(), "supply at cap");

        // Сжигаем часть: ERC20Capped сам по себе снова разрешил бы минт.
        vm.prank(minter);
        token.burn(1 ether);
        assertEq(token.totalSupply(), token.MAX_SUPPLY() - 1 ether, "supply reduced by burn");

        // M-1: running-sum блокирует повторный выпуск, хотя totalSupply < cap.
        vm.prank(minter);
        vm.expectRevert(WorkToken.MintCapExceeded.selector);
        token.mint(minter, 1 ether);

        vm.prank(minter);
        vm.expectRevert(WorkToken.MintCapExceeded.selector);
        token.mint(minter, 1);
    }

    function test_M1_MintRequiredMinterRole() public {
        assertFalse(token.hasRole(token.MINTER_ROLE(), admin), "admin not minter");
        vm.prank(admin);
        vm.expectRevert();
        token.mint(admin, 1 ether);
    }

    function test_M1_RunningSumCannotExceedCapAcrossMints() public {
        bytes32 minterRole = token.MINTER_ROLE();
        vm.prank(admin);
        token.grantRole(minterRole, minter);

        uint256 remaining = token.MAX_SUPPLY() - token.totalMinted();
        vm.prank(minter);
        token.mint(minter, remaining / 2);
        assertEq(token.totalMinted(), token.FOUNDER_ALLOCATION() + remaining / 2, "partial mint tracked");

        vm.prank(minter);
        vm.expectRevert(WorkToken.MintCapExceeded.selector);
        token.mint(minter, remaining / 2 + 1);
    }

    // ------------------------------------------------------------------
    // M-2: двухэтапная передача DEFAULT_ADMIN_ROLE + timelock
    // ------------------------------------------------------------------
    function test_M2_TwoStepAdminTransferWithTimelock() public {
        vm.prank(admin);
        token.beginDefaultAdminTransfer(newAdmin);

        (address pending, uint48 schedule) = token.pendingDefaultAdmin();
        assertEq(pending, newAdmin, "pending set");
        assertGt(uint256(schedule), block.timestamp, "schedule in future");

        // До истечения timelock принять нельзя.
        vm.prank(newAdmin);
        vm.expectRevert();
        token.acceptDefaultAdminTransfer();

        vm.warp(uint256(schedule) + 1);
        vm.prank(newAdmin);
        token.acceptDefaultAdminTransfer();

        assertEq(token.defaultAdmin(), newAdmin, "admin transferred");
        assertTrue(token.hasRole(token.DEFAULT_ADMIN_ROLE(), newAdmin), "new admin role");
        assertFalse(token.hasRole(token.DEFAULT_ADMIN_ROLE(), admin), "old admin revoked");
    }

    function test_M2_CancelAdminTransfer() public {
        vm.prank(admin);
        token.beginDefaultAdminTransfer(newAdmin);

        vm.prank(admin);
        token.cancelDefaultAdminTransfer();

        (address pending,) = token.pendingDefaultAdmin();
        assertEq(pending, address(0), "pending cleared");

        vm.warp(block.timestamp + token.ADMIN_TRANSFER_DELAY() + 1);
        vm.prank(newAdmin);
        vm.expectRevert();
        token.acceptDefaultAdminTransfer();
        assertEq(token.defaultAdmin(), admin, "admin unchanged");
    }

    function test_M2_DirectGrantAdminRoleReverts() public {
        // DEFAULT_ADMIN_ROLE нельзя выдать через grantRole (enforced rules).
        bytes32 adminRole = token.DEFAULT_ADMIN_ROLE();
        vm.prank(admin);
        vm.expectRevert();
        token.grantRole(adminRole, newAdmin);
    }
}
