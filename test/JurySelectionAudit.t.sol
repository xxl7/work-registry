// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";

/// @title Аудит находки 3c (11.12): «мусорное жюри» did=3 = [0x20, 0x3, J3] на 0x4E60.
/// @notice ВЫВОД РАССЛЕДОВАНИЯ: это НЕ баг выбора жюри, а артефакт декодирования.
///         Факты по цепочке (Sepolia, реестр 0x4E60ac7b…D0B1):
///         1) Автогенерированный геттер `disputes(uint256)` Solidity опускает
///            member `address[] jury` — ABI = 20 полей, хвост `jury` не
///            кодируется (проверено: локальный билд == on-chain байт-в-байт
///            с точностью до иммутабельных + callbackGas 400k + метаданные;
///            abi в артефакте = 20 полей без address[]).
///         2) Декодирование возврата геттера с «ручным» 21-полевым ABI берёт
///            offset `jury` из слота 20 = длина строки reasonURI (0x1f) —
///            смещённое чтение даёт мусор [0x20, 0x3, 0xF272…96E4].
///         3) Прямое чтение стораджа: disputes[3].jury (структурный слот
///            keccak(abi.encode(3, 22)) + 17, элементы по keccak(slot))
///            = [J3, J1, J2] — ТРИ РЕАЛЬНЫХ арбитра.
///         4) lockedStakes J1/J2/J3 = 0.5 ETH ×3, totalLockedStakes = 1.5 ETH;
///            lockedStakes[0x20] = lockedStakes[0x3] = 0 — мусорные адреса
///            assignJury НЕ выбирал (он бы залочил их стейки).
///         5) Churn пула тривиален и закончился ДО спора: JurorLeft ×3
///            (блоки 12309653-55, 09.12 recovery) → JurorJoined ×3
///            (12309726-28) → did=3 открыт позже (seedBlock 12309735).
///            activeJurors = [J1, J2, J3] без свопов.
contract JurySelectionAuditTest is Test {
    // Реестр 0x4E60 (SeedVRFRegistry, callbackGas 400k) — спор did=3.
    address constant REGISTRY = 0x4E60ac7b35BF6367fdd676Ca23895070568aD0B1;
    address constant J1 = 0x3E25f7C7D3b55a95D54d7Ae8fec035F07ed0A029;
    address constant J2 = 0x96d50e48378FC7108813B517936c5757A7D48e9b;
    address constant J3 = 0xF272e572d7299eaDa429997a24B9b1a0076E96E4;
    // VRF-слово раунда 0 спора did=3 (vrfWordOf[requestId], проверено cast call).
    uint256 constant DID3_WORD = 17088654308811647171150109491406864082316990879978279818389938021105261423187;

    /// @notice Воспроизводит выбор жюри assignJury (Fisher-Yates из WorkRegistryV6)
    ///         с ТОЧНЫМИ on-chain параметрами did=3: seed = VRF-слово,
    ///         disputeId = 3, round = 0, address(this) = 0x4E60,
    ///         eligible = [J1, J2, J3] (порядок activeJurors).
    ///         Ожидание = фактический сторадж disputes[3].jury = [J3, J1, J2].
    function test_Did3_JurySelectionMatchesOnChainStorage() public pure {
        assertEq(_selectJury(DID3_WORD, 3, 0), address(J3));
        address[3] memory jury = _selectJuryFull(DID3_WORD, 3, 0);
        assertEq(jury[0], J3, "jury[0] must be J3");
        assertEq(jury[1], J1, "jury[1] must be J1");
        assertEq(jury[2], J2, "jury[2] must be J2");
    }

    /// @notice Мусорные адреса [0x20, 0x3] не воспроизводятся ни при каких
    ///         корректных входах: выбор всегда возвращает адреса из eligible.
    function test_Did3_SelectionNeverProducesGarbage() public pure {
        address[3] memory jury = _selectJuryFull(DID3_WORD, 3, 0);
        for (uint256 i; i < 3; ++i) {
            assertTrue(
                jury[i] == J1 || jury[i] == J2 || jury[i] == J3,
                "chosen juror must be a real pool member"
            );
        }
    }

    /// @notice Проверка формулы commit/reveal (WorkRegistryV6 строки 765):
    ///         keccak256(abi.encodePacked(bool, bytes32, uint256, address)).
    ///         Смоук 12.12 на 0xe75Db (did=0): коммиты записаны из cast keccak
    ///         С 0x-ПРЕФИКСОМ (сырые байты). Этот тест закрепляет, что
    ///         Solidity-упаковка совпадает с ручной: reveal с true пройдёт.
    ///         Первый инцидент 11.12 (did=3 на 0x4E60): cast keccak БЕЗ 0x
    ///         хэширует ASCII-строку — коммиты невалидны, невозвратимы
    ///         (AlreadyVoted),.resolve → слэш стейков по неявке.
    function test_RevealHashPackedLayoutMatchesManualBytes() public pure {
        // did=0 (0xe75Db, смоук 12.12), голос ЗА АВТОРА (true).
        uint256 salt1 = 0x0480a28035ee1d189d0eb67940a49250583f43b3d9ca2fac83344fec97e9dc18;
        bytes32 h1 = keccak256(abi.encodePacked(true, bytes32(salt1), uint256(0), J1));
        assertEq(
            h1,
            0x1d883741909cfce07a693021df9038cb63111d2cd5e3d0e96c0fa89c57393cda,
            "commit J1 must equal on-chain value"
        );
        // Контроль на отвергающем голосе (false -> 0x00, 1 байт).
        bytes32 h1false = keccak256(abi.encodePacked(false, bytes32(salt1), uint256(0), J1));
        assertTrue(h1false != h1, "false-vote hash must differ");
    }

    // --- точная логика WorkRegistryV6.assignJury (строки 684-699) ---
    function _selectJury(uint256 seedVal, uint256 disputeId, uint8 round) internal pure returns (address) {
        return _selectJuryFull(seedVal, disputeId, round)[0];
    }

    function _selectJuryFull(uint256 seedVal, uint256 disputeId, uint8 round)
        internal
        pure
        returns (address[3] memory eligible)
    {
        eligible = [J1, J2, J3];
        // uint256 seedVal, uint256 disputeId, uint8 round, address(this) —
        // abi.encodePacked: 32 + 32 + 1 + 20 байт (round сжимается до 1 байта).
        uint256 rnd = uint256(keccak256(abi.encodePacked(seedVal, disputeId, round, REGISTRY)));
        for (uint256 i; i < 3;) {
            rnd = uint256(keccak256(abi.encodePacked(rnd, i)));
            uint256 j = i + (rnd % (eligible.length - i));
            (eligible[i], eligible[j]) = (eligible[j], eligible[i]);
            unchecked {
                ++i;
            }
        }
    }
}
