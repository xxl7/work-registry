# Security Policy — WorkRegistry V7

> **Статус: V7 разрешена только для testnet. Mainnet не одобрен.**
> Контракты не проходили независимый аудит. Токен и награды на testnet
> не имеют реальной стоимости. Любой mainnet-деплой требует выполнения
> гейтов из раздела 8.

- Дата: 20.11.2026
- Контракты: `src/WorkRegistryV6.sol` (продуктовое имя V7), `src/WorkToken.sol`
- Тесты: `test/WorkRegistryV6.t.sol`, `test/invariant/WorkRegistryInvariants.t.sol`
- Инструменты: Foundry (unit / fuzz / invariant), Slither, ручной review
- Смежные документы: `audit/false-positives.md`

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
| получать комиссии, протокольную долю депозита, слэши и escrow проигравшей стороны | через `pendingWithdrawals` / `pendingTokenWithdrawals` |

Что owner **не** может:

- выбрать состав жюри (жюри выбирается по blockhash и исключает owner);
- забрать `pendingWithdrawals` / `pendingTokenWithdrawals` пользователей;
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

`WorkToken` использует `AccessControl`:

- `DEFAULT_ADMIN_ROLE` — у деплоера; может выдавать/отзывать `MINTER_ROLE`;
- `MINTER_ROLE` — только у деплоера на момент деплоя; реестру **не
  выдаётся**, потому что награды финансируются эскроу, а не минтом;
- founder allocation 10M заминчена в `VestingWallet` на 12 месяцев.

**Testnet:** допустимо.
**Mainnet (gate):** admin = Safe/Timelock; `MINTER_ROLE` отозван у деплоера
сразу после деплоя (минт не нужен никому), либо оставлен только под
мультисиг для будущих решений об эмиссии.

### 2.3. Владелец проекта

Любой адрес может создать проект (`registerProject`), но регистрация
требует эскроу награды: `reward` WORK списывается с владельца проекта
через `safeTransferFrom` (нужен предварительный `approve`). Владелец проекта:

- задаёт `reward ≤ 1000 WORK`, `depositAmount`, `feeBps ≤ 2%`;
- финансирует награды: `registerProject` и `topUpRewardEscrow`;
- при деактивации проекта получает остаток эскроу через
  `pendingTokenWithdrawals` (pull);
- включает/выключает проект;
- добавляет/удаляет валидаторов (валидатору нужен `rep ≥ 100`);
- может открыть спор на одобренную работу в течение `DISPUTE_WINDOW = 24h`.

### 2.4. Валидаторы

Валидатор проекта одобряет или отклоняет работу. Одобрение одного
валидатора достаточно: кворума нет. Одобрение **списывает** `reward` из
эскроу проекта (`project.rewardEscrow`); минта нет. Если эскроу меньше
награды, `validateWork(approve)` ревертит `InsufficientRewardEscrow` —
проект обязан пополнить резерв. Валидатор не имеет денежного стейка; его
риск ограничен репутацией (при проигрыше спора срезается половина rep).

### 2.5. Permissionless-вызовы

Любой может вызвать:

- `assignJury(disputeId)` после созревания seed-блока;
- `commitVote` / `revealVote` — только выбранные арбитры;
- `resolveDispute`, `cancelDispute` — после дедлайнов;
- `claimReward` — для отложенной награды после пополнения эскроу;
- `executeRepGrant` — после eta;
- `withdraw` / `withdrawToken` — только свои балансы.

---

## 3. Денежные потоки и учёт

### 3.1. ETH

- `submitWork` принимает `depositAmount` проекта; при approve/reject депозит
  возвращается автору через `pendingWithdrawals`.
- `openDispute` принимает депозит спора (0.5% награды, min 0.01, max 5 ETH).
- При разрешении спора: `winnerHalf` (50%) — победителю, `jurorPool` (50%) —
  раскрывшим голос арбитрам, остаток (округление + стейки не раскрывших) —
  owner.
- Все ETH-выплаты — pull: `pendingWithdrawals[user]`, вывод через `withdraw()`.
- Контракт также хранит депозиты работ и `receive()` принимает ETH без учёта.

