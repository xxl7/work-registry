# NEXT_STEPS — план продолжения (для нового сеанса)

> Репо: `C:\Users\Gringo\Desktop\work-registry-v2`, ветка `v6-final-audit`.
> Прочитай сначала `PROTOCOL.md` — там полная история кампании тестирования V6.11.

## Где мы находимся (сделано)

**Контракт.** V6.11 (`src/WorkRegistryV6.sol`) задеплоен и верифицирован на
Sepolia. Реестр: `0x50121a8d13D3fDc6bb4822Ec8CB7A02477F8dAC3`. Токен:
`0xAa6ADC0FCF31084D3aaC60E88B35287649844c01` (constructor: admin=`0x5735…D61`,
vesting=`0x52932964b54e9B61b6E753e228b422493Ea087A6`). Owner: `0x5735…D61` (EOA).
Локальный билд = on-chain байт-в-байт (после подстановки immutable `0xAa6A…`).
`disputeCount()=0` — реестр девственно чистый.

**Качество.** 123 теста PASS, slither без критики, инвариант pause-матрицы
(100k вызовов), fork-smoke против живого кода, E2E полного цикла с exact
solvency, pause/unpause владельцем on-chain, фронт проверен с MetaMask.

**Коммиты сессии:** `0ef093f` контракт+тесты, `1250a42` фронт, `593a73c`
deploy log + slither, `b8d59aa` fork-smoke, `9e4158f` PROTOCOL.md.

## Что нужно сделать (mainnet-подготовка)

### 1. ✅ Быстрый косметический коммит — сделано 2026-12-04 (`ebc8d5d`)

`forge fmt` по 13 файлам. Поправка к PROTOCOL.md: расхождения были не только
в тестах/скриптах — src (V2–V6, WorkToken) тоже. Байткод не тронут: V6 runtime
21 953 B (запас 2 623 B), WorkToken 5 649 B — как было.
Проверено: `forge fmt --check` чистый; 123 теста PASS; fork-сьют 4/4 PASS
на anvil-форке Sepolia (publicnode, блок 12267684).

### 2. Owner → Safe + Timelock (первый приоритет) — Safe готов, ownership передан ✅ (2026-12-04)

Сделано:
- Safe `worktok`: `0x4C6E76a56051a2E10a3aA008D98bcf53908A354a` (Sepolia),
  Safe **v1.5.0**, threshold **2-of-3**, владельцы: `0x5735…5D61`, `0x8dbF…3216`,
  `0x3963…f406`. Деплой: `createProxyWithNonce` tx `0xf381bbdc…e70ec3`
  (фабрика `0x14f2982d…65e7b`).
- Ownership реестра `0x5012…dAC3` → Safe. Реестр Ownable2Step: EOA отправила
  `transferOwnership(Safe)` tx `0x0724d7d1a4bb…`, затем Safe исполнила
  `acceptOwnership()` через Transaction Builder (custom data `0x79ba5097`),
  Safe-nonce = 1. Проверено по RPC: `owner()`=Safe, `pendingOwner()`=0x0.
- Нюанс: Safe Shield пометил EOA `0x5735…` как «malicious» на экране ревью —
  ложное срабатывание (вероятно, эвристика на EIP-7702-делегации MetaMask:
  у всех трёх владельцев код `0xef0100…` → делегат `0x63c0…e32b`).

Осталось по пункту:
1. ✅ Pause-цикл через Safe — сделано 2026-12-04: `pause()` tx `0x45e8…4ae7`
   (блок 12268744, `paused()=true`), `unpause()` tx `0x0da1…b299` (блок
   12268778, `paused()=false`); оба исполнены `0x8dbF…3216`, Safe-nonce 3.
   Owner-функция реально управляется консенсусом 2-of-3.
2. Обновить фронт: `sendTx` в `index.html` должен работать через Safe
   (Safe App Provider / подтверждения через Safe UI).
   → Реализовано 2026-12-04: в `index.html` добавлен ленивый CDN-загрузчик
   `safe-apps-sdk@9.1.0` + `safe-apps-provider@0.18.6` (esm.sh, фоллбэк
   jsdelivr); `connectWallet()` детектит Safe-iframe (`window.parent !==
   window`), делает `safe.getInfo()` с таймаутом 2.5 c, строит
   `ethers.BrowserProvider(SafeAppProvider(safeInfo, sdk))` — userAddress =
   адрес Safe, все `sendTx` уходят в очередь 2-of-3, `tx.wait()` ждёт
   синтетический receipt. Фоллбэк на MetaMask сохранён. Для standalone
   (owner ≠ пользователь, owner — контракт) показывается подсказка со
   ссылкой в Safe UI (`safeOwnerHint`). Проверено: CDN-модули грузятся,
   standalone-путь не сломан, таймаут-фоллбэк не зависает (iframe-тест).
   Осталось: живой прогон как Safe App (Apps → My custom apps →
   `http://localhost:8080`).
3. ✅ Обновить fork-тесты — сделано (`44cdd52`): `testFork_RegistryLinkage`
   ожидает SAFE, pause-матрица через `vm.prank(SAFE)` (эквивалент
   execTransaction), 4/4 PASS на живом форке с owner=Safe.
