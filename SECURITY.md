# Security Policy — WorkRegistry V7

> **Статус: V7 разрешена только для testnet. Mainnet не одобрен.**
> Контракты не проходили независимый аудит. Токен и награды на testnet
> не имеют реальной стоимости. Любой mainnet-деплой требует выполнения
> гейтов из раздела 8.

- Дата: 12.12.2026
- Версия: **V6.12** (продуктовое имя V7)
- Контракты: `src/WorkRegistryV6.sol` (продуктовое имя V7),
  `src/SeedVRFRegistry.sol` (наследник с Chainlink VRF v2.5, для mainnet),
  `src/WorkToken.sol`
- Архивные деплои: `0x755f709d…36528` — V6.10.1, **АРХИВ** (owner EOA,
  не используется, 15.12.2026); `0x50121a8d…dAC3` — V6.11, virgin/архив.
- Тесты: `test/WorkRegistryV6.t.sol`, `test/invariant/WorkRegistryInvariants.t.sol`
- Инструменты: Foundry (unit / fuzz / invariant), Slither, ручной review
- Смежные документы: `audit/false-positives.md`

---

## Шпора (V6.10)

- **Кворум валидаторов (S-2):** `validateWork(approve=true)` требует
  `VALIDATOR_QUORUM = 2` независимых подписей (`validatorApprovals`,
  `approvalCount`); 1 подпись ⇒ работа остаётся `PENDING`; 2 ⇒
  `APPROVED_PENDING`. Отклонение — 1 подпись. Валидатор может отозвать СВОЮ
  подпись `revokeValidatorApproval` (self-revoke, V6.10.1) — это закрывает
  зависание `PENDING` при 1 из 2; `PENDING_WORK_TIMEOUT`/`cancelPendingWork`
  остаются fallback для автора.
- **Апелляции (S-3):** `JUROR_STAKE = 0.5 ETH`, `JUROR_REWARD_BPS = 1000`.
  `resolveDispute` ⇒ `RESOLVED_PENDING_APPEAL`; `appeal` (проигравшая сторона,
  взнос `baseDeposit * 2^(round+1)`, жюри **3 → 5 → 7**, новый
  seed/commit/reveal, `MAX_APPEALS = 2`, `APPEAL_WINDOW = 2 days`);
  `finalizeDispute` ⇒ терминальные выплаты. Сценарий теста:
  `test_AppealRaisesJuryAndBreakeven` (нужно ≥ 7 eligible арбитров в пуле).
- **Расклад депозита:** решённая инстанция — 10% жюри, 50% победителю
  (`winnerShare`), 40% `protocolCut` = **20% победителю + 20% казне** (owner),
  без сжигания. Нерешённые исходы (CANCELLED: неявка/ничья, V6.12) —
  `protocolCut` (40%) **целиком казне**, слэш неявившихся сжигается
  (см. S-3). `disputeBreakeven` = 80% депозита × число инстанций (×1/×2/×3).
- **Вывод токенов (S-9):** `withdrawToken` использует `_pushExact`: при
  fee-on-transfer реверт `TokenTransferShortfall`, обязательство сохраняется.
- **Гейты mainnet:** S-1 (VRF вместо `blockhash`), S-11 (апгрейд/proxy) —
  V8; внешний арбитраж (Kleros/UMA), price feed — V7.
## Mainnet-гейты (S-1, S-11) — постоянный чек-лист

### S-1: VRF (Chainlink) — защита от манипуляции выбором жюри
- **Статус (V6.12):** testnet — blockhash, **S-1 GATE** (принято для testnet).
  Для **V7 (mainnet)** реализован `src/SeedVRFRegistry.sol` — наследник
  `WorkRegistryV6` с Chainlink VRF v2.5, там **S-1 MITIGATED**.
- **Что:** `assignJury` использует `blockhash(seedBlock)`. Продюсер блока/
  секвенсор может влиять на энтропию. На L2 окно 240 блоков (~8 мин) —
  риск истечения seed.
- **Готовое решение (SeedVRFRegistry, live на Sepolia):** запрос
  `ensureVrfSeed(did)` (permissionless, отдельной транзакцией), колбэк
  координатора `rawFulfillRandomWords`, политика: слово актуального раунда →
  seed; запрос в полёте/не сделан → `PendingVrfSeed` (реверт assignJury);
  неудача запроса → фоллбэк blockhash как в базовом V6 (окно SeedExpired
  даёт cancel → переоткрытие). Апелляция инвалидирует старое слово через
  `vrfRoundOf`. Live-конфигурация подтверждена: координатор
  `0x9DdfaCa8…68B1B`, subId `0xfc4314d3…abe5`, callbackGas 1.5M,
  LINK-подписка исполняет запросы за минуты (смоук 10–12.12).
- **Проверять перед каждым mainnet-деплоем:** деплоить `SeedVRFRegistry`
  (не базовый V6), consumer добавлен в подписку, LINK-баланс > 0
  (native-only подписки оракул молча скипает — урок 10.12), фоллбэк
  blockhash НЕ удалять (страхует осушение подписки между запросом и
  исполнением).

### S-11: Proxy (UUPS/Transparent) — защита от багов при обновлении
- **Статус:** GATE для mainnet. На testnet — immutable (принято).
- **Что:** `WorkRegistryV6` не proxy. Баг → новый деплой + миграция
  состояния (проекты, работы, деньги, rep) + просьба пользователям
  перейти на новый адрес. Дорого, риск ошибки при переносе.
- **Фикс для mainnet:** UUPS или Transparent proxy (OpenZeppelin).
  Пользователи обращаются к одному адресу, логика обновляется через
  `upgradeTo`. Требует аккуратной раскладки storage-слотов (иначе
  перезапись денег), admin = Safe + Timelock.
- **Проверять перед каждым mainnet-деплоем:** proxy или immutable?
  Если immutable — зафиксировать план миграции/экстренной остановки
  (runbook) и возможность пользователям вывести средства.
---

## 1. Область действия

В scope:

- `WorkRegistryV6` — проекты, работы, репутация, пул арбитров, споры,
  commit-reveal голосование, pull-выплаты ETH и ERC20.
- `WorkToken` — ERC20Capped (`MAX_SUPPLY = 100 000 000 WORK`),
  `MINTER_ROLE`, founder allocation `10 000 000 WORK` на vesting.

Вне scope:

- фронтенд, indexer, keeper-боты, RPC, кошельки;
- юридическая природа токена и наград;
- экономическая стоимость WORK на любом рынке;
- сторонние токены, кроме `WorkToken` (см. S-9).

---

## 2. Модель доверия и привилегии

### 2.1. Owner реестра (`Ownable2Step`)

Owner — единственная привилегированная роль в `WorkRegistryV6`.

Что может owner:

| Действие | Ограничение |
|---|---|
| `queueRepGrant(user, amount)` | таймлок `REP_GRANT_DELAY = 2 days`; при активной очереди ревертит `PendingRepGrantExists` (сначала `cancelRepGrant`) |
| `cancelRepGrant(user)` | мгновенно |
| `executeRepGrant(user)` | permissionless после eta; начисляет `rep += amount` |
| получать комиссии за работы (`fee`) | через `pendingTokenWithdrawals`; `unallocated` и слэши неявившихся арбитров идут победителю спора, не owner (F-2/F-14) |

Что owner **не** может:

- выбрать состав жюри (жюри выбирается по blockhash и исключает owner);
- забрать `pendingWithdrawals` / `pendingTokenWithdrawals` пользователей;
- получить escrow проигравшей стороны: при победе валидатора escrow
  возвращается в `project.rewardEscrow` либо владельцу проекта (см. 3.2);
- отказаться от ownership (`renounceOwnership` всегда ревертит);
- заминтить токены напрямую: реестр вообще не минтит WORK, награды —
  эскроу владельца проекта (см. 3.2);
- изменить константы (они `constant`).

Риск: компрометация ключа owner позволяет через 2 дня выдать rep
произвольным адресам, сделать их валидаторами/арбитрами и направить
протокольные доходы себе. Прямая кража пользовательских балансов
невозможна, но доверие к owner высокое.

**Testnet:** допустим EOA.
**Mainnet (gate):** Safe ≥ 3/5 + Timelock ≥ 48h, отдельные proposer/executor,
мониторинг `RepGrantQueued` и `RepGranted`.

### 2.2. Администратор токена
`WorkToken` использует `AccessControlDefaultAdminRules`:
- `DEFAULT_ADMIN_ROLE` — у `initialAdmin` (Safe), двухэтапная передача
  с timelock 3 дня.
- `MINTER_ROLE` — **не выдаётся автоматически** (L-1); реестру не выдаётся
  (эскроу-модель, S-2). Founder allocation 10M минтится в конструкторе
  внутренним `_mint` и **не требует** `MINTER_ROLE`.

**Testnet (принято):** `MINTER_ROLE` можно вообще не выдавать (рекомендуется,
деплой-скрипт так и делает). Допустим явный `grantRole(MINTER_ROLE, …)`
Safe/деплоеру только для тестовых минтов в пределах `totalMinted <= MAX_SUPPLY`
(M-1).

**Mainnet (GATE):** `MINTER_ROLE` должен быть **отозван у всех** после
founder allocation (эскроу-модель S-2 не требует минта наград). Проверять
перед каждым mainnet-деплоем:
`token.hasRole(MINTER_ROLE, deployer) == false` и
`token.hasRole(MINTER_ROLE, safe) == false` (если минт не нужен).
Будущая эмиссия — только Safe + Timelock + публичное решение, с явным
`grantRole` и последующим `revokeRole`.

`WorkToken` использует `AccessControlDefaultAdminRules` (OZ v5):

- `DEFAULT_ADMIN_ROLE` — у `initialAdmin` из конструктора; передаётся только
  двухэтапно (`beginDefaultAdminTransfer` → `acceptDefaultAdminTransfer`) с
  timelock `ADMIN_TRANSFER_DELAY = 3 days`;
