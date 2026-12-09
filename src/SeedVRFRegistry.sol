// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {WorkRegistryV6} from "./WorkRegistryV6.sol";

/// @notice Минимальный интерфейс VRFCoordinatorV2_5 (subscription-модель, v2.5).
/// @dev Порядок полей структуры и сигнатуры сверены с ВЕРИФИЦИРОВАННЫМ
///      координатором Sepolia 0x9DdfaCa8183c41ad55329BdeeD9F6A8d53168B1B
///      (ABI via Etherscan, 2026-12-04): subId — uint256 (в v2 был uint64),
///      extraArgs — bytes (кодирует nativePayment). Функции управления
///      подпиской (createSubscription/addConsumer/fundSubscriptionWithNative)
///      нужны только тестам/скриптам — контракт их не вызывает.
///      Целенаправленно НЕ наследуем VRFConsumerBaseV2Plus из
///      chainlink-evm: его ConfirmedOwner конфликтует с OZ Ownable
///      (двойной owner()) — вместо этого копируем его 10-строчный guard.
interface IVRFCoordinatorV2_5 {
    struct RandomWordsRequest {
        bytes32 keyHash;
        uint256 subId;
        uint16 requestConfirmations;
        uint32 callbackGasLimit;
        uint32 numWords;
        bytes extraArgs;
    }

    function requestRandomWords(RandomWordsRequest calldata req) external returns (uint256 requestId);
}