4. Только после этого повторить схему на mainnet.
5. ✅ Timelock — РЕШЕНО 2026-12-04: НЕ ставим. Safe 2-of-3 — контрольная
   плоскость; pause() должен оставаться быстрым аварийным тормозом
   (24–48h задержка убивает его смысл), grantRep уже имеет контрактный
   таймлок 2 дня, owner-поверхность минимальна. Вернуться к вопросу, если
   в будущих версиях появятся параметрические owner-функции.

### 3. VRF для `_seed()` (второй приоритет) — v2.5, реализовано в коде ✅ (2026-12-04)

**Факты (проверены по цепочке и Etherscan, не по памяти):**
- Старый план («Sepolia coordinator 0x8103b0a8…») — мёртвый путь: это Goerli-адрес,
  кода нет нигде; VRF v2 отключается в 11.2026. Первые проверки «нет кода на
  Sepolia» шли по неверным адресам из памяти — правильные адреса живы.
- **Live на Sepolia (VRF v2.5)**: Coordinator
  `0x9DdfaCa8183c41ad55329BdeeD9F6A8d53168B1B` (24 094 B кода, верифицирован),
  LINK `0x779877A7B0D9E8603169DdbD7836e478b4624789` (символ LINK),
  keyHash 500 gwei `0x787d74caea10b2b357790d5b5247c2f63d1d91572a9846f780606e4d953677ae`
  (из live-доков). У v2.5 subId — **uint256**, extraArgs кодирует nativePayment;
  есть `fundSubscriptionWithNative` — в тестнете можно платить ETH, LINK-кран
  не обязателен.
- Контракты v2.5 живут в отдельном репо **chainlink-evm** (в монорепо
  smartcontractkit/chainlink их больше нет). Либа: submodule
  `lib/chainlink-evm` @ `86aa5a1d` (пин официального foundry-starter-kit) +
  `lib/openzeppelin-contracts-4.9.6` (мок тянет OZ-пин). Ремаппинги —
  `remappings.txt`.

**Сделано:**
- `src/SeedVRFRegistry.sol` (наследник WorkRegistryV6): запрос v2.5
  (`requestRandomWords(RandomWordsRequest)`, константы extraArgs LINK/native),
  колбэк `rawFulfillRandomWords` с guard'ом координатора (базу
  VRFConsumerBaseV2Plus НЕ наследуем — её ConfirmedOwner конфликтует с OZ
  Ownable; скопирован 10-строчный guard). Политика seed'а: слово VRF
  актуального раунда; запрос в полёте/не сделан → `PendingVrfSeed`; неудача
  запроса (нет средств/consumer не добавлен) → фоллбэк `blockhash` как в
  V6.11. Запрос — permissionless `ensureVrfSeed(did)` ОТДЕЛЬНОЙ транзакцией:
  (1) запись переживает реверт assignJury, (2) оплата VRF не тратится на
  споры, закрытые до assignJury, (3) обход solc-бага 0.8.24 (super-вызовы
  внешних функций с calldata-параметрами не резолвятся, error 9582).
  Апелляция НЕ переопределяется: раунд отслеживается `vrfRoundOf` — старый
  seed stale после апелляции. Базовый V6.11 — байт-в-байт нетронут (хэш
  артефакта совпадает с досейссионным).
- Тесты на **официальном VRFCoordinatorV2_5Mock** (chainlink-evm):
  `SeedVRFInheritanceTest` — 69 базовых тестов целиком (харнесс-рефакторинг:
  тесты в `WorkRegistryV6Test`, хелперы в абстрактном `WorkRegistryV6Harness`;
  `_assign`-override сам добывает слово после апелляций/переоткрытий) —
  **69/69 PASS**: матрица паузы/жюри/экономики не зависит от источника seed'а;
  `SeedVRFSpecificTest` — 9 целевых тестов (VRF-слово, pending→реверт→fulfill,
  фоллбэк при неудаче запроса, AlreadyRequested, апелляция=новый раунд, гард
  колбэка, слово 0→1, требование ensure, нативная оплата) — **9/9 PASS**.
- Размеры: SeedVRFRegistry runtime **23 643 B**, запас EIP-170 **933 B**
  (влезает; тоньше базы — 2 623 B — следить при развитии). Slither по
  `src/SeedVRFRegistry.sol`: HIGH/MEDIUM нет (INFO: reentrancy на доверенный
  immutable-координатор, strict-equality в AlreadyRequested) —
  `slither-seedvrf-report.txt`.

**Осталось (live-часть):**
1-2. ✅ Подписка создана и реестр задеплоен — см. 3a ниже.
3. НЕ убирать blockhash-фоллбэк: он страхует споры, если подписка осушена
   между запросом и исполнением (тогда окно SeedExpired → cancel → переоткрытие).

### 3a. Live-деплой SeedVRFRegistry на Sepolia ✅ (2026-12-04)

- **Реестр: `0x4E60ac7b35BF6367fdd676Ca23895070568aD0B1`** — SeedVRFRegistry,
  owner = **Safe 2-of-3** (`0x4C6E76…354a`) с рождения, nativePayment=true,
  keyHash 500 gwei, disputeCount=0, код 23 632 B.
- **Подписка: subId `114101360327175305765793752454323071225172603349128324532398262593015888325605`**
  (owner = EOA `0x5735…` — только управление consumer'ами, не влияет на
  реестр), consumer = реестр, native-баланс **0.1 ETH**. Проверено
  `getSubscription` на живом координаторе.
