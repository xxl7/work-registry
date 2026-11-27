// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {WorkRegistryV6} from "../src/WorkRegistryV6.sol";

/// @dev Контроль размера runtime-кода WorkRegistryV6.
///
///      Политика (вариант A):
///      - жёсткий минимум запаса EIP-170 — 2 048 байт (DoD);
///      - мягкий порог 2 500 байт: если запас опускается ниже, тест падает
///        и сигнализирует, что пора выносить логику в библиотеку.
///        Вынос делаем только по этому сигналу, а не заранее.
///
///      F-11: деплой допускается только с via_ir=true (default profile).
///      В legacy (via_ir=false) runtime ~22 668 B, margin ~1 908 B, поэтому
///      оба теста падают ожидаемо; CI использует default profile.
contract ContractSizeTest is Test {
    /// @dev Лимит EIP-170 на runtime-байткод контракта.
    uint256 internal constant EIP170_LIMIT = 24_576;
    /// @dev Обязательный запас по DoD.
    uint256 internal constant HARD_MIN_MARGIN = 2_048;
    /// @dev Порог, ниже которого начинаем вынос в библиотеку.
    uint256 internal constant EXTRACTION_TRIGGER_MARGIN = 2_500;

    function _deployAndMeasure() internal returns (uint256 size) {
        // Конструктору нужен ненулевой адрес токена; код токена для замера
        // размера реестра не важен.
        WorkRegistryV6 registry = new WorkRegistryV6(address(0xdead), address(this));
        size = address(registry).code.length;
    }

    /// @notice Runtime-код не должен приближаться к лимиту EIP-170.
    function test_RuntimeSize_HardMargin() public {
        uint256 size = _deployAndMeasure();
        uint256 margin = EIP170_LIMIT - size;

        emit log_named_uint("WorkRegistryV6 runtime size (B)", size);
        emit log_named_uint("EIP-170 margin (B)", margin);

        assertLe(size, EIP170_LIMIT, "runtime size exceeds EIP-170");
        assertGe(margin, HARD_MIN_MARGIN, "EIP-170 margin below hard minimum 2 KB");
    }

    /// @notice Мягкий бюджет: ниже 2.5 KB — сигнал к выносу в библиотеку.
    function test_RuntimeSize_ExtractionTrigger() public {
        uint256 size = _deployAndMeasure();
        uint256 margin = EIP170_LIMIT - size;

        assertGe(margin, EXTRACTION_TRIGGER_MARGIN, "EIP-170 margin below 2.5 KB: extract logic to a library");
    }
}