- `MINTER_ROLE` — **не выдаётся автоматически**, только явным
  `grantRole(MINTER_ROLE, ...)` от `DEFAULT_ADMIN_ROLE`; реестру **не
  выдаётся**, потому что награды финансируются эскроу, а не минтом;
- эмиссия ограничена по кумулятиву: `mint` проверяет
  `totalMinted + amount <= MAX_SUPPLY` (M-1), где `totalMinted` включает
  founder-аллокацию и **не** уменьшается при `burn`; `ERC20Capped` оставлен
  как defense-in-depth;
- founder allocation 10M заминчена в `VestingWallet` на 12 месяцев.

**Testnet:** допустимо.
**Mainnet (gate):** `initialAdmin` = Safe/Timelock; `MINTER_ROLE` отозван у
деплоера сразу после деплоя (минт не нужен никому), либо оставлен только под
мультисиг для будущих решений об эмиссии.

### 2.3. Владелец проекта

Любой адрес может создать проект (`registerProject`), но регистрация
требует эскроу награды: `reward` WORK списывается с владельца проекта
через `safeTransferFrom` (нужен предварительный `approve`). Владелец проекта:

- задаёт `MIN_REWARD = 1 ether ≤ reward ≤ 1000 WORK`, `depositAmount`,
  `feeBps ≤ 2%`;
- финансирует награды: `registerProject` и `topUpRewardEscrow`;
- при деактивации проекта получает остаток эскроу через
  `pendingTokenWithdrawals` (pull);
- включает/выключает проект: включение требует `rewardEscrow ≥ reward`
  (`InsufficientRewardEscrow`); выключение запрещено при
  `pendingRewardByProject > 0` (`PendingRewardOutstanding`), при открытом
  споре (`OpenDisputeOutstanding`) и пока не истекло окно спора по
  отклонённой работе (`projectLastRejectWindowEnd`, `DisputeWindowOpen`);
- добавляет/удаляет валидаторов (валидатору нужен `rep ≥ 100`); изменять
  список валидаторов нельзя, пока по проекту есть открытый спор
  (`OpenDisputeOutstanding`);
- может открыть спор на одобренную работу в течение `DISPUTE_WINDOW = 24h`.

Автор работы, зависшей в `PENDING`, может вернуть депозит через
`cancelPendingWork`, если проект деактивирован или истёк
`PENDING_WORK_TIMEOUT = 7 days`; работа переходит в неспоримое состояние
`CANCELLED`.

### 2.4. Валидаторы

Валидатор проекта одобряет или отклоняет работу. Одобрение одного
валидатора достаточно: кворума нет. Одобрение **списывает** `reward` из
эскроу проекта (`project.rewardEscrow`); минта нет. Если эскроу меньше
награды, `validateWork(approve)` ревертит `InsufficientRewardEscrow` —
проект обязан пополнить резерв. `validateWork` требует актуальной
репутации: `rep[msg.sender] ≥ VALIDATOR_REP`, поэтому слэшнутый валидатор
не сможет валидировать до восстановления rep. Валидатор не имеет денежного
стейка; его риск ограничен репутацией (при проигрыше спора срезается
половина rep). Approval-rep начисляется не при `validateWork`, а при
`finalizeWork`/разрешении спора, поэтому отменённая или переоткрытая
работа не даёт rep. Спор на `REJECTED`-работу, которую автор выигрывает,
слэшит валидатора и **не** начисляет ему `+1 rep`.

### 2.5. Permissionless-вызовы

Любой может вызвать:

- `assignJury(disputeId)` после созревания seed-блока;
- `commitVote` / `revealVote` — только выбранные арбитры;
- `resolveDispute`, `cancelDispute` — после дедлайнов;
- `cancelPendingWork` — только автор зависшей `PENDING`-работы (после
  таймаута или при неактивном проекте);
- `claimReward` — для отложенной награды после пополнения эскроу;
- `executeRepGrant` — после eta;
- `withdraw` / `withdrawToken` — только свои балансы.

---

## 3. Денежные потоки и учёт

### 3.1. ETH

- `submitWork` принимает `depositAmount` проекта; при approve/reject депозит
  возвращается автору через `pendingWithdrawals`; зависшую `PENDING`-работу
  автор может вернуть через `cancelPendingWork` (см. 2.3).
- `openDispute` принимает депозит спора (0.5% награды, min 0.01, max 5 ETH).
- При разрешении спора: `winnerHalf` (50%) — победителю, `jurorPool` (50%) —
  арбитрам, раскрывшим голос **за победившую сторону**; неявившиеся арбитры
  слэшатся, и их стейк вместе с нераспределённым остатком (`unallocated`)
  уходит **победившей стороне**, не `owner` (F-2); раскрывшие за меньшинство
  награду не получают (но и стейк не теряют).
- F-14/A-3: экономический победитель (`winner`) — `author` при победе
  автора, владелец проекта при победе валидатора на `APPROVED_PENDING`
  (инициатор спора), иначе отклонивший валидатор; именно `winner` получает
  `unallocated` и слэш неявившихся (передаётся в `_settleJury`).
- При нерешённых исходах (V6.12) спор завершается `CANCELLED`, работа
  возвращается в `priorStatus`, окно спора продлевается. Расклад по коду
  `resolveDispute`:
  - **неявка жюри (`totalVotes < 2`):** `winnerHalf` сжигается (`burnedEth`),
    `protocolCut` (40% депозита) — казне (`owner`), `unallocated`
    (нераспределённый `jurorPool`, при нуле reveal — весь 10%) — инициатору;
  - **ничья 1-1:** `winnerHalf` — инициатору, `unallocated` (остаток
    `jurorPool` после равных долей раскрывшимся) сжигается, `protocolCut`
    (40%) — казне;
  - в обоих случаях слэш неявившихся арбитров (весь стейк) — в `burnedEth`,
    раскрывшиеся арбитры получают равную долю `jurorPool`.
- F-16/A-5: это изменение экономики (ранее в этих ветках слэш/нераспределённые
  средства шли инициатору с cap или сжигались, а `protocolCut` не взимался):
  теперь `protocolCut` идёт казне, спор не бесплатен и при неявке
  (`burnedEth += winnerHalf`). `burnedEth` остаётся на контракте, но не
  входит в `pendingWithdrawals` и не может быть выведен.
- F-13/A-2: `leaveJuror` запрещён в коротком окне `SEED_DELAY + 1` блок,
  пока есть открытый спор (`lastSeedBlock`, `openDisputeCount`): арбитр не
  может покинуть пул между `openDispute` и `assignJury`.
- Все ETH-выплаты — pull: `pendingWithdrawals[user]`, вывод через `withdraw()`.
- F-17/A-7: `receive()` удалён — прямые ETH-переводы ревертят (лучше, чем
  запирать средства без учёта); `withdraw` выдаёт только `pendingWithdrawals`.

### 3.2. Токены WORK

- Награда **не минтится**: владелец проекта вносит её в эскроу при
  `registerProject` (и может пополнить через `topUpRewardEscrow`).
  Владелец платит за награду заранее и теряет эти средства при выплате.
  F-15/A-4: `reward ≥ MIN_REWARD = 1 ether` (иначе `RewardTooLow`) и
  `reward ≤ MAX_REWARD`; enum `ValidationMode` и поле `mode` удалены.
- `validateWork(approve)` списывает `reward` из `project.rewardEscrow` и
  резервирует его в `work.escrow`; минта нет, `totalSupply` не растёт.
  Повторное включение проекта (`setProjectActive(true)`) требует
  `rewardEscrow ≥ reward`, иначе `InsufficientRewardEscrow`.
- После окна спора `finalizeWork` → `_releaseEscrow` (автору `reward - fee`,
  owner `fee`).
- При победе валидатора в споре escrow **не** уходит протоколу: он
  возвращается в `project.rewardEscrow` (`RewardEscrowReturned`). Проект, по
  которому решается спор, всегда активен (деактивация запрещена при
  `openDisputesByProject > 0`), поэтому недостижимая `!p.active`-ветка удалена
  (F-4). Протокол не получает escrow проигравшей стороны.
- F-14/A-3: при победе валидатора на `APPROVED_PENDING` экономический
  победитель — владелец проекта: он получает `unallocated` и слэш
  неявившихся, а одобривший (ошибочно) валидатор слэшится по rep и ETH не
  получает.
- F-18/R5-4: при победе валидатора на `REJECTED` экономический победитель —
  отклонивший валидатор (`winner = w.validatorOf`). `winnerHalf` теперь
  начисляется ему (`_credit(winner, winnerHalf)`), симметрично F-14, а не
  владельцу проекта; `unallocated` и слэш неявившихся также идут `winner`.
  Владелец проекта ETH не получает.
- При нехватке эскроу в споре награда не теряется: `pendingReward`,
  `claimReward()` (permissionless, средства всегда автору) после
  `topUpRewardEscrow`. Отложенная сумма учитывается в `totalTokenObligations`
  через счётчик `deferredObligations` (F-3): `balanceOf + deferredObligations`
  обязано покрывать `totalTokenObligations`.
- `claimReward` запрещён, пока по проекту есть открытый спор
  (`openDisputesByProject > 0`, F-10/N-3): иначе выплата отложенной награды
  могла бы израсходовать `rewardEscrow`, зарезервированный под другую работу.
  После разрешения спора claim снова доступен.
- При деактивации проекта остаток `rewardEscrow` возвращается владельцу
  через `pendingTokenWithdrawals`.
- Ранняя отмена спора (F-6/TM-3): если после фильтра `assignJury`
  подходящих арбитров меньше `JURY_SIZE`, `cancelDispute` разрешён сразу
  после зрелости seed-блока, не дожидаясь `SEED_WINDOW`.
- Терминальное решение по `REJECTED`-работе сбрасывает
  `projectLastRejectWindowEnd` (F-7/TM-4), если это окно последнее по
  проекту; более поздняя отклонённая работа сохраняет право на спор и
  защиту от деактивации.
- Окно оспаривания после `cancelDispute` продлевается только один раз на
  `workId` (F-8/TM-1, флаг `windowExtended`); повторная отмена возвращает
  депозит, но окно не двигает.