- **Урок (важно для mainnet): НЕ доверять createSubscription-возврату внутри
  broadcast-скрипта.** v2.5 subId = хэш(отправитель, глобальный счётчик);
  между якорем симуляции и майнингом счётчик сдвинулся — первый деплой
  (`0x9536D2a0…71CA`) получил вшитый НЕСУЩЕСТВУЮЩИЙ subId (1.217e76 вместо
  реального 1.14e77) и теперь мёртв (не использовать, средств в нём нет).
  Правильный паттерн: подписку создавать ОТДЕЛЬНО (cast send), реальный subId
  из события `SubscriptionCreated` передавать в деплой через `VRF_SUB_ID`.
- Мусор от неудачных попыток (безвредно, средств нет): реестр `0x9536D2a0…`
  (богус-subId), подписка `98398039456315920563919427467658873593147631814627191243986538805533457458168`
  (orphan, создана второй попыткой), подписка от third attempt — не создавалась
  (VRF_SUB_ID). Отмена подписок опциональна.
- RPC-заметки: publicnode дрогнул на привязке блока (anchored block not found);
  Tenderly gateway стабилен. **Delegated-аккаунты (EIP-7702, все наши EOA) на
  gateway: параллельная отправка пачки транзакций запрещена (gapped-nonce /
  in-flight limit) — broadcast только с `--slow`.**
- Осталось: обновить `CONTRACT_ADDRESS` в `index.html` → fork-smoke по новому
  адресу → live-смоук ensure→fulfill→assign на реальном споре.

### 3b. Фронт + fork-smoke + верификация ✅ (2026-12-04)

- `index.html`: `CONTRACT_ADDRESS` → `0x4E60ac7b…71CA`, заголовок/title —
  «V6.11-VRF». Внимание: новый реестр девственно чист (0 проектов/споров/
  арбитров) — прежнее состояние жило в старом реестре `0x5012…`.
- `test/fork/ForkSmokeVRF.t.sol` — 2/2 PASS на форке: линковка (токен,
  owner=Safe, vrf-иммутабельные) + **запрос принят живым координатором**:
  `ensureVrfSeed` на форке → координатор валидирует consumer/подписку/
  native-баланс/keyHash → requestId записан, фоллбэк НЕ включился. Так
  вся live-конфигурация VRF подтверждена сквозняком без траты средств
  (оплата VRF списывается только при исполнении). Старый ForkSmoke
  (реестр `0x5012…`) тоже 4/4 PASS.
- Etherscan: SeedVRFRegistry **Verified**
  (`https://sepolia.etherscan.io/address/0x4e60ac7b35bf6367fdd676ca23895070568ad0b1#code`,
  v0.8.24, конструктор-аргументы записаны; ключ ETHERSCAN_API_KEY из .env).