### 3.2. Токены WORK

- Награда **не минтится**: владелец проекта вносит её в эскроу при
  `registerProject` (и может пополнить через `topUpRewardEscrow`).
  Владелец платит за награду заранее и теряет эти средства при выплате.
- `validateWork(approve)` списывает `reward` из `project.rewardEscrow` и
  резервирует его в `work.escrow`; минта нет, `totalSupply` не растёт.
- После окна спора `finalizeWork` → `_releaseEscrow` (автору `reward - fee`,
  owner `fee`).
- При победе валидатора в споре escrow уходит owner (протоколу), а не
  владельцу проекта.
- При нехватке эскроу в споре награда не теряется: `pendingReward`,
  `claimReward()` (permissionless, средства всегда автору) после
  `topUpRewardEscrow`.
- При деактивации проекта остаток `rewardEscrow` возвращается владельцу
  через `pendingTokenWithdrawals`.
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
стейкхолдеров, ограничение пула, отмена при пропущенном окне.

**Решение:** для testnet blockhash **принят**. Для mainnet — **Gate**:
Chainlink VRF v2.5 (предпочтительно) либо отдельное письменное решение
о принятии blockhash с ограничениями (L1/finality, малый `MAX_REWARD`,
keeper SLA). Без этого mainnet не запускать.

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
- один валидатор по-прежнему может одобрить любую работу в пределах
  эскроу проекта — кворума нет (остаточный риск, см. S-6);
- `depositAmount` может быть 0, `reward` — от 1 wei, проектов может быть
  неограниченно; это anti-spam/gas-вопрос, а не эмиссия.

**Остаточный риск (переформулирован после п.9):** если эскроу проекта уже
исчерпан, отложенная награда (`pendingReward`) не имеет выделенного
бэкинга. Деактивация с таким обязательством запрещена
(`PendingRewardOutstanding`), поэтому владелец не может забрать остаток
эскроу, не погасив награду; но контракт не принуждает владельца к
пополнению. Нужен экономический стимул/арбитраж и мониторинг
`pendingRewardByProject`.

**Testnet:** MITIGATED. Эскроу убирает инфляцию и выравнивает стимулы,
но не заменяет мультивалидаторное одобрение и anti-spam.
**Mainnet — Gate (остаточный):** модель онбординга/стейкинга валидаторов,
кворум или optimistic-челлендж, anti-spam для `registerProject`/
`submitWork`, минимальный `reward`, политика пополнения эскроу.

### S-3. Подкуп и сговор жюри, отсутствие апелляций — ACCEPTED (testnet)

Жюри — 3 арбитра, решение большинством (нужны 2 из 3). Апелляций нет.
Депозит спора — 0.5% награды (50% победителю, 50% жюри).

Модель подкупа из `disputeEconomics`:

```
выигрыш инициатора при успешном подкупе ≈ reward - deposit/2
цена подкупа двух арбитров      ≈ 2 * (jurorPayout + JUROR_STAKE)
breakevenReward                 ≈ 0.1083 ETH (108_333_333_333_333_332 wei)
```

При `reward > ~0.1083 ETH` подкуп двух арбитров экономически выгоден;
0.5% депозита это не предотвращает. Дополнительно: жюри публично после
`assignJury`, что даёт 2 дня на контакт с арбитрами; `JUROR_STAKE`
всего 0.05 ETH; выплата честному арбитру может быть меньше 0.002 ETH.

**Testnet:** принято.
**Mainnet — Gate:** увеличить стейк/награду, расширить жюри, ввести
апелляции, VRF, commit-reveal выбора состава или порог минимальной
награды, при котором спор считается экономически безопасным.

### S-4. Экономика депозита и cap 5 ETH — ACCEPTED (testnet)

`deposit = clamp(0.5% * reward, 0.01 ETH, 5 ETH)`.

- при `reward = 1000 ETH` депозит ровно 5 ETH — cap не ломает пропорцию
  внутри разрешённого диапазона (это решение A, п.1);
- при малых наградах (`reward < 2 ETH`) срабатывает min 0.01 ETH, то есть
  депозит может превышать 0.5% и быть дорогим для мелких споров;