- Все токен-выплаты — pull: `pendingTokenWithdrawals[user]`, `withdrawToken()`.

### 3.3. Нехватка эскроу

- `validateWork(approve)` ревертит `InsufficientRewardEscrow`, если
  `project.rewardEscrow < reward`: одобрение не проходит, состояние работы
  не меняется.
- В спорах нехватка эскроу не блокирует решение: `resolveDispute` закрывает
  спор, разблокирует стейки арбитров и фиксирует награду в `pendingReward`.
- `claimReward` идемпотентен: при повторной нехватке ревертит, не теряя
  `pendingReward`; после пополнения выплачивает ровно один раз.

Это покрыто fuzz-тестом `testFuzz_ResolveDisputeNeverRevertsOnEscrowShortfall`
(режимы: полный эскроу, пустой, частичный, пустой + пополнение).

---

## 4. Ключевые риски

Легенда статуса:

- **ACCEPTED (testnet)** — сознательно принято для testnet, mainnet-гейт.
- **MITIGATED** — есть техническая защита, риск снижен.
- **GATE** — блокирует mainnet до устранения/пересмотра.

### S-1. Случайность: blockhash вместо VRF — GATE

Жюри выбирается по `blockhash(seedBlock)`, где
`seedBlock = block.number + SEED_DELAY` (5 блоков), а вызвать
`assignJury` можно только в окне `SEED_WINDOW = 240` блоков.

Проблемы:

- blockhash предсказуем/управляем для продюсера блока: на L1 валидатор
  может пожертвовать своим блоком, на L2 sequencer может влиять на
  порядок/содержимое и цензурировать;
- состав жюри становится публичным сразу после `assignJury`; до дедлайна
  коммитов (2 дня) остаётся окно для подкупа/давления;
- на L2 с блоками ~2s окно 240 блоков — это ~8 минут. Если keeper не
  успел, спор можно только отменить (`cancelDispute`) и открыть заново;
- reorg может изменить seed-блок (см. S-10).

Что уже сделано: задержка seed, commit-reveal голосование, исключение
стейкхолдеров, ограничение пула, отмена при пропущенном окне, запрет
`addValidator`/`removeValidator` при открытом споре, а также `jurorJoinedBlock`:
в `assignJury` участвуют только арбитры, вступившие в пул строго до блока
`openDispute` (`jurorJoinedBlock < seedBlock - SEED_DELAY`), поэтому
post-seed sybil-арбитры не могут перебирать состав жюри. F-13/A-2:
`leaveJuror` дополнительно запрещён в коротком окне `SEED_DELAY + 1` блок,
пока есть открытый спор, поэтому арбитр не может выйти из пула между
`openDispute` и `assignJury`.

**Решение (V6.12):** для testnet (V6.12, базовый `WorkRegistryV6`) blockhash
**принят** — S-1 GATE. Для **V7 (mainnet)** — деплой `SeedVRFRegistry`
(Chainlink VRF v2.5, реализован и отлажен live на Sepolia), статус
**S-1 MITIGATED**: слово от координатора, `assignJury` в окне
`SEED_WINDOW` по зафиксированному слову; grinding закрыт `jurorJoinedBlock`
(в жюри только арбитры, вступившие до `openDispute`) и блокировкой
`leaveJuror` на время свежего seed'а открытого спора, поэтому окно между
получением слова и `assignJury` не даёт перебрать состав жюри. Фоллбэк
blockhash сохраняется как деградация (SeedExpired → cancel → переоткрытие,
средства не зависают). Атомарность «слово → жюри» обеспечивается окном
`SEED_WINDOW`, а не колбэком: состав жюри собирается из пула,
зафиксированного фильтром eligibility на момент `assignJury`.

R5-3 (F-13, глобальный `lastSeedBlock`): `leaveJuror` блокируется глобально,
если есть **любой** открытый спор и его seed «свежий» — это упрощает учёт, но
означает, что один открытый спор временно запрещает выход из пула всем
арбитрам. Для testnet это принятый trade-off (окно `SEED_DELAY + 1` блок).
**Mainnet — Gate (V7):** заменить на per-dispute учёт либо cap
`unassignedDisputes`, чтобы чужой спор не блокировал выход.

### S-2. Инфляция наград и доверие к валидатору — MITIGATED

**Было:** награда минтилась реестром при одобрении, поэтому владелец
проекта не рисковал своими средствами, а сговорившийся валидатор мог
бесконечно выпускать WORK.

**Стало (п.8A):** награда — эскроу владельца проекта в WORK.

- `registerProject` списывает `reward` с владельца проекта
  (`safeTransferFrom`, нужен `approve`), проект получает
  `rewardEscrow = reward`.
- `validateWork(approve)` не минтит, а списывает `reward` из
  `project.rewardEscrow`; при нехватке — `InsufficientRewardEscrow`.
- `topUpRewardEscrow` пополняет резерв; при деактивации остаток
  возвращается владельцу через pull.
- Если по проекту есть отложенная награда (`pendingReward`), деактивация
  ревертит `PendingRewardOutstanding`: владелец не может забрать остаток
  эскроу, пока автор не получит награду через `claimReward`.
- `totalSupply` не растёт от выплат: инфляция наград устранена; `totalMinted`
  остаётся исторической метрикой и равен 0.

Следствия:

- сговор «проект + валидатор» больше не создаёт новые токены: максимум,
  что можно сделать, — распределить уже внесённый эскроу проекта;
- владелец проекта теперь теряет реальные WORK при каждом одобрении,
  поэтому у него есть прямой стимул оспаривать сомнительные работы;
- один валидатор больше не может одобрить работу в одиночку: `validateWork`
  (approve) требует кворум `VALIDATOR_QUORUM = 2` независимых подписей
  (`validatorApprovals`); при 1 подписи работа остаётся `PENDING`.
  Отклонение (`approve = false`) — 1 подпись (быстрее). Валидатор может
  self-revoke своей подписи `revokeValidatorApproval` (пока работа `PENDING`);
  если подписей не осталось, `w.validatorOf` сбрасывается, поэтому rep за
  одобрение не уйдёт «пустому» валидатору. Автор — отменить по таймауту
  `cancelPendingWork`. V6.10.1, см. S-6;
- F-15/A-4: `reward` ограничен снизу `MIN_REWARD = 1 ether` (иначе
  `RewardTooLow`); `depositAmount` может быть 0, число проектов
  неограниченно. Фиксированный порог 1 ether — анти-спам для testnet; для
  mainnet такой выбор — **NO-GO** (нужен экономически обоснованный
  anti-spam/стейкинг, см. гейты ниже).

**Остаточный риск (переформулирован после п.9):** если эскроу проекта уже
исчерпан, отложенная награда (`pendingReward`) не имеет выделенного
бэкинга. Деактивация с таким обязательством запрещена
(`PendingRewardOutstanding`), поэтому владелец не может забрать остаток
эскроу, не погасив награду; но контракт не принуждает владельца к
пополнению. Нужен экономический стимул/арбитраж и мониторинг
`pendingRewardByProject`.

**Testnet:** MITIGATED. Эскроу убирает инфляцию и выравнивает стимулы;
кворум валидаторов 2 из N (V6.10) закрывает одиночное одобрение, но не
заменяет экономически обоснованный anti-spam.
**Mainnet — Gate (остаточный):** модель онбординга/стейкинга валидаторов
(расширение кворума до M из N), optimistic-челлендж, anti-spam для
`registerProject`/`submitWork`, политика пополнения эскроу. Пороги
`MIN_REWARD = 1 ether` и `MIN_DEPOSIT = 0.0001 ETH` (A-4) — **NO-GO для
mainnet**: константы testnet-уровня.
S-1 (случайность жюри, VRF) и S-11 (апгрейд/proxy) остаются гейтами mainnet
и выносятся в V7/V8.

### S-3. Подкуп и сговор жюри, апелляции — MITIGATED (testnet)

Жюри по инстанциям: 3 арбитра (инстанция 0), 5 (инстанция 1), 7 (инстанция 2);
`MAX_APPEALS = 2`, окно апелляции `APPEAL_WINDOW = 2 days`. Апеллировать
может **только `d.loser`** — сторона, проигравшая решённую инстанцию
(автор при победе валидатора, валидатор/владелец проекта при победе автора);
любой другой адрес ревертит `NotAuthorOrOwner`. При `d.loser == address(0)`
(нерешённые исходы: неявка/ничья — статус `CANCELLED`, `loser` не
устанавливается) апелляция невозможна в принципе — вызов ревертит, что
закрывает апелляцию «кого угодно». Проигравшая инстанцию сторона вносит
`baseDeposit * 2^(round+1)`
(2x, затем 4x); жюри пересоздаётся (новый seed/commit/reveal), голосование
повторяется. `resolveDispute` фиксирует статус `RESOLVED_PENDING_APPEAL`,
окончательные выплаты делает `finalizeDispute` (после окна апелляции или
исчерпания инстанций). Депозит спора — 0.5% награды; `JUROR_STAKE = 0.5 ETH`.

Расклад депозита инстанции (`disputeEconomics` возвращает `deposit`,
`jurorPool`, `jurorPayout`):

```
deposit     = clamp(0.5% * reward, 0.01 ETH, 5 ETH)
jurorPool   = deposit * JUROR_REWARD_BPS / 10_000 = deposit / 10   (10%)
winnerShare = deposit * WINNER_SHARE_BPS / 10_000 = deposit / 2    (50%)
protocolCut = deposit - jurorPool - winnerShare   = 40%
              решённая инстанция: 20% победителю + 20% казне (owner), без
              сжигания (V6.10); CANCELLED (неявка/ничья, V6.12): 40% целиком
              казне (owner), см. ниже
```

**Нерешённые исходы (V6.12, статус CANCELLED) — изменение экономики** (ранее
эти ветки сжигали/возвращали средства по схеме F-9/F-16 со слэшем, а
`protocolCut` в них не взимался; теперь `protocolCut` идёт казне):