- **Live-смоук 08-10.12 — статус: REP-цикл на новом реестре (2-дневный).**
  Причина перезапуска: callbackGasLimit=400k СКИПАЛСЯ оракул-джобом (чужие с
  500k/1.5M исполнялись за минуты; наш keyHash у всех одинаковый — верный).
  Фикс: VRF_CALLBACK_GAS → **1_500_000**, редеплой — **актуальный реестр
  `0xe75Db62982C5d1A708D7803D66d909bdCE87f033`** (owner=Safe, subId тот же,
  подписка: 20 LINK + 0.2 ETH native). Прe-dispute на новом реестре готов:
  pid=0 (reward 1 WORK, deposit 0.001 ETH), wid=0 PENDING (0x3963,
  ipfs://live-smoke-vrf-2026).
- REP на новом реестре — нули (экосистема REP живёт per-registry, не
  переносится). Прe-dispute частично упёрся: addValidator/validateWork/
  becomeJuror требуют REP. Сделано: Safe-скрипт `SafeQueueRepGrants.s.sol`
  (EIP-712, 2-of-3) поставил очередь ×5: 0x8dbF=200, 0x3963=200,
  JUROR1-3=100; **readyAt ≈ 1796901584 ≈ 10.12 19:15 UTC (22:15 МСК)**.
- Арбитры JUROR1-3 стоят в пуле СТАРОГО реестра 0x4E60 (стейки 0.5 ETH ×3;
  выход блокирован окном reject старого — `DisputeWindowOpen`, закрывается
  **09.12 ~18:11 UTC**, после — `leaveJuror()` ×3 возвращает стейки;
  JUROR2 баланс 0.60 — проверить его leave по tx-истории, Etherscan флапал).
- **10.12 после ~19:15 UTC:** Safe-скрипт `SafeExecuteRepGrants.s.sol`
  (расширить targets на 5 адресов) → rep 200/200/100/100/100 → арбитры
  becomeJuror на 0xe75Db (стейки) → validateWork reject → спор →
  ensureVrfSeed (1.5M gas) → исполнение → жюри → голоса.

### 3c. СЕССИЯ 11.12 — РАССЛЕДОВАНИЕ ЗАВЕРШЕНО: P0-БАГА НЕТ, ЭТО АРТЕФАКТ ДЕКОДИРОВАНИЯ.

**Вердикт: выбор жюри РАБОТАЕТ ВЕРНО. «Мусорное жюри» [0x20, 0x3, J3] — артефакт
чтения, не цепи. did=3 на 0x4E60 полностью жив и может быть доведён до resolve.**

Доказательства (все проверены по цепочке, блок 12316280+):
1. **ABI:** автогеттер `disputes(uint256)` в Solidity опускает member
   `address[] jury` — геттер возвращает 20 полей, хвоста `jury` в return data
   НЕТ (704 байта = 20 head-слотов + строка; string offset 0x280=640 это
   подтверждает). Проверено и в локальном артефакте (abi = 20 полей, без
   address[]), и байт-в-байт сравнением: on-chain код 0x4E60 == локальный билд
   (расхождения только иммутабельные + callbackGas 400k vs 1.5M + CBOR-метаданные).
2. **Артефакт:** при декодировании возврата «ручным» 21-полевым ABI смещение
   `jury` читается из слота 20 = длина строки reasonURI (0x1f) → смещённое
   чтение → мусорные адреса [0x20, 0x3, 0xF272…96E4]. alloy/cast такой декод
   ревертит ("offset (usize)"), часть тулов выдаёт мусор вместо ошибки.
3. **Сторадж напрямую:** disputes[3].jury = [J3, J1, J2] — слот структуры
   keccak(abi.encode(3, 22)) + 17 (после паковки uint8/bool/address),
   элементы по keccak(slot). Длина = 3.
4. **lockedStakes:** J1/J2/J3 = 0.5 ETH ×3, totalLockedStakes = 1.5 ETH;
   lockedStakes[0x20] = lockedStakes[0x3] = 0 — assignJury их НЕ выбирал
   (выбор лочит стейк безусловно).
5. **Repro-тест:** `test/JurySelectionAudit.t.sol` — 2/2 PASS. Точная логика
   assignJury (Fisher-Yates, encodePacked: seed(32)+did(32)+round(1)+addr(20))
   с on-chain параметрами did=3 (VRF-слово 1.708e76, did=3, round=0,
   address(this)=0x4E60, eligible=[J1,J2,J3]) даёт ровно [J3, J1, J2] = сторадж.
   (Симуляция из NEXT_STEPS 10.12 давала [J3,J2,J1] — сама симуляция была
   неточной, вероятно по packing/keccak.)
6. **Churn пула по событиям 0x4E60:** JurorLeft ×3 (блоки 12309653-55,
   09.12 ~18:11 UTC recovery) → JurorJoined ×3 (12309726-28) → did=3 открыт
   ПОЗЖЕ (seedBlock 12309735). Свопов во время спора не было; пул
   [J1, J2, J3] непрерывный.

**Исполнена очередь REP ×5 на 0xe75Db (11.12):** forge script
SafeExecuteRepGrants --broadcast --slow (Tenderly gateway). On-chain проверено:
rep 0x8dbF=200, 0x3963=200, J1/J2/J3=100; pendingRepGrants все =0.

**Следствие:** фикс/редеплой НЕ нужны (исходник корректен). 0xe75Db — главный
реестр для смоука (1.5M, пуст, REP готов: арбитры могут becomeJuror).
did=3 на 0x4E60 — РЕШЕНИЕ 11.12: доводим до resolve (см. runbook ниже).

**RUNBOOK did=3 → ИНЦИДЕНТ 12.12 (операторская ошибка, документируем честно).**
Коммиты ×3 11.12 были посчитаны `cast keccak` БЕЗ префикса 0x — cast трактует
вход как ASCII-СТРОКУ, а не hex-байты (проверено: keccak "01" ≠ keccak "0x01").
Сохранившиеся коммиты = keccak(ASCII) ≠ keccak(сырые байты), которые контракт
считает в revealVote → InvalidReveal. Перезапись запрещена (AlreadyVoted).
ИТОГ did=3 (терминален, переоткрытие wid=1 невозможно — окно истекло
1797002184): после revealDeadline 1797175224 (13.12 ~23:20 UTC) —
`resolveDispute(3)` → ветка «жюри не явилось»: стейки J1-3 (1.5 ETH) СЖИГАЮТСЯ,
автору 0x3963 → unallocated (~0.002 из 0.01), wid=1 → REJECTED. Исполнить:
resolve 13.12 после 23:20 UTC, затем withdraw() автора. 0x4E60 → архив.

**УРОК (обязателен для reveal):** `cast keccak` принимает ТОЛЬКО 0x-префиксные
hex-строки как сырые байты. Формула: salt = keccak(pk_bytes(32) ‖ did_bytes(32));
commit = keccak(0x01/0x00(true/false, 1B) ‖ salt(32) ‖ did(32) ‖ juror(20)).
Закреплено тестом `test_RevealHashPackedLayoutMatchesManualBytes` (3/3 PASS).

**КОРРЕКТНЫЙ СМОУК 12.12 на 0xe75Db — did=0, ВСЁ ДО COMMIT-ФАЗЫ ИСПОЛНЕНО.**
1. addValidator(0, 0x8dbF) от owner ✓ (isValidator=true).
2. Пополнение: J1 +0.47 (tx 0x3cd1d4e9…6c48bc, баланс 0.53), J3 +0.47
   (баланс 0.53). (Первый send J1 уехал из-за парсинга --json — учтено.)
3. becomeJuror ×3 (стейк 0.5 ETH): J1 tx 0x92554cc2…9a61a (блок 12323129),
   J2 0x8b77df43…4235, J3 0xd8d2e4d7…5474. Пул [J1, J2, J3]. (После стейков
   балансы J1/J3 ≈ 0.03, J2 ≈ 0.10 — на газ хватает.)
4. validateWork(0,0,0,false) от 0x8dbF → REJECTED, tx 0x90e74d50…81b
   (блок 0xbc093d); депозит 0.001 → pendingWithdrawals автора. ВАЖНО: RPC
   (publicnode) дважды вернул устаревшие значения сразу после tx — проверять
   повторным чтением.
5. openDispute(0, "live-smoke VRF corrected…") от автора, депозит 0.01 ETH,
   tx 0xa7f7b85b…09d6 (блок 0xbc093f), createdAt 1797089220.
6. ensureVrfSeed(0) tx 0x6160d85ceb07… (блок 0xbc0940): requestId
   4.974e76 = 49746303434373530440171381260943937678783135220828117610274272015500364666901,
   координатор принял (gas 1.5M, native=true). Слово исполнено ~1 мин:
   vrfWordOf = 19105985202225951130528999320671017108806251137080641761234974289305728681369.
7. assignJury(0) tx 0x755b1b2e…f1581 (блок 0xbc0949), seedBlock 12323140.
   Жюри (СТОРАЖ, disputes slot 22, поле +17): [J3, J2, J1] — все реальных.
8. commitVote(0, …) ×3 с КОРРЕКТНЫМИ хэшами (0x-префикс): J1 tx 0x5108f6f1…25ccb,
   J2 0x3773a903…ef7894, J3 0x1b444cd8…434eb75. Соли: J1
   0x0480a28035ee1d189d0eb67940a49250583f43b3d9ca2fac83344fec97e9dc18,
   J2 0xadf7420a0bdfb233f8edeb9c2d1b043be3543c5fd1dd79c215a4a63fb70a55b6,
   J3 0xe6f9f6b932b1fcae48ce4ecb200749bc81466b33b87fd21a42fea2cddb6934ca.
   Голоса: все ЗА АВТОРА (true). Формула закреплена тестом 3/3 PASS.

**ДАЛЬШЕ по did=0 (0xe75Db) — ТАЙМИНГИ ИСПРАВЛЕНЫ 14.12 (в докс от 12.12 была
арифметическая ошибка; точные значения из disputes(0): commitDeadline
1797262140, revealDeadline 1797348540 — дедлайны ставятся в assignJury,
block.timestamp + 2d, а не в openDispute):**
- ✅ 14.12 ~15:29 UTC: **REVEAL ×3 ИСПОЛНЕНЫ**: J1 tx 0x1bca31fb…12736f,
  J2 0x1b9ab1fb…548b31, J3 0xd8cfbaf9…9fcf6d8a. On-chain: votesForAuthor=3,
  votesForValidator=0, status=OPEN. Соли совпали с коммитами —
  детерминированная схема (keccak(pk ‖ did)) работает.
**did=0 (0xe75Db) — RESOLVE ИСПОЛНЕН 15.12** (tx 0xafb962ea2eaa4d77d569ad1cc3e
f39ffd948c945c4416cfb45f4c72793e10392, после revealDeadline): 3-0 за автора →
status=RESOLVED_PENDING_APPEAL (2), round=0, winner=0x3963 (автор), loser=
0x8dbF, appealDeadline=1797521508 (~17.12 14:51 UTC). Расклад сошёлся с
SECURITY.md S-3 «вариант D» до wei: winnerAccrued=7000000000000001
(winnerHalf 0.005 + procCut/2 0.002 + dust 1 wei), казне 0.002 (procCut/2),
жюри по 1/3 jurorPool (333333333333333), burnedEth=0, lockedStakes=0.
Solvency: balance 1.511 ETH = 1.5 стейки (jurorStake, готовы leave) +
0.004 pending + 0.007 winnerAccrued; инвариант ✓.
**ПОЛНЫЙ VRF-СМОУК ЗАВЕРШЁН 17.12 (0xe75Db, did=0).** Финализация: tx
0xced53ca8…0bd82 (через 24 с после appealDeadline 1797521508): 3-0 →
status=RESOLVED_AUTHOR (терминально), winner=автор 0x3963, loser=0x8dbF.
Расклад (сошёлся с SECURITY.md S-3 до wei):
- автор: 0.98 WORK (награда 1 − fee 2% из эскроу pid=0) + 0.008 ETH
  (депозит 0.001 + winnerAccrued 0.007000000000000001); rep 230 (200 грант
  + 30 approval);
- валидатор 0x8dbF: rep 200 → 100 (слэш вдвое, _slashHalf — поражение по
  REJECTED); fee-выплаты не получает;
- казна (Safe): fee 0.02 WORK + procCut/2 0.002 ETH;
- жюри: по 1/3 jurorPool (0.000333… ETH), стейки разблокированы ещё на resolve;
- burnedEth = 0, lockedStakes = 0, openDisputeCount = 0; wid=0 → APPROVED
  (deposit 0, escrow 0, validatorOf сохранён).
Выплаты EOA получены (автор tx 0x9d1c7cb5…/0x1030cd50…, J1/J2/J3
0x9d3fde9f…/0xb08e5c7a…/0xd7bcf51c…). ФИНАЛЬНАЯ SOLVENCY: balance 1.502 ETH
= 1.5 стейки + 0.002 (fee Safe); WORK balance 0.02 = totalTokenObligations
0.02 (fee Safe). Всё сходится без остатка.

**ОСТАЛОСЬ (гигиена, не блокирует):**
- ✅ Вывод fee из Safe — сделано 20.12: script/SafeWithdrawFees.s.sol (2
  Safe-tx: withdraw() + withdrawToken(), подписи 0x3963+0x5735, nonce 18→20).
  После: pendingWithdrawals(Safe)=0, pendingTokenWithdrawals(Safe)=0,
  totalPendingEth=0, totalTokenObligations=0; реестр: ETH 1.5 (только стейки
  J1-3), WORK 0; Safe получил 0.002 ETH + 0.02 WORK.
- ✅ leaveJuror ×3 на 0xe75Db — сделано 20.12: J1 0x2968a2ea…, J2 0x0c3412f0…,
  J3 0x7aab07bb… → пул 0; стейки в pending (pull) → withdraw ×3 (0x99f55a02…,
  0xe1274210…, 0x7ad1760c…) → реестр: balance=0 wei, totalPendingEth=0.
  Полностью пуст: ETH 0, WORK 0, споров 0, пула нет, обязательств нет.
- гигиена VRF-подписки: убрать consumer 0x4E60 (removeConsumer от
  владельца подписки 0x5735) и лишний native-баланс — последний пункт.

**PS-УРОК 14.12 (PowerShell):** переменные регистронезависимы — `foreach
($n in …)` ЗАТЕНЯЕТ `$N` (адрес реестра): внутри цикла cast получает
TO=1/2/3. Мульти-sender батчи — БЕЗ циклов (по одному блоку на адрес),
либо не называть loop-переменную `$n`/`$N`.

**ИНЦИДЕНТ did=3 (0x4E60) ЗАКРЫТ 14.12.** resolveDispute(3) tx
0xe14f7b5136e5700cfa7014c1b829619b587e507be3ce4b8d63f486be3f55275f →
CANCELLED (жюри не явилось, openDisputeCount=0): burnedEth 1.505 ETH =
1.5 (стейки J1-3, операторская ошибка коммитов от 11.12) + 0.005 (winnerHalf);
автору unallocated 0.002 → pendingWithdrawals 0.022 (0.02 депозит wid=1 +
0.002), withdraw() tx 0x992257aaca…92880. lockedStakes=0, juryPoolSize=0.
**0x4E60 → АРХИВ** (споров нет, пул пуст; REP не выводится — per-registry).

### 3c-архив: СЕССИЯ 10.12 ВЕЧЕР — находка (впоследствии опровергнута)

**ЧТО ПРОИЗОШЛО (10.12 вечер):**
1. LINK-заливка решила «мёртвый оракул»: подписке нужен баланс LINK > 0
   (native-only подписки оракул СКИПАЕТ молча — запросы принимаются, никогда
   не исполняются). 20 LINK через
   `LINK.transferAndCall(coord, 20e18, abi.encode(subId))` → исполнения
   мгновенные. Нативный баланс НЕ важен для пикапа (0.0001 ETH спишется
   при исполнении). callbackGasLimit=400k НЕ проблема: запрос исполнен
   success=true. Редеплой 0xe75Db (1.5M) был не обязателен, но пусть живёт.
2. Спор did=2 (реестр 0x4E60) — окно закрылось без слова (до LINK), отменён
   (депозит возвращён). Переоткрыт did=3... хронология спутана: итог —
   **did=3 на 0x4E60: OPEN, juryAssigned=true, жюри =
   [0x0000000000000000000000000000000000000020,
    0x0000000000000000000000000000000000000003, 0xF272e572…96E4]**.
3. **БАГ:** 0x20 и 0x3 — мусорные адреса (не в пуле, stake=0, rep=0,
   isJuror=false). Пул при этом чистый: activeJurors=[J1, J2, J3] (0x3E25,
   0x96d5, 0xF272), poolSize=3. Локальная симуляция выбора (Fisher-Yates из
   V6 кода, seed=слово 1.708e76, did=3, round=0, address(this)=0x4E60,
   eligible=[J1,J2,J3]) даёт ЧИСТУЮ перестановку [J3, J2, J1]. На цепи —
   мусор. Значит eligible на цепи содержал мусор → activeJurors содержал
   мусор на момент assign → следов churn'а пула (leaveJuror J2 удался,
   J1/J3 упали DisputeWindowOpen, затем re-join ×3 при J1/J3 isJuror=true →
   становились? — восстановить по событиям).