- депозит невозвратен полностью: при любом исходе половина уходит жюри,
  вторая — победителю (или протоколу при отмене/ничьей);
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
  `queue` → 2 дня → `execute`; `cancelRepGrant` мгновенен).

**Testnet:** принято (риск перезаписи снят; остаётся риск централизации).
**Mainnet — Gate:** Safe + Timelock, прозрачный процесс выдачи rep,
мониторинг событий `RepGrantQueued`/`RepGrantCancelled`.

### S-6. Фарминг репутации и sybil-валидаторы — ACCEPTED (testnet)

- одобрение даёт автору +30 rep, валидатору +1;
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
- при нехватке 3 подходящих арбитров `assignJury` ревертит, а после
  окна возможен только `cancelDispute`;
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
- деактивация запрещена и при незакрытом споре (`OpenDisputeOutstanding`),
  а `openDispute` требует активного проекта: иначе спор, разрешённый после
  возврата эскроу, мог бы отложить новую награду уже неактивному проекту;
- деактивация покрыта инвариантом `invariant_DeactivationRespectsPendingReward`
  (handler вызывает `setProjectActive`, проверка по всем проектам:
  `!active ⇒ pendingRewardByProject == 0`), а не только unit-тестом;
- если владелец не пополняет резерв, `claimReward` остаётся недоступным;
  контракт не принуждает к пополнению (остаточный риск, см. S-2);
- пауза/blacklist самого токена блокирует `withdrawToken` (pull), но не
  разрешение споров и не разблокировку стейков.

**Mitigation:** pull-схема, идемпотентный `claimReward`, fuzz-тест на
4 режима нехватки эскроу, блокировка деактивации при `pendingReward` и
открытых спорах, инвариант `invariant_DeactivationRespectsPendingReward`.
Учесть в мониторинге: `rewardEscrow`, `pendingReward`,
`pendingRewardByProject` и `openDisputesByProject` по проектам.

### S-9. Нестандартные ERC20 — ACCEPTED (testnet)

Контракт рассчитан на стандартный `WorkToken`. Эскроу использует
`safeTransferFrom` при регистрации/пополнении и `safeTransfer` при выводе.

- fee-on-transfer: `registerProject` и `topUpRewardEscrow` зачисляют
  фактический прирост `balanceOf(registry)`; если получено меньше номинала,
  вызов ревертит `TokenTransferShortfall(received, expected)`. Поэтому
  эскроу всегда обеспечен реально полученными токенами.
- `withdrawToken` остаётся отдельным риском: pull-выплата отправляет
  номинальную сумму, и при fee-on-transfer получатель может получить
  меньше (реестр при этом списывает полную сумму обязательства).
- rebasing/blacklist-токены не поддерживаются.
- approve-паттерн: владелец проекта обязан заранее сделать `approve`;
  для нестандартных токенов (USDT-подобные `approve`-семантики) это
  дополнительный источник отказа, поэтому поддерживается только
  собственный `WorkToken`.

**Mainnet — Gate:** использовать только собственный проверенный токен;
не подключать произвольные ERC20. Проверка прироста баланса при эскроу
реализована (`_pullExact`), но `withdrawToken` для fee-on-transfer токенов
по-прежнему не гарантирует получателю номинал.

### S-10. Reorg и finality — ACCEPTED (testnet)

Seed-блок может быть реорганизован; на L2 возможны sequencer-reorg.
Это меняет состав жюри и может повлиять на исход. На testnet допустимо.

**Mainnet — Gate:** учитывать finality, не открывать споры на нефинальных
блоках, рассмотреть VRF (S-1).

### S-11. Нет апгрейда и миграции — ACCEPTED (testnet)

Контракты не proxy: исправление требует нового деплоя. Средства в
`pendingWithdrawals` остаются в старом контракте; автоматической миграции
нет.

**Mainnet — Gate:** план миграции/экстренной остановки, минимум — публичный
runbook и возможность пользователям вывести средства.

### S-12. Остаточный ETH и отсутствие sweep — ACCEPTED (testnet)