- **неявка жюри (`totalVotes < 2`):** `winnerHalf` сжигается (`burnedEth`),
  `protocolCut` (40% депозита) — казне (`owner` реестра), `unallocated`
  (нераспределённый `jurorPool`; при нуле reveal — весь 10%) — инициатору.
  Слэш неявившихся арбитров (весь стейк) — в `burnedEth`.
- **ничья 1-1:** `winnerHalf` — инициатору, `unallocated` (остаток
  `jurorPool` после равных долей раскрывшимся) сжигается, `protocolCut`
  (40%) — казне. Слэш неявившихся — в `burnedEth`.

В обоих случаях спор не бесплатен: при неявке инициатор теряет `winnerHalf`
(50% депозита сжигается), при ничьей — `unallocated` сжигается.

Раскрывшие за большинство делят `jurorPool`; **меньшинство (раскрывшие против
большинства) теряет весь стейк** в `burnedEth`; неявившийся арбитр также
слэшится (в пользу победившей стороны). Победившая сторона получает
`winnerShare + protocolCut/2` (= 70% депозита) + нераспределённый `jurorPool`
+ слэш неявившихся, накопленные по всем решённым инстанциям. В `burnedEth`
уходит только слэш — `protocolCut` больше не сжигается.

**Порог подкупа `disputeBreakeven(projectId) → bribeCost`:**

```
effWinnerShare = winnerShare + protocolCut / 2 = 70% депозита
perInstance    = jurorPool + effWinnerShare     = 80% депозита
bribeCost      = perInstance * (MAX_APPEALS + 1)
```

Апелляции множат порог по числу инстанций: 0 инстанций = 1x, 1 апелляция =
2x, 2 апелляции = 3x. Значения для reward **1 / 10 / 100 / 1000 ETH**:
**`0.024 / 0.12 / 1.2 / 12 ETH`**. **Апелляции повышают `bribeCost` в 2-3 раза,
но не закрывают подкуп полностью**: при `reward` выше `bribeCost` подкуп
экономически выгоден. Кворум валидаторов (S-2) на цену подкупа жюри не
влияет. Дополнительно: жюри публично после `assignJury` (2 дня на контакт),
но `JUROR_STAKE = 0.5 ETH` для крупных наград мал.

**Допущение (E-3):** `reward` в WORK, депозит и стейк в ETH; формулы валидны
только при `1 WORK == 1 ETH`. При реальном курсе порог выгодности подкупа
равен `bribeCost / price(WORK)`, поэтому контракт не может служить оракулом.
В V7 для корректной экономики спора требуется внешний price feed (или
деноминация награды/депозита в одной валюте); на тонком рынке WORK курс
манипулируем, что сдвигает порог выгодности подкупа.

**Testnet:** принято (апелляции повышают стоимость подкупа).
**Mainnet — Gate:** внешний арбитраж (Kleros/UMA), Chainlink VRF,
увеличенный `JUROR_STAKE`, большее число инстанций, price feed (E-3).

### S-4. Экономика депозита и cap 5 ETH — ACCEPTED (testnet)

`deposit = clamp(0.5% * reward, 0.01 ETH, 5 ETH)`.

- при `reward = 1000 ETH` депозит ровно 5 ETH — cap не ломает пропорцию
  внутри разрешённого диапазона (это решение A, п.1);
- при малых наградах (`reward < 2 ETH`) срабатывает min 0.01 ETH, то есть
  депозит может превышать 0.5% и быть дорогим для мелких споров;
- депозит распределяется: 10% — жюри инстанции, 50% — победившей стороне,
  40% — сжигается (`protocolCut`); при отмене/недоборе/ничьей инициатору —
  нераспределённый `jurorPool`, остальное сжигается;
- размер депозита не compensates газ и не защищает от griefing-споров
  при дешёвых наградах.

**Testnet:** принято.
**Mainnet — Gate:** пересмотреть min/max и формулу после экономического
моделирования; рассмотреть возврат депозита при отмене.

### S-5. Централизация owner — ACCEPTED (testnet); перезапись очереди rep — RESOLVED

- owner получает все протокольные доходы и слэши;
- **Перезапись очереди rep устранена (п.9):** `queueRepGrant` ревертит
  `PendingRepGrantExists`, если у пользователя уже есть активная заявка
  (`pendingRepGrants[user].amount != 0`). Заявки не перезаписываются и не
  суммируются; замена — только явный `cancelRepGrant`, затем новый
  `queueRepGrant`. Тест: `test_QueueRepGrantRevertsWhenActive`. Побочный
  эффект: owner не может «тихо» подменить заявку, но и не может
  исправить сумму одним вызовом (нужны два действия; таймлок после
  новой постановки стартует заново);
- `renounceOwnership` запрещён, поэтому «уйти в ноль» нельзя — нужен
  осознанный transfer в Safe/Timelock;
- owner исключён из жюри, но может выдать rep sybil-адресам (через
  `queue` → 2 дня → `execute`; `cancelRepGrant` мгновенен);
- **Управление паузой (V6.12):** `pause`/`unpause` — единственные мгновенные
  owner-действия. На mainnet они исполняются только консенсусом
  **Safe 2-of-3** (как на live-Sepolia, реестр `0xe75Db…f033`): один
  скомпрометированный ключ не может ни поставить, ни **снять** паузу.
  Timelock — опционально (в т.ч. на `unpause`, чтобы паузу нельзя было
  мгновенно снять одним ключом); осознанный trade-off: timelock на сам
  `pause` ослабил бы аварийный тормоз, поэтому решением 04.12.2026
  timelock не ставится, контроль — консенсусом 2-of-3.

**Testnet:** принято (риск перезаписи снят; остаётся риск централизации;
owner = Safe 2-of-3, pause/unpause подтверждены через Safe).
**Mainnet — Gate:** Safe (2-of-3) + Timelock (опционально, минимум — на
`unpause`), прозрачный процесс выдачи rep,
мониторинг событий `RepGrantQueued`/`RepGrantCancelled`.

### S-6. Фарминг репутации и sybil-валидаторы — ACCEPTED (testnet)

- одобрение даёт автору +30 rep, валидатору +1; начисление происходит только
  при `finalizeWork`/разрешении спора (не при `validateWork`), поэтому
  отменённая или переоткрытая работа rep не даёт;
- `validateWork` требует `rep ≥ VALIDATOR_REP` (актуальная, а не только на
  момент `addValidator`), `assignJury` отбирает арбитров с
  `rep ≥ MIN_JURY_REP`, поэтому слэшнутый участник выпадает из обеих ролей;
- валидатором можно стать при `rep ≥ 100`; начальную rep выдаёт owner;
- нет стейка валидатора и нет кворума: один валидатор решает;
- сговор автор+валидатор позволяет накапливать rep и влиять на пул жюри
  (`MIN_JURY_REP = 50`).

**Testnet:** принято.
**Mainnet — Gate:** децентрализованный онбординг валидаторов, стейкинг,
кворум/челлендж, защита от sybil.

### S-7. Liveness: окно seed, пул жюри, keeper — ACCEPTED (testnet)

- `assignJury` должен быть вызван в течение 240 блоков после seed-блока;
- в пуле максимум 200 арбитров, один арбитр — только в одном активном
  споре (`lockedStakes`);
- при нехватке 3 подходящих арбитров `assignJury` ревертит; если
  `eligibleCount < JURY_SIZE` уже после зрелости seed-блока, `cancelDispute`
  доступен досрочно (F-6), иначе — после `SEED_WINDOW`;
- кит может временно заблокировать многих арбитров в параллельных спорах
  (капитал 0.05 ETH за арбитра), сокращая пул;
- если никто не вызывает `resolveDispute`/`claimReward`, состояние
  зависает до первого вызова (permissionless, но нужен keeper).

**Testnet:** принято, нужен keeper/автоматизация.
**Mainnet — Gate:** keeper SLA, алерты на «спор без жюри», увеличенное
окно seed под целевой L2, экономика пула.

### S-8. Сбой токена и «застрявшие» награды — MITIGATED

Реестр не минтит награды, поэтому отзыв `MINTER_ROLE`, пауза и cap больше
не влияют на выплаты. Остаточные риски:

- если проект не пополнил эскроу, одобрение ревертит
  `InsufficientRewardEscrow`, а отложенная награда (`pendingReward`) ждёт
  `topUpRewardEscrow`;
- деактивация проекта с `pendingRewardByProject > 0` ревертит
  `PendingRewardOutstanding`: остаток эскроу нельзя вернуть владельцу,
  пока отложенная награда не погашена через `claimReward`. Это не создаёт
  бэкинг само по себе, но не даёт обойти обязательство деактивацией;
- деактивация запрещена при незакрытом споре (`OpenDisputeOutstanding`);
  `openDispute` для `APPROVED_PENDING` требует активного проекта, иначе
  спор, разрешённый после возврата эскроу, мог бы отложить новую награду
  уже неактивному проекту. Для `REJECTED`-работ спор разрешён в пределах
  окна даже при деактивации, но сама деактивация запрещена, пока окно
  спора по отклонённой работе не истекло (`projectLastRejectWindowEnd`,
  `DisputeWindowOpen`): это закрывает фронтраннинг `openDispute` через
  `setProjectActive(false)`;
- деактивация покрыта инвариантом `invariant_DeactivationRespectsPendingReward`
  (handler вызывает `setProjectActive`, проверка по всем проектам:
  `!active ⇒ pendingRewardByProject == 0` **и** `openDisputesByProject == 0`),
  а не только unit-тестом;
- если владелец не пополняет резерв, `claimReward` остаётся недоступным;
  контракт не принуждает к пополнению (остаточный риск, см. S-2);
- пауза/blacklist самого токена блокирует `withdrawToken` (pull), но не
  разрешение споров и не разблокировку стейков.

**Mitigation:** pull-схема, идемпотентный `claimReward`, fuzz-тест на
4 режима нехватки эскроу, блокировка деактивации при `pendingReward` и
открытых спорах, инвариант `invariant_DeactivationRespectsPendingReward`.
Учесть в мониторинге: `rewardEscrow`, `pendingReward`,
`pendingRewardByProject` и `openDisputesByProject` по проектам.

### S-9. Нестандартные ERC20 — MITIGATED (testnet)