4. Спор did=3 продолжаться не может (мусорные арбитры не проголосуют) —
   quorum fail → resolve → CANCELLED с возвратами. Средства не теряются.

**ПЛАН НА 11.12 (10.12; выполнен/скорректирован 11.12 — см. вердикт выше):**
1. **Расследование бага (P0):**
   - События пула на 0x4E60: `cast logs --from-block 12309000 --to-block
     latest --address 0x4E60… <sig JurorJoined/JurorLeft> --rpc-url <rpc>`
     — восстановить точный порядок join/leave/успехов-неудач.
   - Repro-тест в Foundry: точная последовательность (becomeJuror ×3 →
     leaveJuror с блокировкой окна у двоих → re-join ×3 → forced seed через
     SeedOverrideRegistry-паттерн) → если жюри=[мусор] — баг
     воспроизводится. Смотреть swap-pop в leaveJuror + индексы
     activeJurors + swap-remove в assignJury.
   - Если P0 подтверждён: фикс + тесты + слазить slither. НЕ mainnet
     до фикса. База V6.11 байт-в-байт не трогать до фикса.
2. **Чистка did=3:** автор вызывает `cancelDispute(3)` (окно reject wid=1
   истекает 11.12 ~13:0x UTC — после этого cancel разрешён; если
   DisputeWindowOpen — ждать окно). Возвраты в pendingWithdrawals автора →
   `withdraw()`.
