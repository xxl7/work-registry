# WorkRegistry V6.11 — протокол тестирования (Sepolia)

Дата: 2026-12-01 … 2026-12-02
Ветка: `v6-final-audit`
Деплой: registry `0x50121a8d13D3fDc6bb4822Ec8CB7A02477F8dAC3` (V6.11), token `0xAa6ADC0FCF31084D3aaC60E88B35287649844c01` (переиспользован)
Owner: `0x5735b6632E89078A44f70e88233D5430E2a55D61`
RPC: publicnode Sepolia. Solc 0.8.24, optimizer 200, via_ir=true.

## 0. Санити

- `forge test`: **123 passed / 0 failed** (V6-сьют 69; +1 dedicated pause-инвариант)
- `forge build --sizes`: WorkRegistryV6 runtime **21 953 B**, запас EIP-170 **2 623 B**; WorkToken 5 649 B
- Байткод: локальный runtime = on-chain `getCode(0x5012…)` **байт-в-байт** после подстановки immutable-аргументов (токен `0xAa6A…` вшит 3 раза). Расхождений «локальный ↔ on-chain» нет.
- `.env`: `WORK_TOKEN=0xAa6A…` исправлен (был старый `0xBdeF…`).

## 1. Статический анализ

- **Slither 0.11.6** по `src/WorkRegistryV6.sol`: только информационные находки —
  costly-loop (`assignJury`: SSTORE стейков в цикле), cyclomatic `_settleRound`=12,
  low-level-call в `withdraw()` (checks-interactions, nonReentrant), pragma-варнинги OZ.
  **Нет**: reentrancy, weak-prng, arbitrary-send.
  Старый `slither-v6-report.txt` (19.11) — до V6.11, там weak-prng в `openDispute`
  через `block.timestamp/prevrandao` — в текущем коде устранён: жюри выбирается
  из `_seed()` = `blockhash(seedBlock)`, единственный `blockhash` в контракте.
- `forge fmt --check`: расхождения только форматирования (тесты/скрипты) — отдельный коммит.
- **`forge coverage` не выполняется** (ограничение Foundry): контракт требует via_ir,
  coverage его отключает → `stack too deep` даже с `--ir-minimum` и
  `--no-dynamic-test-linking`. Известное ограничение, не баг кода.

## 2. Инварианты (foundry [invariant] runs=1000, depth=100)

- 10 существующих инвариантов: PASS (solvency ETH/WORK, lockedStakes, terminal
  споры, pendingReward-учёт, REP-однократность и пр.).
- **Новый**: `invariant_PauseMatrix` в общем сьюте (fuzz-toggle паузы + probe:
  входящая обязана ревертить; escape не обязан — ловится селектор `EnforcedPause`).
- **Новый dedicated**: `WorkRegistryPauseInvariantTest` — fuzzer бьёт только по
  pause-действиям, первая пауза в `setUp` (анти-вакуум): **100 000 вызовов, 0 нарушений**.

## 3. Fork-тесты против живого Sepolia

`test/fork/ForkSmoke.t.sol` — 4/4 PASS на anvil-fork (блок 12249758):
линковка токена/owner/констант, геттеры `commits/revealed` на живом коде,
**полная pause-матрица через `vm.prank(OWNER)`** (имперсонация, без ключа),
pause только-owner. Найдено и учтено: на `localhost:8545` работает локальный
Erigon mainnet (chain-id 1) — при fork-работе использовать другой порт.

## 4. Read-only on-chain (cast, publicnode)

`paused=false`, `owner`, `workToken=0xAa6A…`, `disputeCount=0`, codeSize=21953,
`commits(0,x)=0x0`, `revealed(0,x)=false`, `JUROR_STAKE=0.5e18`, `MIN_JURY_REP=50`,
MINTER_ROLE никем не удерживается (registry минтит не через токен — by design).

## 5. E2E полный жизненный цикл (на форке, имперсонация)

Цепочка: `queueRepGrant`×5 (2 дня таймлок) → `executeRepGrant`×5 →
`registerProject(100 WORK, 0.001 ETH, 200 bps)` (escrow пулится сам) →
`addValidator`×2 → `becomeJuror`×3 (0.5 ETH) → `submitWork` →
`validateWork`×2 (кворум) → `openDispute` (депозит 0.5 ETH) → +5 блоков →
`assignJury` → `commitVote`×3 (хэш считан по формуле фронта — **совпал** с
`commits()`) → warp → `revealVote`×2 (третий молчит) → `resolveDispute`
(RESOLVED_PENDING_APPEAL) → +2 дня → `finalizeDispute` (RESOLVED_AUTHOR).

Итог: автору **98 WORK** (100 − 2% fee), fee 2 WORK протоколу,
явившимся жюри по 0.025 ETH, неявившийся исключён из пула,
**баланс реестра 102 WORK = totalTokenObligations 102** (exact solvency).

## 6. Pause on-chain (живой owner)

Владелец `0x5735…` реальными ключом и RPC:
`pause()` tx `0x5ef446…` (селектор 0x8456cb59) success →
`unpause()` tx `0xe2b39d…` (0x3f4ba83a) success → `paused()=false` (проверено независимо).

## 7. Фронт (MetaMask, live)

`python -m http.server 8080` из корня репо (иначе 404). Заголовок V6.11,
Connect Wallet работает (owner `0x5735…`), owner-панель с pause/unpause,
бейдж паузы через UI — работает. Консоль без ошибок. Косметика на потом:
стейк показывать в ETH, а не wei; дублируется «REP < 50».
Внимание: старый фронт V6.10.1 лежит в другой папке — не путать (тот смотрит
на старый реестр `0x755f…`).

## 8. Верификация Etherscan

- Registry `0x5012…`: **Verified** (`forge verify-contract`, без конструктор-аргов)
- Token `0xAa6A…`: **Verified** (constructor: admin=`0x5735…`, vesting=`0x5293…87A6`)
- Ссылки: `/address/0x5012…dAC3#code`, `/address/0xAa6A…4c01#code`

## Среда / гигиена

- Порты: `:8545` — локальный Erigon mainnet (не трогать при fork-тестах);
  наши форки — `:8546+`.
- `.env` в git не попадает (gitignore); `etherscan_key.txt` временный — удалён.
- Коммиты сессии: `0ef093f` (V6.11 контракт+тесты), `1250a42` (фронт),
  `593a73c` (deploy log + slither), `b8d59aa` (fork-smoke).

## TODO перед mainnet (вне скоупа Sepolia-этапа)

1. Owner EOA → **Safe + Timelock** (сейчас owner-функции с EOA напрямую).
2. VRF: `_seed()` virtual уже готов под override — при переходе наследовать
   `SeedVRFRegistry` и деплоить с VRF-coordinator.
3. UUPS-прокси — осознанно отложен.
4. `forge fmt` отдельным коммитом; slither-отчёт перегенерировать перед аудит-снапшотом.