Контракт рассчитан на стандартный `WorkToken`. Эскроу использует
`_pullExact` (safeTransferFrom + проверка прироста) при регистрации/
пополнении и `_pushExact` (safeTransfer + проверка прироста у получателя)
при выводе.

- fee-on-transfer: `registerProject`/`topUpRewardEscrow` зачисляют
  фактический прирост `balanceOf(registry)`; если получено меньше номинала,
  вызов ревертит `TokenTransferShortfall(received, expected)`.
- `withdrawToken` (V6.10) тоже использует `_pushExact`: при fee-on-transfer
  получатель недобрал бы — функция ревертит `TokenTransferShortfall`, весь
  вызов откатывается, обязательство `pendingTokenWithdrawals` сохраняется.
  Пользователь не теряет средства молча.
- rebasing/blacklist-токены не поддерживаются.
- approve-паттерн: владелец проекта обязан заранее сделать `approve`;
  для нестандартных токенов (USDT-подобные `approve`-семантики) это
  дополнительный источник отказа, поэтому поддерживается только
  собственный `WorkToken`.

**Mainnet — Gate (R5-5):** `workToken` обязан быть **non-fee-on-transfer** и
**non-rebasing** (и без blacklist/паузы). `WorkToken` этому соответствует:
стандартный `ERC20Capped` без комиссий и rebasing. Для mainnet использовать
только собственный проверенный токен; не подключать произвольные ERC20.
Проверка прироста реализована и на входе (`_pullExact`), и на выходе
(`_pushExact`), но при fee-on-transfer выплаты будут реверсить (DoS), поэтому
такие токены всё равно запрещены.

### S-10. Reorg и finality — ACCEPTED (testnet)

Seed-блок может быть реорганизован; на L2 возможны sequencer-reorg.
Это меняет состав жюри и может повлиять на исход. На testnet допустимо.

**Mainnet — Gate:** учитывать finality, не открывать споры на нефинальных
блоках, рассмотреть VRF (S-1).

### S-11. Нет апгрейда и миграции — GATE (V8)

Контракты не proxy: исправление требует нового деплоя. Средства в
`pendingWithdrawals` остаются в старом контракте; автоматической миграции
нет.

**Mainnet — Gate:** план миграции/экстренной остановки, минимум — публичный
runbook и возможность пользователям вывести средства.

### S-12. Остаточный ETH и отсутствие sweep — ACCEPTED (testnet)

F-17/A-7: `receive()` удалён, поэтому прямые ETH-переводы ревертят и не
создают неучтённого остатка; `withdraw` выдаёт только `pendingWithdrawals`.
Случайно отправленные токены (прямой `transfer`) по-прежнему остаются в
контракте навсегда. Это осознанно: sweep-функция была бы
централизационным риском.

### S-13. Приватность и метаданные — ACCEPTED (testnet)

`uri`, `reasonURI`, адреса и суммы публичны on-chain. Персональные данные
не должны попадать в URI. Валидация содержимого не выполняется.

### S-14. Timestamps — MITIGATED

Окна: 24h на спор, 2d на commit, 1d на reveal. Сдвиг timestamp валидатором
±15s не влияет на исход. `block.timestamp` используется только для
дедлайнов и таймлока rep.

### S-15. Reentrancy / CEI — MITIGATED

Все внешние функции с переводами — `nonReentrant`. ETH уходит только в
`withdraw` через `call` после обнуления баланса; токены — через
`safeTransfer` после обнуления. Спор меняет `status`/`escrow` до выплат.
Slither `reentrancy-*` по V3/V4 — исторические, см.
`audit/false-positives.md`.

### S-16. Учёт обязательств и solvency — MITIGATED

Обязательства ведутся по пользователям (`pendingWithdrawals`,
`pendingTokenWithdrawals`), а не по общему балансу. Для ETH добавлен
running-sum `totalPendingEth`: `+=` в `_credit`, `-=` в `withdraw`.
Инвариант `invariant_EthSolvency` проверяет
`address(registry).balance >= totalPendingEth + totalLockedStakes + burnedEth`
на 1000 последовательностях по 100 вызовов. `totalLockedStakes` — ETH,
заблокированный в активных спорах; `burnedEth` — слэш неявившихся, который
остаётся на контракте, но никому не причитается (F-9). `totalTokenObligations`
номинирован в WORK и проверяется отдельно в `invariant_TokenSolvency`
против `token.balanceOf`; ETH-эквивалента без оракула нет.

**Токен-solvency (п.9).** Для WORK добавлен running-sum
`totalTokenObligations = Σ project.rewardEscrow + Σ work.escrow +
Σ pendingTokenWithdrawals + deferredObligations`, где `deferredObligations`
(F-3) — Σ `pendingReward` (необеспеченная часть до пополнения эскроу):

| Путь | Изменение |
|---|---|
| `registerProject` (внесён `reward`) | `+= reward` |
| `topUpRewardEscrow` | `+= amount` |
| `_creditToken` (любой перевод в pending) | `+= amount` |
| `setProjectActive(false)` (эскроу → pending) | `-= refund`, затем `_creditToken` прибавляет снова |
| `_releaseEscrow` (work.escrow → pending автору/owner) | `-= payout + fee`, затем `_creditToken` прибавляет снова |
| `resolveDispute`, победа валидатора (`work.escrow` → `rewardEscrow`) | сумма не меняется (F-4) |
| `RewardDeferred` (награда отложена) | `totalTokenObligations += amount`, `deferredObligations += amount` |
| `claimReward` (deferred погашен) | `-= amount` (снятие надбавки), `deferredObligations -= amount` |
| `withdrawToken` | `-= amount` |

Переходы «эскроу → pending» нейтральны по сумме (снять и прибавить);
`validateWork`/`_reserveReward` переносят токены между `rewardEscrow` и
`work.escrow`, сумма не меняется, поэтому там изменений нет. Инварианты:

- `invariant_TokenSolvency`: `balanceOf + deferredObligations >=
  totalTokenObligations` (боевая гарантия по обеспеченной части);
- `invariant_TokenObligationsExact`: в сценариях handler равенство
  `balanceOf + deferredObligations == totalTokenObligations` плюс
  `deferredObligations == Σ pendingReward` (тестовая проверка точности
  учёта: stray-токенов и fee-on-transfer в handler нет).

Handler вызывает `withdrawToken` для 7 адресов (включая owner/fee), так
что проверяются реальные выводы. Мутационная проверка: если убрать
`-= payout + fee` в `_releaseEscrow`, оба инварианта падают.

Где running-sum может разойтись с балансом:

- **stray-токены** (прямой `transfer` на реестр): баланс > обязательств,
  `>=` держится, `==` — нет; излишек не привязан ни к кому и **не
  выводится** (функции rescue нет);
- **fee-on-transfer / rebasing** (S-9): `rewardEscrow`/`totalTokenObligations`
  растут на номинал, баланс — на меньшую сумму; `>=` может нарушиться,
  в этом случае контракт недоплачен. Защиты нет, поддерживается только
  `WorkToken`;
- **токен с blacklist/паузой**: баланс не меняется, но `withdrawToken`
  ревертит — solvency не нарушена, ликвидность пользователя нарушена;
- fee хранится как обязательство owner до его `withdrawToken`, поэтому
  не «остаётся в контракте» вне учёта.

ETH-часть: депозиты работ и stray ETH смешаны с обязательствами, но это
не нарушает `balance >= totalPendingEth`.

### S-17. TM-1: повторное продление окна оспаривания — MITIGATED

`cancelDispute` продлевает `workDisputeWindowEnd` не более одного раза на
`workId` (флаг `windowExtended`). Повторная отмена возвращает депозит, но
окно не двигает, поэтому бесконечный цикл «отмена → переоткрытие» больше
не удерживает работу в состоянии спора. F-7 сбрасывает reject-window только
если оно последнее по проекту, поэтому более поздняя отклонённая работа не
теряет защиту от деактивации. Продление через
`resolveDispute` при неразрешённом исходе (неявка/ничья) остаётся
отдельным liveness-путём и покрывается S-7.

---

## 5. Инварианты и тесты

`forge test -vvv`: 100 тестов во всех сьютах, 0 failed. Из них
`WorkRegistryV6.t.sol` — 55 тестов; инвариант-сьют считается одним тестом,
внутри него 10 инвариантов, рядом — отдельный fuzz-тест.

F-12…F-17 покрыты unit-тестами: `test_TotalVotesOneRebateCapped` (A-1),
`test_LeaveJurorBlockedDuringSeedWindow` (A-2), `test_OwnerWinsUnallocated`
(A-3), `test_MinRewardEnforced` (A-4), `test_BurnedEthAccounting` (A-5),
`test_ReceiveRemoved` (A-7); обновлены
`test_NoQuorumRefundsInitiatorAndExtendsWindow`,
`test_ZeroRevealInitiatorLosesHalf`,
`test_NoQuorumStakeRebateCappedByWinnerHalf`,
`test_TieBurnsNonRevealerStake` и
`test_CancelDisputeEarlyWhenEligibleLow`.

Инварианты (`[invariant] runs = 1000`, `depth = 100`, итого 100 000 вызовов,
0 reverts, 0 discards):

| Инвариант | Что проверяет |
|---|---|
| `invariant_LockedStakesAccounting` | `Σ lockedStakes == totalLockedStakes` |
| `invariant_TotalSupplyCap` | `totalSupply ≤ token.MAX_SUPPLY` |
| `invariant_DisputeTerminal` | просроченный спор не остаётся `OPEN` |
| `invariant_PendingRewardNotLost` | `pendingReward` не теряется и не платится дважды |
| `invariant_PendingRewardBacked` | `pendingRewardByProject[pid] == Σ pendingReward работ pid` |
| `invariant_DeactivationRespectsPendingReward` | `!project.active ⇒ pendingRewardByProject[pid] == 0` и `openDisputesByProject[pid] == 0` |
| `invariant_RepGrantedOnce` | approval-rep ровно один раз на работу |
| `invariant_EthSolvency` | `address(registry).balance ≥ totalPendingEth + totalLockedStakes + burnedEth` |
| `invariant_TokenSolvency` | `balanceOf + deferredObligations ≥ totalTokenObligations` |
| `invariant_TokenObligationsExact` | `balanceOf + deferredObligations == totalTokenObligations` и `deferredObligations == Σ pendingReward` |