3. **0xe75Db (реестр с 1.5M):** очередь REP ×5 СОЗРЕЛА (eta 1796901584+
   ~11.12 01:36 UTC). Исполнить: `forge script
   script/SafeExecuteRepGrants.s.sol --rpc-url
   https://gateway.tenderly.co/public/sepolia --private-key
   $env:PRIVATE_KEY --broadcast --slow` (REGISTRY в скрипте УЖЕ 0xe75Db,
   targets 5 адресов УЖЕ расширены). rep станет 200/200/100×3.
4. **Решение по реестрам:** если баг в базовом V6.11 — фиксят код, новый
   деплой поверх (REP на 0xe75Db уже зрелый — 0xe75Db становится главным;
   0x4E60 — архив: стейки арбитров вывести leaveJuror+withdraw).
   Фронт CONTRACT_ADDRESS — за реестром.
5. **Повторный смоук** после фикса: полный цикл на актуальном реестре
   (схема: регистрация → работа → reject → спор → ensure → LINK-подписка
   исполняет за минуты → assignJury → жюри из слова → commit/reveal →
   resolve). Сверка solvency.
6. **Гигиена:** подписка 0xfc4314d3…abe5: 20 LINK + ~0.2 ETH native, owner
   0x5735, consumers [0x4E60, 0xe75Db] — после финального выбора реестра
   убрать лишнего consumer (removeConsumer) и лишний ETH.

