# Slither False Positives — WorkRegistryV3

Дата: 14.11.2026
Slither: 0.11.6
Команда: `python -m slither . --filter-paths "lib|test|script"`

## Сводка
- High/Critical: 0
- Medium: reentrancy-benign (FP) — reentrancy-eth устранён CEI-перестановкой
- Low/Info: timestamp, low-level-calls, naming-convention (V2), cyclomatic (V2)

## Детали

### reentrancy-benign — _mintToEscrow (V3:327-335), validateWork (V3:199-201)
**Почему FP:** `workToken` — immutable, ERC20Capped без callback/hooks.
`mint` не реентерит. `mintFailed` пишется в `catch` — by design.

### arbitrary-send-eth — _sendEth (V3:364-369)
**Почему FP:** `to` — фиксированные адреса (`w.author`, `p.owner`, `owner()`, `d.initiator`).
Подавлен inline `// slither-disable-next-line arbitrary-send-eth`.

### reentrancy-events ×7 — V3 (195, 210, 289, 313, 318, 342, 362)
**Почему FP:** события эмитятся после смены статуса; повторный вход отсекается
проверками `d.status`/`w.status`. Off-chain consumer (фронт) доверенный.

### timestamp ×5 — finalizeWork/openDispute/voteOnDispute/resolveDispute
**Почему FP:** окна ≥24h (`DISPUTE_WINDOW`), ≥3d (`VOTING_WINDOW`).
Манипуляция ±15 сек незначима.

### low-level-calls — _sendEth
**Почему FP:** `call{value:}` — стандартная практика для ETH-переводов.

### naming-convention, cyclomatic-complexity — WorkRegistryV2
**Почему FP:** V2 — музейный экспонат, out of scope.

## Устранено (не FP, реальный фикс)
- reentrancy-eth в resolveDispute: `_releaseEscrow` и `w.escrow=0` перенесены
  до `_sendEth` (CEI). Перепрогон Slither — детектор не срабатывает.