Handler вызывает: `submitWork`, `validateWork`, `finalizeWork`,
`cancelPendingWork`, `openDispute`, `cancelDispute`, `assignJury`, `vote`
(вариативно: 3-0, 2-1, 1-1, один reveal, ноль reveal), `resolveDispute`,
`claimReward`, `becomeJuror`/`leaveJuror`, `topUpRewardEscrow`,
`setProjectActive`, `withdraw` (включая owner/fee) и `withdrawToken`.
Инварианты `invariant_LockedStakesAccounting` и `invariant_TotalSupplyCap`
остаются зелёными (пополнение эскроу не влияет на стейки и не минтит
токены, деактивация не создаёт и не гасит обязательства сама по себе).

Fuzz: `testFuzz_ResolveDisputeNeverRevertsOnEscrowShortfall` — 4 режима
эскроу (полный; пустой; частичный; пустой + пополнение). Необеспеченность
создаётся расходованием эскроу проекта на другую одобренную работу;
`resolveDispute` не ревертит, стейки разблокируются, награда либо платится,
либо откладывается и выплачивается после `topUpRewardEscrow`.

Ограничения тестов: handler ограничен 6 работами / 6 спорами и
фиксированным набором из 4 арбитров; не моделируются fee-on-transfer,
реальный blockhash, конкуренция за роли и экономические атаки. Инварианты
не являются формальным доказательством.

---

## 6. Результаты статического анализа

- Slither: High/Critical по актуальному V6 не выявлено; исторические
  findings по V3–V5 и обоснования — `audit/false-positives.md`.
  Последний прогон Slither был **до** п.8 (эскроу); после изменений
  статический анализ не перезапускался — это часть аудита перед mainnet.
- `weak-prng` для V6 — это и есть осознанный blockhash-выбор (S-1),
  а не скрытый дефект.
- Forge lint выдаёт предупреждения (в т.ч. `state mutability can be
  restricted to pure`), они не блокируют сборку; exit code 1 у `forge build`
  связан с линтером, а не с ошибками компиляции.
- Размер runtime `WorkRegistryV6` (V6.10.1): **21 350 B**, запас
  EIP-170 — **3 226 B** (`forge build --sizes`, `optimizer_runs = 200`,
  `via_ir = true`). `WorkToken` — 5 649 B (запас 18 927 B). Жёсткий минимум
  2 048 B и мягкий порог 2 500 B соблюдены.
- F-11: `via_ir=true` обязателен для деплоя. Legacy (`via_ir=false`) даёт
  runtime **22 668 B**, запас **1 908 B** < 2 048 B, поэтому legacy-сборка
  не предназначена для деплоя. `ContractSize.t.sol` падает в legacy
  ожидаемо; CI использует default profile с `via_ir=true`.

---

## 7. Чек-лист testnet-деплоя V7

1. Задеплоить `VestingWallet` (12 месяцев) и `WorkToken(vesting)`.
2. Задеплоить `WorkRegistryV6(token, owner)`; owner — выделенный
   testnet-ключ (не основной).
3. `MINTER_ROLE` реестру **не выдавать**: награды — эскроу владельца
   проекта, минта нет. Отозвать `MINTER_ROLE` у деплоера, чтобы после
   founder allocation никто не мог минтить.
4. Проверить: `registry.workToken() == token`, `token.totalSupply() ==
   10 000 000 WORK`, `MAX_SUPPLY` и отсутствие `MINTER_ROLE`.
5. Опубликовать адреса и исходники (verification).
6. Поднять keeper: `assignJury`, `resolveDispute`, `claimReward`.
7. Алерты: `RepGrantQueued`/`RepGranted`, смена owner,
   `RewardEscrowFunded`/`ToppedUp`/`Refunded`/`Returned`, `RewardDeferred`,
   `WorkCancelled`, `project.rewardEscrow`, `pendingReward`, размер пула
   жюри, споры без жюри, `balance` vs `totalPendingEth`, `projectLastRejectWindowEnd`.
8. Явно предупредить пользователей: токен/testnet без стоимости.
9. Для каждого проекта: владелец делает `approve` и вносит `reward` в
   эскроу; при нескольких работах — заранее пополняет резерв.

---

## 8. Mainnet gates

Mainnet-деплой **запрещён**, пока не выполнены все пункты:

1. **Аудит.** Независимый аудит `WorkRegistry` и `WorkToken`, публичный
   отчёт, все Critical/High исправлены и перепроверены.
2. **Случайность.** Chainlink VRF v2.5 для выбора жюри **или** отдельное
   подписанное решение о принятии blockhash с ограничениями (L1/finality,
   малый `MAX_REWARD`, keeper SLA, мониторинг). По умолчанию — VRF.
3. **Ключи.** owner реестра = Safe ≥ 3/5 + Timelock ≥ 48h; admin токена =
   Safe/Timelock; `MINTER_ROLE` деплоера отозван; процедура ротации.
4. **Эмиссия.** Эскроу наград уже внедрён (S-2): награда финансируется
   владельцем проекта, реестр не минтит. Остаётся утвердить anti-spam для
   проектов/работ, минимальный `reward`, политику пополнения эскроу и
   стейкинг/кворум валидаторов.
5. **Экономика.** Пересмотр порога выгодности подкупа (вычисляется из
   `disputeEconomics` для конкретного `reward`), `JUROR_STAKE`, размера
   жюри, депозита и cap; решение по апелляциям.
6. **Liveness.** Keeper с SLA, алерты, увеличенное окно seed под целевую
   сеть, runbook на «спор без жюри».
7. **Мониторинг и инциденты.** Дашборды, on-call, процедура паузы
   (в контракте паузы нет — нужен внешний runbook), план миграции.
8. **Bug bounty и disclosure.** Публичная политика, контакт, safe harbor.
9. **Юридическая проверка** токена и наград в целевой юрисдикции.
10. **Финальный diff review** и повторный прогон unit/fuzz/invariant.

**Явное решение:** V7 = testnet. Blockhash-случайность принята только для
testnet. Награды с п.8 финансируются эскроу владельца проекта (минта нет),
поэтому эмиссионный gate S-2 снят для testnet; остаточные требования
(валидаторы, anti-spam) остаются mainnet-гейтами. Для mainnet дефолт —
VRF + аудит + Safe/Timelock.

---

## 9. Раскрытие уязвимостей

Если вы нашли уязвимость:

- не создавайте публичный issue и не эксплуатируйте её;
- напишите приватно контакту проекта: **[указать email/Telegram перед
  публикацией]**;
- приложите шаги воспроизведения, коммит/адрес контракта и оценку влияния;
- мы подтвердим получение в течение 72 часов и согласуем срок раскрытия
  (ориентир — 90 дней, раньше при исправлении).

Safe harbor: исследование в рамках testnet и без вреда пользователям
не преследуется.

---

## 10. Changelog

- **2026-12-12 — V6.12: обновление SECURITY.md (только документация; код
  не изменялся, тесты не требовались, деплой не выполнялся).**
  1. S-3, экономика CANCELLED (нерешённые исходы) переписана по фактическому
     коду `resolveDispute`: неявка жюри (`totalVotes < 2`) — `winnerHalf`
     сжигается, `protocolCut` (40% депозита) — казне (owner), `unallocated` —
     инициатору; ничья 1-1 — `winnerHalf` инициатору, `unallocated`
     сжигается, `protocolCut` — казне; слэш неявившихся арбитров — в
     `burnedEth`. Явно зафиксировано: это изменение экономики (ранее в этих
     ветках действовала схема F-9/F-16 со слэшем/сжиганием, `protocolCut`
     не взимался) — теперь `protocolCut` идёт казне. Обновлены блок
     «Шпора», S-3 и раздел 3.1.
  2. S-3, апелляции: `appeal` доступен только `d.loser`; при
     `d.loser == address(0)` (неявка/ничья) любой вызов ревертит — апелляция
     «кого угодно» невозможна.
  3. S-5: pause/unpause на mainnet — только через Safe 2-of-3 (один ключ не
     может мгновенно снять паузу); Timelock опционален (минимум на `unpause`);
     осознанное решение 04.12.2026 — без timelock, т.к. он ослабил бы
     аварийный тормоз.
  4. S-1: статус V6.12 (testnet) — blockhash, S-1 GATE; для V7 (mainnet) —
     `SeedVRFRegistry` с Chainlink VRF v2.5, S-1 MITIGATED; зафиксирован
     live-урок (native-only подписка молча скипается оракулом, LINK-баланс
     обязателен; фоллбэк blockhash не удалять).

- **2026-11-27 — V6.10.1: self-revoke подписи валидатора (S-2).**
  `revokeValidatorApproval` (бывший `removeValidatorApproval`) позволяет
  валидатору снять СВОЮ подпись, пока работа `PENDING` (кворум не набран);
  при `approvalCount == 0` сбрасывается `w.validatorOf`, чтобы rep за
  одобрение не ушла «пустому» валидатору. Событие `ValidatorApprovalRevoked`.
  Тесты: `test_ValidatorCanRevokeOwnApproval`, `test_RevokeAfterQuorumReverts`,
  `test_RevokeNonApproverReverts`. `PENDING_WORK_TIMEOUT` остаётся fallback.
- **2026-11-27 — V6.10 (P16): кворум валидаторов, protocolCut 20/20, _pushExact.**
  S-2: `validateWork(approve)` требует `VALIDATOR_QUORUM = 2` подписей
  (`validatorApprovals`, `approvalCount`, событие `ValidatorApproved`),
  `revokeValidatorApproval`; REJECTED — 1 подпись. S-3: `protocolCut` (40%)
  больше не сжигается — 20% победителю + 20% казне (`owner`),
  `disputeBreakeven` пересчитан (80% депозита × инстанции): 0.024/0.12/1.2/12.
  S-9: `withdrawToken` использует `_pushExact` (fee-on-transfer ⇒
  `TokenTransferShortfall`). S-11 → GATE (V8). Новые тесты: `test_ValidatorQuorum`,
  `test_RemoveValidatorApproval`, `test_WithdrawTokenRejectsFeeOnTransfer`.
  115/115, инварианты 1000×100, 0 reverts. index-v6.html ABI → V6.10,
  `script/DeployV6.s.sol` (WorkToken initialAdmin=Safe, registry owner=Safe).