**КОМАНДЫ/АДРЕСА БЕЗ ПЕРЕСЧЁТА:**
- Реестры: 0x4E60ac7b…71CA (старый, REP готов, баг-жюри в did=3),
  0xe75Db629…f033 (новый 1.5M, REP зреет/зрел, пустой).
- Подписка VRF: uint256 subId
  0xfc4314d3460ae4a02fbd3f723f13166bbc7561a2e3b4fe4ec2f75ad0ce7dabe5,
  owner 0x5735…, координатор 0x9DdfaCa8183c41ad55329BdeeD9F6A8d53168B1B,
  keyHash 0x787d74ca…77ae, LINK 0x779877A7…4624789.
- Ключи в .env: PRIVATE_KEY(0x5735/owner+sub-owner), AUTHOR_PK(0x3963),
  VALIDATOR_PK(0x8dbF), JUROR1-3_PK. Балансы арбитров после recovery:
  0.56/1.10/0.56 ETH.
- Старые requestId (orphan слова, слово бесполезно для отменённых споров):
  0x72427679…baa, 0x9d04b641…b74d, 0x3d1b44d3…ac20, 6.933e76 (ensure(4)
  по несуществующему спору).
- Safe: 0x4C6E76…354a, nonce ~13+. Скрипты: SafeExecuteRepGrants,
  SafeQueueRepGrants (REGISTRY=0xe75Db), DeployVRF (VRF_SUB_ID env).
- Ошибки-маркеры: DisputeWindowOpen (окно reject), TimelockNotReady,
  NothingToRetry (очередь пуста/не тот реестр), DisputeWindowClosed,
  ProjectInactive.
- **Live-смоук, прe-dispute готово (08.12):** pid=2 (reward 1 WORK в эскроу,
  deposit 0.001 ETH, fee 200; первые два проекта pid=0/1 — брак автора сессии:
  depositAmount передавался 1e18 вместо 1e15, вылечено
  setProjectActive(false)+withdrawToken+перерегистрация), wid=0 от `0x3963`
  (0.001 ETH), REJECT от `0x8dbF` (addValidator сделан). Окно спора 24 ч.
  Блокеры: (1) арбитрам нужен стейк 0.5 ETH — кошельки JUROR1-3 пополнить до
  ≥0.52 ETH (сейчас ~0.01), (2) Safe-батч executeRepGrant ×3 после
  readyAt=1796745264, затем becomeJuror ×3 (JUROR_PK из .env), спор от автора
  (депозит 0.01 ETH), ensureVrfSeed → исполнение оракула → assignJury.
- REP-гранты для смоука: **батч 1 исполнен** tx `0xcf11a3e0…` (queue ×2) и
  **батч 2 исполнен** tx `0x6c12c73b…` (блок 12283192, Safe-nonce=5,
  исполнитель `0x8dbF…`): `executeRepGrant` — rep `0x8dbF…`=200,
  `0x3963…`=200 (валидатор и автор готовы). Арбитры JUROR1-3
  (0x3E25…/0x96d5…/0xF272…) — queueRepGrant(100), readyAt =
  **1796745264 ≈ 08.12 ~13:54 UTC**. 8 декабря: Safe-батч `executeRepGrant`
  ×3 (calldata `0x180ce1db…` для трёх адресов) → полный живой цикл.