`receive()` принимает ETH без учёта; `withdraw` выдаёт только
`pendingWithdrawals`. Случайно отправленный ETH/токены остаются в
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
`address(registry).balance >= totalPendingEth` на 1000 последовательностях
по 100 вызовов.

**Токен-solvency (п.9).** Для WORK добавлен running-sum
`totalTokenObligations = Σ project.rewardEscrow + Σ work.escrow +
Σ pendingTokenWithdrawals`:

| Путь | Изменение |
|---|---|
| `registerProject` (внесён `reward`) | `+= reward` |
| `topUpRewardEscrow` | `+= amount` |
| `_creditToken` (любой перевод в pending) | `+= amount` |
| `setProjectActive(false)` (эскроу → pending) | `-= refund`, затем `_creditToken` прибавляет снова |
| `_releaseEscrow` (work.escrow → pending автору/owner) | `-= payout + fee`, затем `_creditToken` прибавляет снова |
| `resolveDispute`, победа валидатора (work.escrow → pending owner) | `-= amount`, затем `_creditToken` прибавляет снова |
| `withdrawToken` | `-= amount` |

Переходы «эскроу → pending» нейтральны по сумме (снять и прибавить);
`validateWork`/`_reserveReward` переносят токены между `rewardEscrow` и
`work.escrow`, сумма не меняется, поэтому там изменений нет. Инварианты:

- `invariant_TokenSolvency`: `token.balanceOf(registry) >=
  totalTokenObligations` (боевая гарантия);
- `invariant_TokenObligationsExact`: в сценариях handler равенство
  `==` (тестовая проверка точности учёта: stray-токенов и
  fee-on-transfer в handler нет).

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

---

## 5. Инварианты и тесты

`forge test -vvv`: 72 теста (10 инвариантов считаются одним тестом-сьютом), 0 failed.

Инварианты (`[invariant] runs = 1000`, `depth = 100`, итого 100 000 вызовов,
0 reverts, 0 discards):

| Инвариант | Что проверяет |
|---|---|
| `invariant_LockedStakesAccounting` | `Σ lockedStakes == totalLockedStakes` |
| `invariant_TotalSupplyCap` | `totalSupply ≤ MAX_TOTAL_SUPPLY` |
| `invariant_DisputeTerminal` | просроченный спор не остаётся `OPEN` |
| `invariant_PendingRewardNotLost` | `pendingReward` не теряется и не платится дважды |
| `invariant_PendingRewardBacked` | `pendingRewardByProject[pid] == Σ pendingReward работ pid` |
| `invariant_DeactivationRespectsPendingReward` | `!project.active ⇒ pendingRewardByProject[pid] == 0` |
| `invariant_RepGrantedOnce` | approval-rep ровно один раз на работу |
| `invariant_EthSolvency` | `address(registry).balance ≥ totalPendingEth` |
| `invariant_TokenSolvency` | `WORK.balanceOf(registry) ≥ totalTokenObligations` |
| `invariant_TokenObligationsExact` | в handler `balanceOf == totalTokenObligations` (точность учёта) |

Handler также вызывает `topUpRewardEscrow`, `setProjectActive`, `withdraw` и
`withdrawToken`; инварианты `invariant_LockedStakesAccounting` и
`invariant_TotalSupplyCap` остаются зелёными (пополнение эскроу не влияет на
стейки и не минтит токены, деактивация не создаёт и не гасит обязательства
сама по себе).

Fuzz: `testFuzz_ResolveDisputeNeverRevertsOnEscrowShortfall` — 4 режима
эскроу (полный, пустой, частичный, пустой + пополнение); `resolveDispute`
не ревертит, стейки разблокируются, награда либо платится, либо
откладывается и выплачивается после `topUpRewardEscrow`.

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
   `RewardEscrowFunded`/`ToppedUp`/`Refunded`, `RewardDeferred`,
   `project.rewardEscrow`, `pendingReward`, размер пула жюри, споры без
   жюри, `balance` vs `totalPendingEth`.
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
5. **Экономика.** Пересмотр `breakevenReward ≈ 0.1083 ETH`, `JUROR_STAKE`,
   размера жюри, депозита и cap; решение по апелляциям.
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