- **2026-11-27 — V6.9 (P15): апелляции (S-3) + новая экономика жюри.**
  `JUROR_STAKE = 0.5 ETH`, `JUROR_REWARD_BPS = 1000` (10% депозита).
  `resolveDispute` переводит решённый спор в `RESOLVED_PENDING_APPEAL`;
  добавлены `appeal` (взнос `baseDeposit * 2^(round+1)`, жюри 3 -> 5 -> 7,
  новый seed/commit/reveal) и `finalizeDispute` (после `APPEAL_WINDOW = 2 days`
  или `MAX_APPEALS = 2`). Раскрывшее против большинства и неявившиеся
  арбитры слэшатся; 40% депозита инстанции — `protocolCut` (сжигается).
  `disputeBreakeven` пересчитан с учётом инстанций (x1/x2/x3). Тесты:
  112/112, инварианты 1000×100, 0 reverts/discards; мутация `MAX_APPEALS = 0`
  ловится `test_DisputeBreakeven` и `test_AppealRaisesJuryAndBreakeven`.
  S-3 и S-4 обновлены.
- **2026-11-27 — V6.8 (P14): WorkToken M-1/M-2/L-1/I-1 + disputeBreakeven (#7).**
  WorkToken: `AccessControl` → `AccessControlDefaultAdminRules` (двухэтапная
  передача `DEFAULT_ADMIN_ROLE` + timelock `ADMIN_TRANSFER_DELAY = 3 days`,
  M-2); конструктор `(address initialAdmin, address founderVesting)` с
  проверкой нулевых адресов и custom error `ZeroAddress` (L-1, I-1);
  `MINTER_ROLE` больше не выдаётся автоматически; добавлен `totalMinted`
  (running-sum, стартует с `FOUNDER_ALLOCATION`), `mint` ревертит
  `MintCapExceeded` при превышении `MAX_SUPPLY` — повторный минт сожжённых
  запрещён (M-1), `ERC20Capped` оставлен defense-in-depth. L-2/I-2 не
  фиксим. WorkRegistryV6: добавлен view `disputeBreakeven(projectId)` —
  `2*jurorPayout + deposit/2`, функция от `reward`, не константа (#7).
  Новые тесты: `test/WorkToken.t.sol` (M-1, M-2, L-1, I-1),
  `test_DisputeBreakeven`. Обновлены все call-site конструктора. S-3 и
  раздел 2.2 обновлены.
- **2026-11-27 — V6.7: A-2/#4, A-6, #7, A-4 (остаточные дефекты).**
  A-2/#4: `leaveJuror` заблокирован на весь `SEED_WINDOW` после
  `lastSeedBlock` (было `SEED_DELAY + 1`), закрывая grinding состава жюри
  после раскрытия blockhash. A-6: из `claimReward` убрана проверка
  `openDisputesByProject > 0` — эскроу открытого спора изолирован в
  `w.escrow`, блокировка создавала DoS для легитимных выплат. #7:
  `disputeEconomics` больше не возвращает `breakevenReward` (константа
  `MIN_DISPUTE_DEPOSIT` вводила в заблуждение); остаются
  `deposit`/`jurorPool`/`jurorPayout`. A-4: `registerProject` требует
  `depositAmount >= MIN_DEPOSIT = 0.0001 ETH`, закрывая REP-фарм при
  `depositAmount = 0`. Тесты: 102/102, инварианты 1000×100, 0 reverts,
  0 discards; мутации по A-2/A-6/A-4 ловятся. Runtime 18 302 B, margin
  6 274 B.
- **2026-11-22 — V6.6: F-18 (R5-4).**
  F-18 (R5-4, Low): в `resolveDispute` ветка `!authorWins` на `REJECTED` —
  `_credit(winner, winnerHalf)` вместо `_credit(p.owner, winnerHalf)`;
  экономический победитель (`w.validatorOf`) получает `winnerHalf`,
  симметрично F-14 (unallocated и слэш уже шли `winner`). R5-1/R5-2
  (S-2/S-1), R5-3 (F-13) и R5-5 (S-9) не фиксируются: зафиксированы в
  SECURITY.md как гейты/trade-off mainnet, V7. Новый тест
  `test_RejectedValidatorWinsGetsWinnerHalf`; 101/101 тестов, инварианты
  1000×100, 0 reverts, 0 discards; runtime 18 286 B, margin 6 290 B.
- **2026-11-22 — V6.5: F-12…F-17 (аудит A-1…A-7).**
  F-12 (A-1): при `totalVotes == 1` инициатор получает `unallocated` +
  слэш неявившихся не более `winnerHalf` — симметрично `totalVotes == 0`
  (убрано двойное `winnerHalf + unallocated`). F-13 (A-2): `leaveJuror`
  ревертит в коротком окне `SEED_DELAY + 1` блок, пока есть открытый спор
  (`lastSeedBlock`, `openDisputeCount`). F-14 (A-3): `winner` передаётся в
  `_settleJury`; на `APPROVED_PENDING` при победе валидатора `unallocated`
  и слэш идут владельцу проекта. F-15 (A-4): `MIN_REWARD = 1 ether`,
  `ValidationMode` удалён. F-16 (A-5): `burnedEth += winnerHalf` при
  недоборе, `+= unallocated` при ничьей 1-1. F-17 (A-7): удалён `receive()`.
  100/100 тестов, инварианты 1000×100, 0 reverts, 0 discards; runtime
  18 300 B, margin 6 276 B.
- **2026-11-22 — V6.5: F-11 (Info) — deploy только через via_ir=true.**
  Legacy `via_ir=false`: runtime 22 668 B, margin 1 908 B < 2 048 B, сборка
  не предназначена для деплоя. `ContractSize.t.sol` падает в legacy
  ожидаемо; CI проверяет `via_ir=true` и использует default profile.
- **2026-11-22 — V6.4: F-10 (N-3) — claimReward и открытые споры.**
  `claimReward` ревертит `OpenDisputeOutstanding`, пока по проекту есть
  открытый спор, чтобы не расходовать `rewardEscrow`, зарезервированный под
  другую работу. 94/94 тестов, инварианты 1000×100, 0 reverts, 0 discards;
  runtime 18 076 B, margin 6 500 B.
- **2026-11-22 — V6.3: F-9 (N-2) — слэш неявившихся арбитров.**
  `burnedEth`: при `totalVotes < 2` инициатор получает слэш совокупно не
  более `winnerHalf`, остаток сжигается; при ничьей 1-1 слэш сжигается.
  `winnerHalf` передан в `_settleJury`. ETH-solvency: `balance >=
  totalPendingEth + totalLockedStakes + burnedEth`; токен-обязательства
  проверяются отдельно. 93/93 тестов, инварианты 1000×100, 0 reverts,
  0 discards; runtime 18 059 B, margin 6 517 B.
- **2026-11-22 — V6.2: фиксы F-6/F-7/F-8.**
  F-6 (TM-3): `cancelDispute` разрешён сразу после зрелости seed-блока,
  если `eligibleCount < JURY_SIZE`, без ожидания `SEED_WINDOW`.
  F-7 (TM-4): терминальное решение по `REJECTED`-работе обнуляет
  `projectLastRejectWindowEnd`, если это последнее окно проекта; более
  поздняя отклонённая работа сохраняет защиту от деактивации. F-8 (TM-1): флаг `windowExtended` —
  окно продлевается один раз, повторный cancel возвращает депозит.
  `via_ir = true`: runtime 17 824 B, margin 6 752 B; 91/91 тестов,
  инварианты 1000×100, 0 reverts, 0 discards.
- **2026-11-22 — V6.1: 5 экономических фиксов (E-1…E-6).**
  F-1 (E-1): при `totalVotes == 0` инициатору возвращается только `unallocated`,
  `winnerHalf` сжигается — спор больше не бесплатен.
  F-2 (E-2): `unallocated` и слэши стейков идут победившей стороне, при
  неразрешённом исходе сжигаются; `owner` их не получает.
  F-3 (E-4): `deferredObligations` учитывает `pendingReward` в
  `totalTokenObligations`; инварианты solvency переведены на
  `balanceOf + deferredObligations`. F-4 (E-5): удалена недостижимая
  `!p.active`-ветка возврата escrow. F-5 (E-6): удалён неиспользуемый
  `MAX_TOTAL_SUPPLY`, `invariant_TotalSupplyCap` → `token.MAX_SUPPLY`.
  E-3: в S-3 зафиксировано допущение `1 WORK == 1 ETH` и требование оракула.
  Тесты: 88 passed / 0 failed; инварианты 1000×100, 0 reverts, 0 discards.
  Runtime `WorkRegistryV6`: 21 951 B (margin 2 625 B).
- **2026-11-22 — аудит: 9 исправлений (High/Medium/Low).** Закрыты находки
  N-1…N-10 предыдущего аудита:
  1. `cancelPendingWork` + `PENDING_WORK_TIMEOUT = 7 days`: автор возвращает
     ETH-депозит зависшей `PENDING`-работы (при деактивации проекта или по
     таймауту); работа переходит в неспоримый `CANCELLED`, событие
     `WorkCancelled`. Закрывает блокировку депозита (N-3).
  2. Исправлен инвертированный слэшинг валидатора в `resolveDispute`:
     правый валидатор не слэшится, ошибочный — слэшится; на `REJECTED`-победе
     автора валидатор не получает `+1 rep` (флаг `grantValidatorRep`).
     Обновлён `test_RepGrantedOnceAcrossCancelAndReopen` (N-7).
  3. При `RESOLVED_VALIDATOR` escrow больше не уходит протоколу: возвращается
     в `project.rewardEscrow` (активный проект) или владельцу проекта через
     `_creditToken`; событие `RewardEscrowReturned` вместо `TreasuryPaid` (N-9).
  4. Anti post-seed grinding: `addValidator`/`removeValidator` запрещены при
     `openDisputesByProject > 0`; `jurorJoinedBlock` — в `assignJury` участвуют
     только арбитры, вступившие до `seedBlock - SEED_DELAY`. В S-1 отмечен
     атомарный выбор при переходе на VRF (N-1, N-4).
  5. `setProjectActive(true)` требует `rewardEscrow ≥ reward`; окно спора по
     `REJECTED`-работе фиксируется в `workDisputeWindowEnd` и
     `projectLastRejectWindowEnd`; деактивация запрещена, пока окно открыто,
     а `openDispute` по `REJECTED` разрешён в окне даже при деактивации (N-5, N-6).
  6. `validateWork` требует актуальную `rep ≥ VALIDATOR_REP`; `assignJury`
     фильтрует `rep ≥ MIN_JURY_REP`; approval-rep перенесён на
     `finalizeWork`/разрешение спора (N-7).
  7. Жюри: награда делится только между раскрывшими за большинство;
     меньшинство награду не получает, стейк не слэшится; `disputeEconomics()`
     возвращает `deposit`/`jurorPool`/`jurorPayout` без вводящей в
     заблуждение константы `breakevenReward` (V6.7 / #7); допущение
     `1 WORK == 1 ETH` остаётся. S-3 обновлён.
  8. `resolveDispute` без кворума (`totalVotes < 2`): возврат инициатору
     `winnerHalf + unallocated`, восстановление `d.priorStatus`, продление
     `workDisputeWindowEnd`, без `disputeResolved`; `cancelDispute` продлевает
     окно (N-8, N-9).
  9. Из `setUp()` обоих тестов убран `grantRole(MINTER_ROLE)`; добавлены
     unit-тесты на #1–#8; handler: `finalizeWork`, `cancelPendingWork`,
     `withdraw` для owner, вариативное голосование (3-0, 2-1, 1-1, 1 reveal,
     0 reveal); `invariant_DeactivationRespectsPendingReward` дополнительно
     проверяет `openDisputesByProject == 0`. Проверка: `forge test -vvv` —
     84 теста, 0 failed; инварианты 1000×100, 0 reverts, 0 discards.
     Runtime `WorkRegistryV6`: 22 021 B (margin 2 555 B).
- **2026-11-21 — fee-on-transfer: эскроу по фактическому приросту.**
  `registerProject` и `topUpRewardEscrow` считают `received` как прирост
  `balanceOf(registry)` и ревертят `TokenTransferShortfall(received, expected)`
  при недополучении; в эскроу и `totalTokenObligations` зачисляется
  `received`. Тест `test_RegisterProjectRejectsFeeOnTransfer` (1% fee).
  `withdrawToken` остаётся риском для fee-on-transfer (S-9). Runtime
  `WorkRegistryV6`: 21 045 B (margin 3 531 B).
- **2026-11-21 — п.10: деактивация проекта под инвариантом.**
  Handler вызывает `setProjectActive` с чередованием `true/false`; добавлен
  инвариант `invariant_DeactivationRespectsPendingReward`
  (`!active ⇒ pendingRewardByProject[pid] == 0`, 1000×100, 0 reverts).
  Инвариант вскрыл обход: отклонённую работу можно было оспорить уже после
  деактивации, и победа автора откладывала награду неактивному проекту.
  Закрыто: `openDispute` требует активного проекта (`ProjectInactive`), а
  `setProjectActive(false)` ревертит `OpenDisputeOutstanding`, пока есть
  незакрытый спор (счётчик `openDisputesByProject`). Мутация с удалением
  `PendingRewardOutstanding` ловится инвариантом. S-8 обновлён.
  Runtime `WorkRegistryV6`: 20 715 B (margin 3 861 B).
- **2026-11-21 — п.9b: pendingReward по проекту и блокировка деактивации.**
  Добавлен running-sum `pendingRewardByProject` (`+=` при отложенной
  награде в `_payAuthorFromEscrow` и CANCELLED-ветке `resolveDispute`,
  `-=` в `claimReward`); `setProjectActive(false)` ревертит
  `PendingRewardOutstanding` при ненулевом значении. Тест
  `test_ProjectDeactivationBlockedByPendingReward`, инвариант
  `invariant_PendingRewardBacked` (1000×100, 0 reverts). S-8 и S-2
  обновлены. Runtime `WorkRegistryV6`: 20 442 B (margin 4 134 B).
- **2026-11-21 — п.9: токен-solvency и запрет перезаписи rep-очереди.**
  Добавлен `totalTokenObligations` (running-sum эскроу + work.escrow +
  pendingTokenWithdrawals), инварианты `invariant_TokenSolvency` и
  `invariant_TokenObligationsExact`, handler-действие `withdrawToken`.
  `queueRepGrant` ревертит `PendingRepGrantExists` при активной очереди
  (S-5: перезапись устранена). Runtime `WorkRegistryV6`: 20 223 B
  (margin 4 353 B).
- **2026-11-21 — п.8: эскроу наград и ETH-solvency.**
  `registerProject` требует эскроу `reward` в WORK (safeTransferFrom);
  `validateWork(approve)` списывает из `project.rewardEscrow` и не минтит
  (`InsufficientRewardEscrow`); добавлен `topUpRewardEscrow`; деактивация
  возвращает остаток эскроу через pull. Добавлен `totalPendingEth` и
  инвариант `invariant_EthSolvency`; handler вызывает `topUpRewardEscrow`.
  S-2 переведён в MITIGATED, S-16 дополнен solvency-инвариантом.
  Runtime `WorkRegistryV6`: 19 964 B (margin 4 612 B).
- **2026-11-20 — V7 testnet.** Добавлены инварианты (1000 runs), fuzz
  сбоя минта, `totalLockedStakes`, `repGrantCount`, `disputeState`.
  Зафиксированы риски S-1…S-16 и mainnet-гейты.
## Аудит WorkToken (ERC-20)

**Контракт:** WorkToken (WORK) — `0xBdeFd0f957d2530E4ba733E1cAB0183a44d748de` (Sepolia)
**Стандарт:** OpenZeppelin v5.x, Solidity `0.8.24` (фиксированная версия)
**Область аудита:** только `WorkToken.sol`. Интерфейс `IWorkToken.sol`, контракт вестинга и минтер-контракты в аудит не входили.

**Итог:** Critical / High — **0**. Medium — 2, Low — 2, Informational — 2.
**Исправлено в V6.8 (P14):** M-1, M-2, L-1, I-1. Не фиксим: L-2, I-2.

### Находки и статус

| ID | Уровень | Суть | Статус |
|---|---|---|---|
| **M-1** | Medium | `ERC20Capped` + `burn`: сожжённые токены можно переминтить, `MAX_SUPPLY` не является жёстким лимитом кумулятивной эмиссии | **FIXED (V6.8 / P14).** Добавлен `totalMinted` (running-sum, включает founder-аллокацию и не уменьшается при `burn`); `mint` ревертит `MintCapExceeded` при `totalMinted + amount > MAX_SUPPLY`. `ERC20Capped` оставлен defense-in-depth. Тест: burn → повторный минт → revert. |
| **M-2** | Medium | Деплоер получает `DEFAULT_ADMIN_ROLE` + `MINTER_ROLE`; нет двухэтапной передачи прав, риск `renounceRole` | **FIXED (V6.8 / P14).** `AccessControl` → `AccessControlDefaultAdminRules(ADMIN_TRANSFER_DELAY, initialAdmin)`: двухэтапная передача + timelock 3 дня, `grantRole/revokeRole(DEFAULT_ADMIN_ROLE, …)` запрещены. `MINTER_ROLE` больше не выдаётся автоматически. |
| **L-1** | Low | Роли привязаны к `msg.sender` в конструкторе (проблема при деплое через фабрику/CREATE2) | **FIXED (V6.8 / P14).** Конструктор `(address initialAdmin, address founderVesting)`; `DEFAULT_ADMIN_ROLE` — на `initialAdmin`, `MINTER_ROLE` — только явным `grantRole`. Деплой через фабрику безопасен. |
| **L-2** | Low | Нет `burnFrom` (кастомный `burn` вместо `ERC20Burnable`) | **Осознанно / не применимо** (не фиксим). `REP` сжигается внутри реестра (`rep -= r/2`), сжигание WORK через сторонние контракты не планируется. |
| **I-1** | Info | Строковая ошибка вместо custom error (`"zero vesting"`) | **FIXED (V6.8 / P14).** `require(..., "zero vesting")` → `if (...) revert ZeroAddress();`. |
| **I-2** | Info | Нет `ERC20Permit` (EIP-2612) | **Не фиксим** (бэклог V7). UX-улучшение для фронта `index-v6.html`. |

### Что сделано хорошо (по отчёту аудитора)

- Фиксированная версия компилятора `pragma solidity 0.8.24` — исключены сюрпризы сборки, встроена защита от переполнений.
- Корректная C3-линеаризация: `ERC20, ERC20Capped`, `super._update(...)` корректно вызывает проверку капа.
- Проверка нулевого адреса `founderVesting != address(0)` в конструкторе; `to != address(0)` в `mint()` — внутри `ERC20._mint` (OZ v5).
- `FOUNDER_ALLOCATION` (10M) < `MAX_SUPPLY` (100M) — конструктор не упадёт с `ERC20ExceededCap`.

### Чек-лист перед деплоем (из отчёта)

- [x] Совместимость `IWorkToken.sol` с `WorkToken` (V6.8: `AccessControlDefaultAdminRules`, `mint` тем же селектором).
- [ ] `founderVesting` указывает на проверенный контракт вестинга, способный распоряжаться WORK (не заблокирует навсегда).
- [ ] В скрипте деплоя: `initialAdmin` = мультисиг; `MINTER_ROLE` не выдан (V6.8), при необходимости — явный `grantRole`.