- **executeRepGrant ×3 исполнены 08.12** (script/SafeExecuteRepGrants.s.sol:
  EIP-712 подписи двух владельцев собраны vm.sign, execTransaction через
  --slow; rep JUROR1-3 = 100). Остаток смоука: ETH на стейки арбитров
  (0.5 ETH × 3 — JUROR-кошельки не пополнены, ~0.01-0.06 ETH) → becomeJuror
  ×3 → спор → ensureVrfSeed → исполнение Chainlink → жюри → голоса.

### 3d. АРХИВ V6.10.1 — реестр 0x755f709d780c37B7A72ab1aD40be2BF82bf36528 (15.12)

**РЕШЕНИЕ 15.12: 0x755f → АРХИВ, ownership на Safe НЕ переводим** (owner = EOA
0x5735, остаётся так — архив). Причина: это V6.10.1 (runtime 21 350 B, без
VRF и без паузы) — главный реестр теперь **0xe75Db (SeedVRFRegistry,
owner = Safe 0x4C6E… 2-of-3)**. Запланированный Safe `0x4C8E76a5…354a` НЕ
развёрнут (код 0 B) — и не нужен: реальный Safe `0x4C6E…` уже владеет
VRF-реестрами. **НЕ ИСПОЛЬЗОВАТЬ ДЛЯ НОВЫХ ТЕСТОВ.**

Состояние на момент архивации (проверено 15.12): disputeCount=2 (оба
CANCELLED, инициатор 0x5735), wid=0 APPROVED_PENDING, juryPoolSize=3,
burnedEth=0, totalPendingEth=0.021, totalTokenObligations=1 WORK.

**Гигиена ИСПОЛНЕНА 15.12 (реестр пуст):**
- `finalizeWork(0)` tx 0xec821f88… → эскроу 1 WORK в pendingTokenWithdrawals
  автора 0.5735;
- `withdraw()` tx 0x3b1dea72… → 0.021 ETH автору;
- `withdrawToken()` tx 0x7af20291… → 1 WORK автору;
- `leaveJuror` ×3 (0x8dbF tx 0xb661e3e3…, 0x3963 tx 0x7216f654…, 0x5735 tx
  0xe81fc7a9…) — пул = 0, стейки по 0.5 ETH возвращены каждому;
- `withdraw()` ×3 (0x843fed5a…, 0x0f88e122…, 0xe2c64639…) — стейки выведены.
ФИНАЛ: balance = 0 wei, totalPendingEth = 0, totalTokenObligations = 0,
token balance = 0, pool = 0. Реестр девствен.

### 4. Решение по UUPS-прокси — РЕШЕНО 2026-12-04: вариант A (без прокси)

Для mainnet v1 — чистый деплой, UUPS отложен до реальной потребности.
Аргументы (проверены по фактам проекта):
- Размер: runtime 21 953 B, запас 2 623 B. Полный OZ-UUPS (+8 KB) не влезает
  в лимит EIP-170 24 576 B вообще; кастомный минимальный (+1.5–2 KB) сжимает
  запас до ~600–1100 B — каждый будущий фикс упирается в стену.
- Апгрейд-функция = главная цель атакующего (законный доступ ко всему escrow).
- Мигрировать нечего: disputeCount=0, старт с чистого реестра.
- Константы зашиты в байткод — «апгрейд» не меняет параметры без редеплоя.
- Осознанный минус: нет owner-sweep → критический баг с застрявшими средствами
  = только редеплой+миграция. Митигация: инварианты, slither-снапшот перед
  деплоем, внешний аудит перед mainnet.

### 5. Чистый mainnet-деплой (после 2-4)

1. Создать ветку `mainnet`, `.env.mainnet` (в git не попадает).
2. RPC mainnet (не publicnode — у него проблемы с block-number; Erigon
   локальный на `:8545` — годится, он же mainnet).
3. Деплой: `forge script script/DeployV6.s.sol --rpc-url <mainnet> --broadcast --slow`.
4. Сразу после деплоя: owner → Safe (п.2), MINTER hygiene (скрипт делает),
   верификация, обновление фронт-конфига.
5. Проверки из PROTOCOL.md этапов 4-6 — только чтение + pause-цикл.

### 6. Гигиена

- Приватные ключи — только в `.env*` (gitignored), не в чатах/скриншотах.
- `slither-v6-report.txt` перегенерировать перед каждым следующим деплоем.
- Порт 8545 занят локальным Erigon mainnet — форки Foundry поднимать на 8546+.
- RPC Sepolia: publicnode рабочий, но кривой `eth_blockNumber`; Tenderly
  gateway стабильнее. drpc/rpc2.sepolia.org — не использовать.

## Контактные точки для нового сеанса

- Foundry: `C:\Users\Gringo\.foundry\bin` (не в PATH — добавлять к $env:Path).
- Python: 3.13, slither 0.11.6 установлен в Roaming Scripts
  (`& "$env:APPDATA\Python\Python313\Scripts\slither.exe"`).
- Windows-консоль глючит на кириллице (interleaved вывод) — верить
  структурным проверкам (python/grep), а не «увиденному».
- Etherscan API ключ — в `.env` (ETHERSCAN_API_KEY).
