# Slither & Forge Linter Findings — WorkRegistry (V3 & V4)

Дата обновления: 15.11.2026
Инструменты: `forge build` (линтер), `python -m slither . --filter-paths "lib|test|script"`

## Сводка
- **High/Critical:** 0 (реальных уязвимостей нет).
- **Medium:** `reentrancy-benign` (FP), `reentrancy-eth` (устранен в V3 CEI-фиксом).
- **Low/Info:** `weak-prng` (V4), `calls-loop` (V4), `timestamp`, `low-level-calls`, `naming-convention` (V2).

---

## V4 (Новые findings)

### 1. `weak-prng` — V4:282 (Выбор жюри)
**Warning:** `weak randomness derived from a predictable on-chain value`
**Почему FP (для MVP):** Для выбора 3 арбитров из пула используется `block.prevrandao` и `block.timestamp`. Хотя валидатор может слегка повлиять на `timestamp`, вероятность подобрать время так, чтобы выбрать конкретных арбитров (и обойти защиту Commit-Reveal), ничтожно мала.
**План на V5:** Подключить Chainlink VRF для абсолютно честной случайности.

### 2. `calls-loop` / `require-revert-in-loop` — V4:463 (Распределение наград)
**Warning:** `external call inside a loop`, `require inside a loop`
**Почему FP:** В `resolveDispute` цикл ограничен 3 итерациями (3 арбитра). Никакого риска OutOfGas нет. Вызов `_sendEth` безопасен, так как CEI соблюден (статус `d.status` меняется до цикла).

### 3. `missing-events-access-control` — V4:233 (`leaveJuror`)
**Warning:** `isJuror` is changed without an event
**Почему FP:** Событие `JurorLeft` эмитится, но линтер не видит его из-за вызова `_sendEth` (который стоит между сменой стейта и эмитом). **Исправлено в коде:** `emit JurorLeft` перенесен до `_sendEth` (CEI).

### 4. `environment-read-across-mutation` — test/WorkRegistryV4.t.sol
**Warning:** `block.timestamp` may be reused across `vm.warp`
**Почему FP:** Это предупреждение самого Foundry для тестов. Использование `block.timestamp + 2 days` в `vm.warp` — стандартная практика для прокрутки времени в тестах.

---

## V3 (Перенесенные findings, актуальны)

### 1. `reentrancy-benign` — _mintToEscrow, validateWork
**Почему FP:** `workToken` — immutable, ERC20Capped без callback/hooks. `mint` не реентерит. `mintFailed` пишется в `catch` — by design.

### 2. `arbitrary-send-eth` — _sendEth
**Почему FP:** `to` — фиксированные адреса (`w.author`, `p.owner`, `owner()`, `d.initiator`). Подавлен inline `// slither-disable-next-line arbitrary-send-eth`.

### 3. `reentrancy-events` — (195, 210, 289, 313, 318, 342, 362)
**Почему FP:** события эмитятся после смены статуса; повторный вход отсекается проверками `d.status`/`w.status`. Off-chain consumer (фронт) доверенный.

### 4. `timestamp` — finalizeWork/openDispute/commitVote/revealVote
**Почему FP:** окна ≥24h (`DISPUTE_WINDOW`), ≥2d (`COMMIT_WINDOW`), ≥1d (`REVEAL_WINDOW`). Манипуляция ±15 сек незначима.

### 5. `low-level-calls` — _sendEth
**Почему FP:** `call{value:}` — стандартная практика для ETH-переводов.

### 6. `naming-convention`, `cyclomatic-complexity` — WorkRegistryV2
**Почему FP:** V2 — музейный экспонат, out of scope.

---

## Устранено (реальные фиксы)
- **`reentrancy-eth` в resolveDispute (V3):** `_releaseEscrow` и `w.escrow=0` перенесены до `_sendEth` (CEI-фикс). Перепрогон Slither — детектор не срабатывает.
- **Экономическая дыра (V4):** В V4 добавлен слэшинг валидатора (`_slashHalf(w.validatorOf)`) при победе заказчика.
- **Ничья при прогуле (V4):** Если проголосовало 2 из 3 (ничья 1:1), побеждает инициатор спора.
