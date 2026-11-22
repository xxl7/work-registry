// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";

/// @title WorkRegistryV6
/// @notice Реестр работ, репутации и споров с commit-reveal жюри.
/// @dev Все ETH- и ERC20-выплаты выполняются по pull-схеме
///      (pendingWithdrawals / pendingTokenWithdrawals), чтобы сбой перевода
///      не блокировал разрешение спора и не запирал стейки арбитров.
///      Награды работ финансируются эскроу владельца проекта в WORK,
///      а не минтом: approve списывает reward из project.rewardEscrow.
contract WorkRegistryV6 is Ownable2Step, ReentrancyGuard {
    using SafeERC20 for IERC20;

    // =====================================================================
    // КОНСТАНТЫ
    // =====================================================================
    uint256 public constant VALIDATOR_REP    = 100;
    uint256 public constant MIN_JURY_REP     = 50;
    uint256 public constant JURY_SIZE        = 3;
    /// @dev Жёсткий предел пула: гарантирует, что выбор жюри и удаление
    ///      арбитра не выйдут за лимит газа блока.
    uint256 public constant MAX_JURORS       = 200;

    uint256 public constant DISPUTE_WINDOW   = 24 hours;
    uint256 public constant MAX_REWARD       = 1000 ether;
    uint16  public constant MAX_FEE_BPS      = 200;
    /// @dev Депозит спора = 0.5% от награды проекта (в пределах min/max).
    ///      Решение A: потолок поднят с 1 ETH до 5 ETH, чтобы cap не ломал
    ///      пропорцию во всём разрешённом диапазоне наград. 0.5% от
    ///      MAX_REWARD (1000 ETH) = 5 ETH, то есть внутри лимита
    ///      registerProject() соотношение всегда 1:200, а cap срабатывает
    ///      только на границе (reward == MAX_REWARD). Прежний cap 1 ETH
    ///      включался уже при reward > 200 ETH и превращал 0.5% в 0.1%
    ///      на верхнем конце — депозит переставал масштабироваться с
    ///      величиной спора.
    uint256 public constant DISPUTE_DEPOSIT_BPS = 50;
    uint256 public constant MIN_DISPUTE_DEPOSIT = 0.01 ether;
    uint256 public constant MAX_DISPUTE_DEPOSIT = 5 ether;
    /// @dev Таймлок на выдачу репутации: owner не может выдать rep мгновенно.
    uint256 public constant REP_GRANT_DELAY  = 2 days;
    uint256 public constant REP_AUTHOR_OK    = 30;
    uint256 public constant REP_VALIDATOR_OK = 1;

    uint256 public constant JUROR_STAKE      = 0.05 ether;
    uint256 public constant COMMIT_WINDOW    = 2 days;
    uint256 public constant REVEAL_WINDOW    = 1 days;
    /// @dev Доля депозита спора, идущая в пул наград жюри (50%).
    uint256 public constant JUROR_REWARD_BPS = 5000;
    /// @dev Доля депозита спора, возвращаемая победившей стороне (50%).
    uint256 public constant WINNER_SHARE_BPS = 5000;

    /// @dev Задержка в блоках до блока-источника случайности (blockhash).
    uint256 public constant SEED_DELAY  = 5;
    /// @dev Окно в блоках, в течение которого blockhash ещё доступен
    ///      (EVM хранит хэши только последних 256 блоков).
    uint256 public constant SEED_WINDOW = 240;

    uint256 public constant MAX_TOTAL_SUPPLY = 100_000_000 ether;

    IERC20 public immutable workToken;

    // =====================================================================
    // ПРОЕКТЫ
    // =====================================================================
    /// @dev mode и difficulty сохранены как метаданные для совместимости ABI
    ///      и UI. На логику контракта они не влияют (валидация делегированная).
    enum ValidationMode { SELF, DELEGATED }

    struct Project {
        address owner;
        uint256 reward;
        uint256 depositAmount;
        uint16  feeBps;
        bool    active;
        ValidationMode mode;
        /// @dev Неизрасходованный эскроу наград в WORK (за вычетом
        ///      уже выданных/зарезервированных под работы).
        uint256 rewardEscrow;
        /// @dev Проект создан в escrow-режиме (все проекты после V7).
        bool    escrowed;
    }

    uint256 public projectCount;
    mapping(uint256 => Project) public projects;

    // =====================================================================
    // РАБОТЫ
    // =====================================================================
    enum WorkStatusV6 { NONE, PENDING, APPROVED_PENDING, APPROVED, REJECTED, DISPUTED }

    struct Work {
        uint256 projectId;
        address author;
        string  uri;
        uint8   difficulty;
        WorkStatusV6 status;
        uint256 deposit;
        address validatorOf;
        uint256 escrow;
    }

    uint256 public workCount;
    mapping(uint256 => Work) public works;
    mapping(uint256 => uint256) public workDisputeWindowEnd;

    // =====================================================================
    // РЕПУТАЦИЯ
    // =====================================================================
    mapping(address => uint256) public rep;
    mapping(uint256 => mapping(address => bool)) public isValidator;
    /// @dev Репутация за одобрение работы начислена ровно один раз.
    mapping(uint256 => bool) public repGranted;
    /// @dev Сколько раз для работы фактически начислялся approval-rep.
    ///      Только для наблюдаемости/инварианта: в логике не участвует,
    ///      всегда 0 или 1.
    mapping(uint256 => uint8) public repGrantCount;

    struct RepGrant {
        uint256 amount;
        uint256 eta;
    }
    mapping(address => RepGrant) public pendingRepGrants;

    // =====================================================================
    // ПУЛ АРБИТРОВ
    // =====================================================================
    address[] public activeJurors;
    mapping(address => bool) public isJuror;
    mapping(address => uint256) public jurorStake;

    // =====================================================================
    // СПОРЫ
    // =====================================================================
    enum DisputeStatus { NONE, OPEN, RESOLVED_AUTHOR, RESOLVED_VALIDATOR, CANCELLED }

    struct Dispute {
        uint256 workId;
        address initiator;
        string  reasonURI;
        uint256 createdAt;
        uint256 commitDeadline;
        uint256 revealDeadline;
        DisputeStatus status;
        uint256 votesForAuthor;
        uint256 votesForValidator;
        /// @dev Блок, хэш которого используется как источник случайности.
        uint256 seedBlock;
        /// @dev Жюри выбрано и стейки зарезервированы; голосование открыто.
        bool juryAssigned;
        /// @dev Статус работы на момент открытия спора (для CANCELLED).
        WorkStatusV6 priorStatus;
        /// @dev Фактический депозит спора (масштабируется от награды).
        uint256 deposit;
        address[JURY_SIZE] jury;
        mapping(address => bytes32) commits;
        mapping(address => bool) revealed;
    }

    uint256 public disputeCount;
    mapping(uint256 => Dispute) public disputes;

    // =====================================================================
    // БЕЗОПАСНОСТЬ И УЧЁТ СРЕДСТВ
    // =====================================================================
    mapping(address => uint256) public pendingWithdrawals;
    mapping(address => uint256) public pendingTokenWithdrawals;

    /// @dev Стейк, зарезервированный под конкретный активный спор.
    ///      Один арбитр может участвовать только в одном споре одновременно.
    mapping(address => uint256) public lockedStakes;
    /// @dev Сумма всех lockedStakes. Держится равной сумме по арбитрам;
    ///      проверяется инвариантом invariant_LockedStakesAccounting.
    uint256 public totalLockedStakes;

    mapping(uint256 => bool) public disputeResolved;
    /// @dev Награда по работе выплачена (ровно один раз).
    mapping(uint256 => bool) public rewardPaid;
    /// @dev Отложенная награда: эскроу проекта не хватило при разрешении
    ///      спора. Забирается через claimReward() после topUpRewardEscrow.
    mapping(uint256 => uint256) public pendingReward;
    /// @dev Сумма pendingReward по всем работам проекта. Растёт, когда
    ///      награда откладывается, и уменьшается в claimReward. Пока
    ///      значение > 0, проект нельзя деактивировать: иначе остаток
    ///      эскроу вернулся бы владельцу, а обязательство перед автором
    ///      осталось бы без выделенного бэкинга. Проверяется инвариантом
    ///      invariant_PendingRewardBacked.
    mapping(uint256 => uint256) public pendingRewardByProject;
    /// @dev Число незакрытых споров по проекту. Деактивация запрещена,
    ///      пока оно > 0: разрешение спора после деактивации могло бы
    ///      отложить награду проекту, который уже не имеет эскроу.
    ///      Проверяется инвариантом invariant_DeactivationRespectsPendingReward.
    mapping(uint256 => uint256) public openDisputesByProject;

    /// @dev Историческая метрика минта наград. При эскроу-модели награды
    ///      не минтится, поэтому остаётся 0; MAX_TOTAL_SUPPLY сохранён как
    ///      публичный предел предложения токена.
    uint256 public totalMinted;

    /// @dev Сумма всех ETH-обязательств перед пользователями.
    ///      Растёт в _credit, уменьшается в withdraw; проверяется
    ///      инвариантом invariant_EthSolvency.
    uint256 public totalPendingEth;

    /// @dev Сумма всех WORK-обязательств перед пользователями:
    ///      project.rewardEscrow + work.escrow + pendingTokenWithdrawals.
    ///      Растёт при внешнем пополнении эскроу (registerProject,
    ///      topUpRewardEscrow) и в _creditToken; уменьшается при
    ///      withdrawToken и при переводе эскроу в pendingTokenWithdrawals
    ///      (там _creditToken снова прибавит сумму, поэтому источник
    ///      вычитается отдельно). Проверяется invariant_TokenSolvency.
    ///
    ///      Оговорка: running-sum считает номинальные суммы. При
    ///      fee-on-transfer/rebasing токене фактический баланс может быть
    ///      меньше (S-9); stray-токены, наоборот, увеличивают баланс, не
    ///      создавая обязательств. Инвариант проверяет только
    ///      balance >= obligations.
    uint256 public totalTokenObligations;

    // =====================================================================
    // СОБЫТИЯ
    // =====================================================================
    event ProjectRegistered(uint256 indexed projectId, address indexed owner, uint256 reward, uint16 feeBps, ValidationMode mode);
    event ProjectActiveSet(uint256 indexed projectId, bool active);
    event ValidatorAdded(uint256 indexed projectId, address indexed validator);
    event ValidatorRemoved(uint256 indexed projectId, address indexed validator);
    event RepGranted(address indexed user, uint256 amount);
    event RepGrantQueued(address indexed user, uint256 amount, uint256 eta);
    event RepGrantCancelled(address indexed user);
    event WorkSubmitted(uint256 indexed workId, uint256 indexed projectId, address indexed author, uint256 deposit);
    event WorkApprovedPending(uint256 indexed workId, address indexed validator, uint256 disputeWindowEnd, uint256 escrow);
    event WorkRejected(uint256 indexed workId, address indexed validator);
    event WorkFinalized(uint256 indexed workId, address indexed author, uint256 payout, uint256 fee);
    event RewardDeferred(uint256 indexed workId, address indexed author, uint256 amount);
    event RewardEscrowFunded(uint256 indexed projectId, uint256 amount);
    event RewardEscrowToppedUp(uint256 indexed projectId, uint256 amount);
    event RewardEscrowRefunded(uint256 indexed projectId, uint256 amount);
    event DisputeOpened(uint256 indexed disputeId, uint256 indexed workId, address indexed initiator, string reasonURI);
    event JuryAssigned(uint256 indexed disputeId, address juror1, address juror2, address juror3);
    event DisputeCancelled(uint256 indexed disputeId, uint256 refund);
    event DisputeResolved(uint256 indexed disputeId, DisputeStatus status, uint256 votesForAuthor, uint256 votesForValidator);
    event RepSlashed(address indexed user, uint256 amount);
    event TreasuryPaid(uint256 indexed workId, uint256 amount);
    event JurorJoined(address indexed juror, uint256 stake);
    event JurorLeft(address indexed juror);
    event VoteCommitted(uint256 indexed disputeId, address indexed juror);
    event VoteRevealed(uint256 indexed disputeId, address indexed juror, bool supportAuthor);
    event JurorSlashed(address indexed juror, uint256 amount);
    event Withdrawn(address indexed user, uint256 amount);
    event TokenWithdrawn(address indexed user, uint256 amount);
    event RewardPaid(uint256 indexed workId, address indexed author, uint256 payout, uint256 fee);

    // =====================================================================
    // ОШИБКИ
    // =====================================================================
    error NotProjectOwner();
    error NotAValidator();
    error CannotValidateOwnWork();
    error ProjectInactive();
    error FeeTooHigh();
    error InvalidStatus();
    error WrongDeposit();
    error DisputeWindowClosed();
    error DisputeWindowOpen();
    error NotAuthorOrOwner();
    error RepTooLow();
    error AlreadyVoted();
    error VotingClosed();
    error DisputeNotOpen();
    error TransferFailed();
    error NothingToRetry();
    error NotEnoughJurors();
    error NotSelectedAsJuror();
    error InvalidReveal();
    error AlreadyRevealed();
    error StakeLocked();
    error NothingToWithdraw();
    error RewardTooHigh();
    error RewardTooLow();
    error JuryPoolFull();
    error AlreadyJuror();
    error ZeroAddress();
    error CannotRenounceOwnership();
    error StakeAccountingError();
    error SeedNotReady();
    error SeedExpired();
    error JuryAlreadyAssigned();
    error JuryNotAssigned();
    error TimelockNotReady();
    /// @dev У пользователя уже есть активная (не исполненная и не
    ///      отменённая) заявка на rep: перезапись запрещена.
    error PendingRepGrantExists();
    /// @dev Эскроу проекта меньше награды: проект не пополнил резерв.
    error InsufficientRewardEscrow();
    /// @dev У проекта есть отложенные награды (pendingReward): деактивация
    ///      запрещена, пока автор не забрал их через claimReward.
    error PendingRewardOutstanding();
    /// @dev У проекта есть незакрытый спор: деактивация запрещена, пока
    ///      спор не разрешён или не отменён.
    error OpenDisputeOutstanding();
    /// @dev Фактически получено меньше, чем отправлено (fee-on-transfer).
    error TokenTransferShortfall(uint256 received, uint256 expected);

    constructor(address _workToken, address _owner) Ownable(_owner) {
        if (_workToken == address(0)) revert ZeroAddress();
        workToken = IERC20(_workToken);
    }

    // =====================================================================
    // ПРОЕКТЫ
    // =====================================================================
    /// @notice Регистрирует проект и резервирует награду в WORK.
    /// @dev Награда не минтится при approve, а списывается из эскроу
    ///      проекта. Поэтому владелец проекта обязан заранее дать approve
    ///      реестру и иметь `reward` на балансе: safeTransferFrom выполняется
    ///      здесь, при регистрации, а в эскроу зачисляется фактический
    ///      прирост баланса (защита от fee-on-transfer).
    function registerProject(uint256 reward, uint256 depositAmount, uint16 feeBps, ValidationMode mode)
        external
        nonReentrant
        returns (uint256 projectId)
    {
        if (feeBps > MAX_FEE_BPS) revert FeeTooHigh();
        if (reward > MAX_REWARD) revert RewardTooHigh();
        if (reward == 0) revert RewardTooLow();

        // Эскроу награды: без предварительного approve вызов ревертится
        // внутри SafeERC20/токена (ERC20InsufficientAllowance). Зачисляем
        // фактический прирост баланса, а не номинал: fee-on-transfer токен
        // иначе создал бы обязательства без бэкинга.
        uint256 received = _pullExact(msg.sender, reward);

        projectId = projectCount++;
        projects[projectId] = Project({
            owner: msg.sender,
            reward: reward,
            depositAmount: depositAmount,
            feeBps: feeBps,
            active: true,
            mode: mode,
            rewardEscrow: received,
            escrowed: true
        });
        totalTokenObligations += received;
        emit RewardEscrowFunded(projectId, received);
        emit ProjectRegistered(projectId, msg.sender, reward, feeBps, mode);
    }

    /// @notice Пополнение эскроу наград проекта.
    /// @dev Без таймлока: только владелец проекта, только pull из его
    ///      кошелька (safeTransferFrom). Пополнение нужно, когда несколько
    ///      работ проекта претендуют на награду или когда эскроу был
    ///      исчерпан раньше, чем закрылась отложенная выплата.
    function topUpRewardEscrow(uint256 projectId, uint256 amount) external nonReentrant {
        if (projects[projectId].owner != msg.sender) revert NotProjectOwner();
        if (amount == 0) revert InvalidStatus();

        uint256 received = _pullExact(msg.sender, amount);
        projects[projectId].rewardEscrow += received;
        totalTokenObligations += received;

        emit RewardEscrowToppedUp(projectId, received);
    }

    /// @notice Включение/выключение проекта.
    /// @dev При деактивации остаток эскроу возвращается владельцу проекта
    ///      через pendingTokenWithdrawals (pull), а не прямым transfer.
    ///      Уже зарезервированные под работы награды (work.escrow) не
    ///      затрагиваются: они списаны из rewardEscrow при approve.
    function setProjectActive(uint256 projectId, bool active) external nonReentrant {
        Project storage p = projects[projectId];
        if (p.owner != msg.sender) revert NotProjectOwner();

        // Деактивация запрещена, пока у проекта есть отложенные награды:
        // возврат эскроу владельцу оставил бы обязательство перед автором
        // без бэкинга. Включение (active == true) не блокируется.
        if (!active && pendingRewardByProject[projectId] > 0) revert PendingRewardOutstanding();
        // Незакрытый спор тоже блокирует деактивацию: его разрешение
        // после возврата эскроу могло бы отложить новую награду.
        if (!active && openDisputesByProject[projectId] > 0) revert OpenDisputeOutstanding();

        p.active = active;

        if (!active && p.rewardEscrow > 0) {
            uint256 refund = p.rewardEscrow;
            p.rewardEscrow = 0;
            // Эскроу уже входил в обязательства; переносим его в
            // pendingTokenWithdrawals без двойного учёта.
            totalTokenObligations -= refund;
            _creditToken(p.owner, refund);
            emit RewardEscrowRefunded(projectId, refund);
        }

        emit ProjectActiveSet(projectId, active);
    }

    function addValidator(uint256 projectId, address validator) external {
        if (projects[projectId].owner != msg.sender) revert NotProjectOwner();
        if (validator == address(0)) revert ZeroAddress();
        if (rep[validator] < VALIDATOR_REP) revert NotAValidator();
        isValidator[projectId][validator] = true;
        emit ValidatorAdded(projectId, validator);
    }

    function removeValidator(uint256 projectId, address validator) external {
        if (projects[projectId].owner != msg.sender) revert NotProjectOwner();
        isValidator[projectId][validator] = false;
        emit ValidatorRemoved(projectId, validator);
    }

    /// @notice Постановка выдачи репутации в таймлок.
    /// @dev Защита от мгновенного создания валидаторов/арбитров при
    ///      компрометации ключа owner. Активную очередь нельзя перезаписать
    ///      или просуммировать: сначала cancelRepGrant, затем новый вызов.
    function queueRepGrant(address user, uint256 amount) external onlyOwner {
        if (user == address(0)) revert ZeroAddress();
        if (amount == 0) revert InvalidStatus();
        if (pendingRepGrants[user].amount != 0) revert PendingRepGrantExists();

        uint256 eta = block.timestamp + REP_GRANT_DELAY;
        pendingRepGrants[user] = RepGrant({amount: amount, eta: eta});
        emit RepGrantQueued(user, amount, eta);
    }

    function cancelRepGrant(address user) external onlyOwner {
        delete pendingRepGrants[user];
        emit RepGrantCancelled(user);
    }

    function executeRepGrant(address user) external nonReentrant {
        RepGrant memory grant = pendingRepGrants[user];
        // Активной очереди нет: либо её никогда не было, либо она уже
        // исполнена/отменена (delete обнуляет и amount, и eta).
        if (grant.eta == 0 || grant.amount == 0) revert NothingToRetry();
        if (block.timestamp < grant.eta) revert TimelockNotReady();

        delete pendingRepGrants[user];
        // Именно += : rep, начисленная за работы через validateWork,
        // должна сохраниться, а не быть перезаписана.
        rep[user] += grant.amount;
        emit RepGranted(user, grant.amount);
    }

    // =====================================================================
    // РАБОТЫ
    // =====================================================================
    function submitWork(uint256 projectId, string calldata uri, uint8 difficulty)
        external
        payable
        returns (uint256 workId)
    {
        Project memory p = projects[projectId];
        if (!p.active) revert ProjectInactive();
        if (msg.value != p.depositAmount) revert WrongDeposit();

        workId = workCount++;
        works[workId] = Work({
            projectId: projectId,
            author: msg.sender,
            uri: uri,
            difficulty: difficulty,
            status: WorkStatusV6.PENDING,
            deposit: msg.value,
            validatorOf: address(0),
            escrow: 0
        });
        emit WorkSubmitted(workId, projectId, msg.sender, msg.value);
    }

    function validateWork(uint256 workId, uint8, uint8, bool approve) external nonReentrant {
        Work storage w = works[workId];
        if (w.status != WorkStatusV6.PENDING) revert InvalidStatus();

        Project storage p = projects[w.projectId];
        if (!p.active) revert ProjectInactive();

        // Владелец проекта и автор не могут валидировать (фикс C-2)
        if (p.owner == msg.sender) revert CannotValidateOwnWork();
        if (w.author == msg.sender) revert CannotValidateOwnWork();
        if (!isValidator[w.projectId][msg.sender]) revert NotAValidator();

        w.validatorOf = msg.sender;

        if (!approve) {
            uint256 dep = w.deposit;
            w.deposit = 0;
            w.status = WorkStatusV6.REJECTED;
            _credit(w.author, dep);
            emit WorkRejected(workId, msg.sender);
            return;
        }

        // Approve: награда резервируется из эскроу проекта (минта нет).
        // Проверка до любых изменений состояния работы: при нехватке
        // эскроу проект обязан пополнить резерв до одобрения.
        uint256 reward = p.reward;
        if (p.rewardEscrow < reward) revert InsufficientRewardEscrow();
        p.rewardEscrow -= reward;

        // Депозит возвращается ДО обнуления (фикс H-3)
        uint256 depositToRefund = w.deposit;
        w.deposit = 0;
        w.status = WorkStatusV6.APPROVED_PENDING;
        w.escrow = reward;
        workDisputeWindowEnd[workId] = block.timestamp + DISPUTE_WINDOW;
        _credit(w.author, depositToRefund);
        _grantApprovalRep(workId);

        emit WorkApprovedPending(workId, msg.sender, workDisputeWindowEnd[workId], reward);
    }

    function finalizeWork(uint256 workId) external nonReentrant {
        Work storage w = works[workId];
        if (w.status != WorkStatusV6.APPROVED_PENDING) revert InvalidStatus();
        if (disputeResolved[workId]) revert InvalidStatus();
        if (block.timestamp <= workDisputeWindowEnd[workId]) revert DisputeWindowOpen();
        if (w.escrow == 0) revert InvalidStatus();

        // approve уже начислил rep; вызов идемпотентен и нужен только на
        // случай, если в будущем появятся пути без немедленного начисления.
        _grantApprovalRep(workId);
        _releaseEscrow(workId);
    }

    // =====================================================================
    // ПУЛ АРБИТРОВ
    // =====================================================================
    function becomeJuror() external payable nonReentrant {
        if (isJuror[msg.sender]) revert AlreadyJuror();
        if (activeJurors.length >= MAX_JURORS) revert JuryPoolFull();
        if (rep[msg.sender] < MIN_JURY_REP) revert RepTooLow();
        if (msg.value != JUROR_STAKE) revert WrongDeposit();

        isJuror[msg.sender] = true;
        jurorStake[msg.sender] = msg.value;
        activeJurors.push(msg.sender);
        emit JurorJoined(msg.sender, msg.value);
    }

    function leaveJuror() external nonReentrant {
        if (!isJuror[msg.sender]) revert NotAValidator();
        // Нельзя выйти, пока стейк зарезервирован под активный спор (фикс C-5)
        if (lockedStakes[msg.sender] != 0) revert StakeLocked();

        uint256 stake = jurorStake[msg.sender];
        if (stake == 0) revert NothingToWithdraw();

        isJuror[msg.sender] = false;
        jurorStake[msg.sender] = 0;
        _removeJuror(msg.sender);

        _credit(msg.sender, stake);
        emit JurorLeft(msg.sender);
    }

    function _removeJuror(address juror) internal {
        uint256 len = activeJurors.length;
        for (uint256 i = 0; i < len; i++) {
            if (activeJurors[i] == juror) {
                activeJurors[i] = activeJurors[len - 1];
                activeJurors.pop();
                break;
            }
        }
    }

    // =====================================================================
    // СПОРЫ
    // =====================================================================
    function openDispute(uint256 workId, string calldata reasonURI)
        external
        payable
        nonReentrant
        returns (uint256 disputeId)
    {
        // Работа может быть оспорена только один раз (фикс C-1/C-6)
        if (disputeResolved[workId]) revert InvalidStatus();

        Work storage w = works[workId];
        if (w.author == address(0)) revert InvalidStatus();

        Project memory p = projects[w.projectId];
        if (!p.active) revert ProjectInactive();

        // Депозит масштабируется от награды проекта
        if (msg.value != disputeDeposit(w.projectId)) revert WrongDeposit();

        if (w.status == WorkStatusV6.REJECTED) {
            if (msg.sender != w.author) revert NotAuthorOrOwner();
        } else if (w.status == WorkStatusV6.APPROVED_PENDING) {
            if (block.timestamp > workDisputeWindowEnd[workId]) revert DisputeWindowClosed();
            if (msg.sender != p.owner) revert NotAuthorOrOwner();
        } else {
            revert InvalidStatus();
        }

        disputeId = disputeCount++;
        Dispute storage d = disputes[disputeId];
        d.workId = workId;
        d.initiator = msg.sender;
        d.reasonURI = reasonURI;
        d.createdAt = block.timestamp;
        // Жюри выбирается позже, по хэшу будущего блока: инициатор
        // не может подобрать состав жюри, выбирая момент открытия спора.
        d.seedBlock = block.number + SEED_DELAY;
        d.priorStatus = w.status;
        d.deposit = msg.value;
        d.status = DisputeStatus.OPEN;
        openDisputesByProject[w.projectId] += 1;

        w.status = WorkStatusV6.DISPUTED;
        emit DisputeOpened(disputeId, workId, msg.sender, reasonURI);
    }

    /// @notice Выбор жюри по хэшу блока, зафиксированного при открытии спора.
    /// @dev Permissionless: вызвать может любой после созревания seed-блока.
    ///      Состав выбирается частичным перемешиванием Фишера–Йетса по
    ///      списку подходящих арбитров — равномерно, без циклического скана.
    function assignJury(uint256 disputeId) external nonReentrant {
        Dispute storage d = disputes[disputeId];
        if (d.status != DisputeStatus.OPEN) revert DisputeNotOpen();
        if (d.juryAssigned) revert JuryAlreadyAssigned();

        uint256 seedBlock = d.seedBlock;
        if (block.number <= seedBlock) revert SeedNotReady();
        if (block.number > seedBlock + SEED_WINDOW) revert SeedExpired();

        bytes32 blockHash = blockhash(seedBlock);
        if (blockHash == 0) revert SeedNotReady();

        Work storage w = works[d.workId];
        Project memory p = projects[w.projectId];

        // Собираем всех подходящих арбитров
        uint256 poolSize = activeJurors.length;
        address[] memory eligible = new address[](poolSize);
        uint256 eligibleCount;

        for (uint256 i = 0; i < poolSize; i++) {
            address candidate = activeJurors[i];
            if (!isJuror[candidate]) continue;
            if (lockedStakes[candidate] != 0) continue;
            if (_isStakeholder(candidate, w, p, d.initiator)) continue;
            eligible[eligibleCount++] = candidate;
        }
        if (eligibleCount < JURY_SIZE) revert NotEnoughJurors();

        uint256 rnd = uint256(keccak256(abi.encodePacked(blockHash, disputeId, address(this))));

        for (uint256 i = 0; i < JURY_SIZE; i++) {
            rnd = uint256(keccak256(abi.encodePacked(rnd, i)));
            uint256 j = i + (rnd % (eligibleCount - i));

            (eligible[i], eligible[j]) = (eligible[j], eligible[i]);
            address chosen = eligible[i];

            d.jury[i] = chosen;
            lockedStakes[chosen] = JUROR_STAKE;
            totalLockedStakes += JUROR_STAKE;
        }

        d.juryAssigned = true;
        d.commitDeadline = block.timestamp + COMMIT_WINDOW;
        d.revealDeadline = d.commitDeadline + REVEAL_WINDOW;

        emit JuryAssigned(disputeId, d.jury[0], d.jury[1], d.jury[2]);
    }

    /// @notice Отмена спора, если жюри так и не было назначено.
    /// @dev Возвращает депозит инициатору. disputeResolved не ставится:
    ///      решения не было, поэтому работу можно оспорить снова.
    function cancelDispute(uint256 disputeId) external nonReentrant {
        Dispute storage d = disputes[disputeId];
        if (d.status != DisputeStatus.OPEN) revert DisputeNotOpen();
        if (d.juryAssigned) revert JuryAlreadyAssigned();
        if (block.number <= d.seedBlock + SEED_WINDOW) revert DisputeWindowOpen();

        d.status = DisputeStatus.CANCELLED;

        Work storage w = works[d.workId];
        openDisputesByProject[w.projectId] -= 1;
        // Решения не было: возвращаем работу в исходное состояние
        w.status = (d.priorStatus == WorkStatusV6.APPROVED_PENDING)
            ? WorkStatusV6.APPROVED_PENDING
            : WorkStatusV6.REJECTED;

        _credit(d.initiator, d.deposit);
        emit DisputeCancelled(disputeId, d.deposit);
    }

    function commitVote(uint256 disputeId, bytes32 commitHash) external {
        Dispute storage d = disputes[disputeId];
        if (d.status != DisputeStatus.OPEN) revert DisputeNotOpen();
        if (!d.juryAssigned) revert JuryNotAssigned();
        if (block.timestamp > d.commitDeadline) revert VotingClosed();
        if (!_isSelectedJuror(d, msg.sender)) revert NotSelectedAsJuror();
        if (d.commits[msg.sender] != bytes32(0)) revert AlreadyVoted();

        d.commits[msg.sender] = commitHash;
        emit VoteCommitted(disputeId, msg.sender);
    }

    function revealVote(uint256 disputeId, bool supportAuthor, bytes32 secretSalt) external {
        Dispute storage d = disputes[disputeId];
        if (d.status != DisputeStatus.OPEN) revert DisputeNotOpen();
        if (!d.juryAssigned) revert JuryNotAssigned();
        if (block.timestamp <= d.commitDeadline) revert DisputeWindowOpen();
        if (block.timestamp > d.revealDeadline) revert VotingClosed();
        if (!_isSelectedJuror(d, msg.sender)) revert NotSelectedAsJuror();
        if (d.revealed[msg.sender]) revert AlreadyRevealed();

        bytes32 expectedHash = keccak256(abi.encodePacked(supportAuthor, secretSalt, disputeId, msg.sender));
        if (d.commits[msg.sender] != expectedHash) revert InvalidReveal();

        d.revealed[msg.sender] = true;
        if (supportAuthor) d.votesForAuthor++;
        else d.votesForValidator++;
        emit VoteRevealed(disputeId, msg.sender, supportAuthor);
    }

    function resolveDispute(uint256 disputeId) external nonReentrant {
        Dispute storage d = disputes[disputeId];
        if (d.status != DisputeStatus.OPEN) revert DisputeNotOpen();
        if (!d.juryAssigned) revert JuryNotAssigned();
        if (block.timestamp <= d.revealDeadline) revert DisputeWindowOpen();

        Work storage w = works[d.workId];
        if (w.status != WorkStatusV6.DISPUTED) revert InvalidStatus();
        Project memory p = projects[w.projectId];

        uint256 totalVotes = d.votesForAuthor + d.votesForValidator;

        uint256 winnerHalf = (d.deposit * WINNER_SHARE_BPS) / 10_000;
        uint256 jurorPool = (d.deposit * JUROR_REWARD_BPS) / 10_000;
        uint256 protocolPool = d.deposit - winnerHalf - jurorPool;
        uint256 rewardPerJuror = jurorPool / JURY_SIZE;
        uint256 jurorRewardsPaid;

        for (uint256 i = 0; i < JURY_SIZE; i++) {
            address juror = d.jury[i];

            uint256 locked = lockedStakes[juror];
            if (locked < JUROR_STAKE) revert StakeAccountingError();
            lockedStakes[juror] = locked - JUROR_STAKE;
            totalLockedStakes -= JUROR_STAKE;

            if (!d.revealed[juror]) {
                // Не раскрыл голос — стейк уходит протоколу, арбитр удаляется
                uint256 stake = jurorStake[juror];
                jurorStake[juror] = 0;
                isJuror[juror] = false;
                _removeJuror(juror);
                _credit(owner(), stake);
                emit JurorSlashed(juror, stake);
            } else {
                jurorRewardsPaid += rewardPerJuror;
                _credit(juror, rewardPerJuror);
            }
        }

        // Остаток пула жюри (округление/слэш) уходит протоколу
        uint256 unallocated = jurorPool - jurorRewardsPaid;
        uint256 protocolShare = protocolPool + unallocated;

        // Меньше 2 голосов или ничья 1-1 — решение не принято
        if (totalVotes < 2 || d.votesForAuthor == d.votesForValidator) {
            d.status = DisputeStatus.CANCELLED;
            _credit(d.initiator, winnerHalf);
            _credit(owner(), protocolShare);
            openDisputesByProject[w.projectId] -= 1;

            if (d.priorStatus == WorkStatusV6.APPROVED_PENDING) {
                if (w.escrow > 0) {
                    // Одобрение остаётся в силе, escrow выплачивается автору
                    _releaseEscrow(d.workId);
                } else {
                    // Защитная ветка: approve всегда резервирует escrow,
                    // поэтому на практике недостижима. Награда откладывается
                    // до пополнения эскроу проекта.
                    w.status = WorkStatusV6.APPROVED;
                    pendingReward[d.workId] = p.reward;
                    pendingRewardByProject[w.projectId] += p.reward;
                    _grantApprovalRep(d.workId);
                    emit RewardDeferred(d.workId, w.author, p.reward);
                }
            } else {
                w.status = WorkStatusV6.REJECTED;
            }

            disputeResolved[d.workId] = true;
            emit DisputeResolved(disputeId, DisputeStatus.CANCELLED, d.votesForAuthor, d.votesForValidator);
            return;
        }

        bool authorWins = d.votesForAuthor > d.votesForValidator;

        if (authorWins) {
            d.status = DisputeStatus.RESOLVED_AUTHOR;
            _slashHalf(w.validatorOf);
            _credit(w.author, winnerHalf);
            _credit(owner(), protocolShare);

            if (w.escrow > 0) {
                _releaseEscrow(d.workId);
            } else {
                // Работа была REJECTED: награда победителю резервируется из
                // эскроу проекта. При нехватке эскроу спор всё равно
                // закрывается, а награда откладывается до claimReward().
                _payAuthorFromEscrow(d.workId, p.reward);
            }
        } else {
            d.status = DisputeStatus.RESOLVED_VALIDATOR;
            w.status = WorkStatusV6.REJECTED;
            _slashHalf(w.author);

            uint256 amount = w.escrow;
            if (amount > 0) {
                w.escrow = 0;
                // Эскроу переходит протоколу через pendingTokenWithdrawals:
                // снимаем из обязательств, _creditToken ниже прибавит снова.
                totalTokenObligations -= amount;
                // Pull вместо transfer: пауза/blacklist токена не блокирует спор
                _creditToken(owner(), amount);
                emit TreasuryPaid(d.workId, amount);
            }

            _credit(p.owner, winnerHalf);
            _credit(owner(), protocolShare);
        }

        disputeResolved[d.workId] = true;
        openDisputesByProject[w.projectId] -= 1;
        emit DisputeResolved(disputeId, d.status, d.votesForAuthor, d.votesForValidator);
    }

    // =====================================================================
    // ОТЛОЖЕННАЯ НАГРАДА
    // =====================================================================
    /// @notice Выплата отложенной награды после нехватки эскроу в споре.
    /// @dev Вызывать может любой (keeper), средства всегда идут автору.
    ///      Если эскроу проекта всё ещё меньше награды, транзакция ревертится,
    ///      награда остаётся в pendingReward — можно попробовать после
    ///      topUpRewardEscrow. Идемпотентность: rewardPaid ставится в
    ///      _releaseEscrow, а pendingReward обнуляется только вместе с
    ///      успешным резервированием.
    function claimReward(uint256 workId) external nonReentrant {
        uint256 amount = pendingReward[workId];
        if (amount == 0) revert NothingToWithdraw();

        Work storage w = works[workId];
        if (w.status != WorkStatusV6.APPROVED) revert InvalidStatus();
        if (rewardPaid[workId]) revert InvalidStatus();

        if (!_reserveReward(w.projectId, amount)) revert InsufficientRewardEscrow();

        // CEI: после успешного резервирования обнуляем обязательство и
        // сразу выпускаем escrow автору/протоколу по pull-схеме.
        pendingReward[workId] = 0;
        pendingRewardByProject[w.projectId] -= amount;
        w.escrow = amount;
        _releaseEscrow(workId);
    }

    // =====================================================================
    // ВНУТРЕННИЕ
    // =====================================================================
    function _isSelectedJuror(Dispute storage d, address who) internal view returns (bool) {
        return who == d.jury[0] || who == d.jury[1] || who == d.jury[2];
    }

    /// @dev Стороны спора и аффилированные с проектом лица не могут быть жюри.
    function _isStakeholder(address candidate, Work storage w, Project memory p, address initiator)
        internal
        view
        returns (bool)
    {
        if (candidate == w.author) return true;
        if (candidate == p.owner) return true;
        if (candidate == w.validatorOf) return true;
        if (candidate == initiator) return true;
        if (candidate == owner()) return true;
        if (isValidator[w.projectId][candidate]) return true;
        return false;
    }

    /// @dev Тянет токены в реестр и возвращает фактический прирост баланса.
    ///      Для fee-on-transfer токена прирост меньше номинала: такой вызов
    ///      ревертит, иначе эскроу учитывал бы несуществующие токены.
    function _pullExact(address from, uint256 amount) internal returns (uint256 received) {
        uint256 before = workToken.balanceOf(address(this));
        workToken.safeTransferFrom(from, address(this), amount);
        received = workToken.balanceOf(address(this)) - before;
        if (received < amount) revert TokenTransferShortfall(received, amount);
    }

    /// @dev Резервирует награду из эскроу проекта.
    ///      Возвращает false, если свободного эскроу меньше amount; тогда
    ///      награда откладывается в pendingReward до пополнения.
    ///      Перевода получателю здесь нет (pull-схема): эскроу уже
    ///      пополнен фактически полученной суммой, поэтому проверка
    ///      прироста нужна только на входе (_pullExact).
    function _reserveReward(uint256 projectId, uint256 amount) internal returns (bool) {
        Project storage p = projects[projectId];
        if (p.rewardEscrow < amount) return false;
        p.rewardEscrow -= amount;
        return true;
    }

    /// @dev Награда по выигранному спору для REJECTED-работы: списывается
    ///      из эскроу проекта. Если эскроу не хватает, спор НЕ блокируется:
    ///      награда откладывается в pendingReward и выплачивается позже
    ///      через claimReward() после topUpRewardEscrow.
    function _payAuthorFromEscrow(uint256 workId, uint256 amount) internal {
        if (rewardPaid[workId]) return;
        if (amount == 0) revert InvalidStatus();

        Work storage w = works[workId];

        if (!_reserveReward(w.projectId, amount)) {
            pendingReward[workId] = amount;
            pendingRewardByProject[w.projectId] += amount;
            w.status = WorkStatusV6.APPROVED;
            _grantApprovalRep(workId);
            emit RewardDeferred(workId, w.author, amount);
            return;
        }

        w.escrow = amount;
        _grantApprovalRep(workId);
        _releaseEscrow(workId);
    }

    /// @dev Выплата escrow автору и комиссии протоколу по pull-схеме.
    function _releaseEscrow(uint256 workId) internal {
        Work storage w = works[workId];
        Project memory p = projects[w.projectId];

        uint256 amount = w.escrow;
        if (amount == 0) revert InvalidStatus();

        w.escrow = 0;
        w.status = WorkStatusV6.APPROVED;
        rewardPaid[workId] = true;

        uint256 fee = (amount * p.feeBps) / 10_000;
        uint256 payout = amount - fee;

        // work.escrow уже входил в обязательства; _creditToken ниже
        // прибавит payout и fee снова, поэтому снимаем ровно payout + fee.
        totalTokenObligations -= payout + fee;

        _creditToken(w.author, payout);
        if (fee > 0) _creditToken(owner(), fee);

        emit WorkFinalized(workId, w.author, payout, fee);
        emit RewardPaid(workId, w.author, payout, fee);
    }

    function _slashHalf(address user) internal {
        uint256 r = rep[user];
        uint256 amount = r / 2;
        if (amount == 0) return;
        rep[user] = r - amount;
        emit RepSlashed(user, amount);
    }

    /// @dev Одобрение работы: +30 автору и +1 валидатору, ровно один раз.
    ///      Единственная точка начисления rep за одобрение. Вызывается из:
    ///        - validateWork (награда зарезервирована из эскроу проекта);
    ///        - finalizeWork (идемпотентно, страховка);
    ///        - _payAuthorFromEscrow (победа автора в споре по REJECTED);
    ///        - CANCELLED-ветки resolveDispute при priorStatus APPROVED_PENDING
    ///          без escrow (защитная ветка).
    ///      Идемпотентность держится на repGranted[workId]: отмена спора
    ///      (cancelDispute) не сбрасывает флаг, поэтому approve → cancel →
    ///      reopen → resolve не начисляет rep повторно.
    function _grantApprovalRep(uint256 workId) internal {
        if (repGranted[workId]) return;
        repGranted[workId] = true;
        repGrantCount[workId] += 1;

        Work storage w = works[workId];
        rep[w.author] += REP_AUTHOR_OK;
        if (w.validatorOf != address(0)) rep[w.validatorOf] += REP_VALIDATOR_OK;
    }

    function _credit(address to, uint256 amount) internal {
        if (amount == 0) return;
        if (to == address(0)) revert ZeroAddress();
        pendingWithdrawals[to] += amount;
        totalPendingEth += amount;
    }

    function _creditToken(address to, uint256 amount) internal {
        if (amount == 0) return;
        if (to == address(0)) revert ZeroAddress();
        pendingTokenWithdrawals[to] += amount;
        totalTokenObligations += amount;
    }

    // =====================================================================
    // ВЫВОД СРЕДСТВ (PULL)
    // =====================================================================
    function withdraw() external nonReentrant {
        uint256 amount = pendingWithdrawals[msg.sender];
        if (amount == 0) revert NothingToWithdraw();

        pendingWithdrawals[msg.sender] = 0;
        totalPendingEth -= amount;
        (bool ok,) = msg.sender.call{value: amount}("");
        if (!ok) revert TransferFailed();

        emit Withdrawn(msg.sender, amount);
    }

    function withdrawToken() external nonReentrant {
        uint256 amount = pendingTokenWithdrawals[msg.sender];
        if (amount == 0) revert NothingToWithdraw();

        pendingTokenWithdrawals[msg.sender] = 0;
        totalTokenObligations -= amount;
        workToken.safeTransfer(msg.sender, amount);

        emit TokenWithdrawn(msg.sender, amount);
    }

    // =====================================================================
    // VIEW
    // =====================================================================
    function juryPoolSize() external view returns (uint256) {
        return activeJurors.length;
    }

    /// @notice Депозит спора для проекта: 0.5% от награды в пределах min/max.
    function disputeDeposit(uint256 projectId) public view returns (uint256) {
        return _depositAt(projects[projectId].reward);
    }

    /// @notice Экономика спора и порог безубыточности подкупа жюри.
    /// @dev Модель подкупа. Чтобы перевернуть исход, атакующему нужны
    ///      2 из 3 арбитров: двое купленных всегда составляют большинство.
    ///      При успешном подкупе инициатор теряет половину депозита
    ///      (winnerHalf возвращается, но jurorPool уходит жюри), поэтому
    ///      его чистый выигрыш = reward - deposit/2.
    ///      Каждому арбитру нужно компенсировать выплату, которую он
    ///      получает за честный голос, и стейк, остающийся под риском:
    ///      jurorPayout + JUROR_STAKE.
    ///      Подкуп выгоден, когда
    ///          2 * (jurorPayout + JUROR_STAKE) < reward - deposit/2.
    ///      breakevenReward — награда, при которой неравенство обращается
    ///      в равенство (ниже — подкуп невыгоден, выше — выгоден).
    ///      Депозит и выплата кусочно-линейны по reward с наклоном < 1,
    ///      поэтому неподвижная точка единственная; итерация сходится
    ///      за 2 шага (при текущих параметрах — сразу после первого).
    /// @return deposit        фактический депозит инициатора для проекта
    /// @return jurorPool      доля депозита, идущая жюри (50%)
    /// @return jurorPayout    выплата одному арбитру при раскрытии голоса
    /// @return breakevenReward порог безубыточности подкупа большинства
    function disputeEconomics(uint256 projectId)
        public
        view
        returns (uint256 deposit, uint256 jurorPool, uint256 jurorPayout, uint256 breakevenReward)
    {
        deposit = _depositAt(projects[projectId].reward);
        jurorPool = (deposit * JUROR_REWARD_BPS) / 10_000;
        jurorPayout = jurorPool / JURY_SIZE;

        uint256 r;
        for (uint256 i = 0; i < 4; i++) {
            uint256 d = _depositAt(r);
            r = d / 2 + 2 * (((d * JUROR_REWARD_BPS) / 10_000) / JURY_SIZE + JUROR_STAKE);
        }
        breakevenReward = r;
    }

    /// @dev Депозит для произвольной награды: 0.5% в пределах min/max.
    function _depositAt(uint256 reward) internal pure returns (uint256) {
        uint256 scaled = (reward * DISPUTE_DEPOSIT_BPS) / 10_000;
        if (scaled < MIN_DISPUTE_DEPOSIT) return MIN_DISPUTE_DEPOSIT;
        if (scaled > MAX_DISPUTE_DEPOSIT) return MAX_DISPUTE_DEPOSIT;
        return scaled;
    }

    function getJury(uint256 disputeId) external view returns (address[JURY_SIZE] memory) {
        return disputes[disputeId].jury;
    }

    function disputeSeedBlock(uint256 disputeId) external view returns (uint256) {
        return disputes[disputeId].seedBlock;
    }

    /// @notice Компактное состояние спора для интеграций и инвариант-тестов.
    function disputeState(uint256 disputeId)
        external
        view
        returns (
            DisputeStatus status,
            bool juryAssigned,
            uint256 seedBlock,
            uint256 commitDeadline,
            uint256 revealDeadline
        )
    {
        Dispute storage d = disputes[disputeId];
        return (d.status, d.juryAssigned, d.seedBlock, d.commitDeadline, d.revealDeadline);
    }

    // =====================================================================
    // АДМИНИСТРИРОВАНИЕ
    // =====================================================================
    /// @dev Отказ от владения запрещён: owner() получает комиссии, escrow
    ///      проигравшей стороны и слэши, поэтому нулевой адрес недопустим.
    function renounceOwnership() public override {
        revert CannotRenounceOwnership();
    }

    receive() external payable {}
}