/// @title SeedVRFRegistry — WorkRegistryV6 с seed'ом жюри от Chainlink VRF v2.5.
/// @notice Решение по архитектуре (NEXT_STEPS п.3, 2026-12-04): VRF v2.5,
///         сначала live на Sepolia (координатор 0x9DdfaCa8…68B1B жив,
///         подписка создаётся/финансируется on-chain), затем mainnet.
///         Старый координатор 0x8103b0a8… из раннего плана — мёртвый путь
///         (это Goerli-адрес; VRF v2 отключается в 11.2026).
///
/// Поток: openDispute (как в базе) -> `ensureVrfSeed(did)` (кто угодно,
/// отдельная tx) -> слово приходит колбэком -> assignJury.
/// Такая схема (запрос вне assignJury) принципиальна:
/// 1) запись о запросе должна пережить реверт assignJury, пока слово
///    не пришло — иначе реверт откатил бы и сам запрос (тупик);
/// 2) LINK/ETH не тратятся на споры, закрытые до assignJury;
/// 3) контракт не переопределяет openDispute/appeal: solc 0.8.24 не
///    резолвит super-вызовы внешних функций с calldata-параметрами
///    (error 9582), а привязка запроса к раунду спора решает инвалидацию
///    старого seed'а без переопределения апелляции. Базовый V6.11 остаётся
///    нетронутым байт-в-байт.
///
/// Политика seed'а (осознанный дизайн, "VRF-фоллбэк при неуплате"):
/// - слово актуального раунда исполнено -> seed = слово VRF;
/// - запрос в полёте / не сделан        -> assignJury ревертит
///                                         PendingVrfSeed (окно SeedExpired
///                                         даёт отмена спора);
/// - запрос не удался (нет средств      -> vrfFallbackOf[disputeId] для
///   в подписке, consumer не добавлен)     актуального раунда: seed =
///                                         blockhash(seedBlock) как в V6.11.
contract SeedVRFRegistry is WorkRegistryV6 {
    // ============================== VRF ==============================
    /// @dev Адрес координатора (immutable — вшит в байткод).
    address public immutable vrfCoordinator;
    /// @dev Subscription ID v2.5 (uint256 — отличается от v2).
    uint256 public immutable vrfSubId;
    /// @dev Хэш публичного ключа оракула (Sepolia 500 gwei:
    ///      0x787d74ca…77ae; для mainnet сверять с live-доками на деплой).
    bytes32 public immutable vrfKeyHash;
    /// @dev true = оплата из нативного баланса подписки (extraArgs
    ///      nativePayment=true); false = LINK (extraArgs пуст — дефолт
    ///      координатора). Нативная оплата проще в тестнете: не нужен LINK.
    bool public immutable vrfNativePayment;

    /// @dev Минимум подтверждений (mainnet config: minimumRequestConfirmations = 3).
    uint16 private constant VRF_REQ_CONFIRMATIONS = 3;
    /// @dev Газ колбэка. 400k был ПРОПУЩЕН оракул-джобом (запросы висели
    ///      вечно при живой сети: чужие с 500k/1.5M исполнялись за минуты).
    ///      1.5M — значение, подтверждённое исполнениями на этом координаторе.
    uint32 private constant VRF_CALLBACK_GAS = 1_500_000;

    /// @dev extraArgs: EXTRA_ARGS_V1_TAG (keccak("VRF ExtraArgsV1")[:4] =
    ///      0x92fd1338) ++ abi.encode(nativePayment). Всегда тегируем —
    ///      официальный мок с пустыми extraArgs паникует на декоде, а
    ///      реальный координатор трактует пустые как nativePayment=false.
    bytes private constant LINK_EXTRA_ARGS =
        hex"92fd13380000000000000000000000000000000000000000000000000000000000000000";
    bytes private constant NATIVE_EXTRA_ARGS =
        hex"92fd13380000000000000000000000000000000000000000000000000000000000000001";

    /// @dev disputeId => requestId последнего запроса. Ноль = нет запроса.
    mapping(uint256 => uint256) public vrfRequestIdOf;
    /// @dev disputeId => VRF недоступен для этого раунда (деградация).
    mapping(uint256 => bool) public vrfFallbackOf;
    /// @dev disputeId => раунд, к которому относится запрос/фоллбэк.
    ///      Апелляция увеличивает d.round — старый seed становится stale.
    mapping(uint256 => uint8) public vrfRoundOf;
    /// @dev requestId => случайное слово. Ноль = ещё не исполнено.
    mapping(uint256 => uint256) public vrfWordOf;

    event VrfRequested(uint256 indexed disputeId, uint256 indexed requestId, uint8 round);
    event VrfFulfilled(uint256 indexed requestId, uint256 word);
    event VrfFallback(uint256 indexed disputeId, uint8 round);

    error OnlyCoordinator();
    error PendingVrfSeed();
    error AlreadyRequested();

    constructor(
        address _workToken,
        address _owner,
        address _coordinator,
        uint256 _subId,
        bytes32 _keyHash,
        bool _nativePayment
    ) WorkRegistryV6(_workToken, _owner) {
        if (_coordinator == address(0)) revert ZeroAddress();
        vrfCoordinator = _coordinator;
        vrfSubId = _subId;
        vrfKeyHash = _keyHash;
        vrfNativePayment = _nativePayment;
    }

    // ========================= ЗАПРОС SEED ===========================

    /// @notice Запрашивает случайность VRF для текущего раунда спора.
    ///         Permissionless: фронт/кипер/инициатор — любой может позвать.
    ///         Повторный вызов для того же раунда ревертит; после апелляции
    ///         (новый раунд) разрешён свежий запрос.
    /// @dev Координатор доверенный (immutable) — reentrancy-guard не нужен.
    function ensureVrfSeed(uint256 disputeId) external {
        uint8 round = disputes[disputeId].round;
        if (vrfRoundOf[disputeId] == round && (vrfRequestIdOf[disputeId] != 0 || vrfFallbackOf[disputeId])) {
            revert AlreadyRequested();
        }
        // try/catch: неуплата / нет подписки / consumer не добавлен НЕ должны
        // валить флоу — осознанный фоллбэк на blockhash (см. natsec контракта).
        try IVRFCoordinatorV2_5(vrfCoordinator).requestRandomWords(
            IVRFCoordinatorV2_5.RandomWordsRequest({
                keyHash: vrfKeyHash,
                subId: vrfSubId,
                requestConfirmations: VRF_REQ_CONFIRMATIONS,
                callbackGasLimit: VRF_CALLBACK_GAS,
                numWords: 1,
                extraArgs: vrfNativePayment ? NATIVE_EXTRA_ARGS : LINK_EXTRA_ARGS
            })
        ) returns (uint256 requestId) {
            vrfRoundOf[disputeId] = round;
            // настоящий координатор выдаёт id >= 1; ноль не записываем
            // (зарезервирован как "нет запроса") — фиксируем фоллбэк.
            if (requestId != 0) {
                vrfRequestIdOf[disputeId] = requestId;
                emit VrfRequested(disputeId, requestId, round);
            } else {
                vrfFallbackOf[disputeId] = true;
                emit VrfFallback(disputeId, round);
            }
        } catch {
            vrfRoundOf[disputeId] = round;
            vrfRequestIdOf[disputeId] = 0;
            vrfFallbackOf[disputeId] = true;
            emit VrfFallback(disputeId, round);
        }
    }

    // ========================== VRF CALLBACK ==========================

    /// @dev Эквивалент VRFConsumerBaseV2Plus.rawFulfillRandomWords: вызывается
    ///      только координатором (proof verification на его стороне).
    ///      Поздние слова устаревших раундов безвредны: ключом актуальности
    ///      служит vrfRoundOf, а не сам факт исполнения.
    function rawFulfillRandomWords(uint256 requestId, uint256[] calldata randomWords) external {
        if (msg.sender != vrfCoordinator) revert OnlyCoordinator();
        // 0 зарезервирован как "не исполнено" — слово 0 (вероятность 2^-256)
        // мапим в 1.
        uint256 word = randomWords[0];
        if (word == 0) word = 1;
        vrfWordOf[requestId] = word;
        emit VrfFulfilled(requestId, word);
    }

    // ============================ SEED ================================

    /// @dev Наследует базовую семантику _seed: единственный источник
    /// случайности для assignJury.
    function _seed(uint256 disputeId) internal view override returns (uint256) {
        uint8 round = disputes[disputeId].round;
        if (vrfRoundOf[disputeId] != round) revert PendingVrfSeed(); // stale: нужен ensure нового раунда

        uint256 requestId = vrfRequestIdOf[disputeId];
        if (requestId != 0) {
            uint256 word = vrfWordOf[requestId];
            if (word != 0) return word;
            // Запрос жив, слово не пришло: ждём VRF. Если он не придёт вовсе
            // (подписка осушена после запроса), окно SeedExpired разрешает
            // cancelDispute -> переоткрытие — средства не зависают.
            revert PendingVrfSeed();
        }
        if (vrfFallbackOf[disputeId]) {
            return uint256(blockhash(disputes[disputeId].seedBlock));
        }
        revert PendingVrfSeed(); // раунд актуален, но запрос ещё не сделан
    }
}
