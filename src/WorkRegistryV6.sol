// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";

/// @title WorkRegistryV6
/// @notice Реестр работ, репутации и споров с commit-reveal жюри.
/// @dev Все ETH- и ERC20-выплаты — pull. Награды финансируются эскроу
///      владельца проекта в WORK, минта нет.
contract WorkRegistryV6 is Ownable2Step, ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 public constant VALIDATOR_REP    = 100;
    uint256 public constant MIN_JURY_REP     = 50;
    uint256 public constant JURY_SIZE        = 3;
    uint256 public constant MAX_JURORS       = 200;

    uint256 public constant DISPUTE_WINDOW   = 24 hours;
    /// @dev F-15/A-4: минимальная награда проекта (анти-спам мелких проектов).
    uint256 public constant MIN_REWARD       = 1 ether;
    /// @dev A-4: минимальный ETH-депозит за работу. Ноль позволял бесплатно
    ///      фармить approval-rep (+30 за работу) через `depositAmount = 0`.
    uint256 public constant MIN_DEPOSIT      = 0.0001 ether;
    uint256 public constant MAX_REWARD       = 1000 ether;
    uint16  public constant MAX_FEE_BPS      = 200;
    uint256 public constant DISPUTE_DEPOSIT_BPS = 50;
    uint256 public constant MIN_DISPUTE_DEPOSIT = 0.01 ether;
    uint256 public constant MAX_DISPUTE_DEPOSIT = 5 ether;
    uint256 public constant REP_GRANT_DELAY  = 2 days;
    uint256 public constant REP_AUTHOR_OK    = 30;
    uint256 public constant REP_VALIDATOR_OK = 1;

    uint256 public constant JUROR_STAKE      = 0.05 ether;
    uint256 public constant COMMIT_WINDOW    = 2 days;
    uint256 public constant REVEAL_WINDOW    = 1 days;
    uint256 public constant JUROR_REWARD_BPS = 5000;
    uint256 public constant WINNER_SHARE_BPS = 5000;

    uint256 public constant SEED_DELAY  = 5;
    uint256 public constant SEED_WINDOW = 240;

    /// @dev Сколько PENDING-работа может висеть без валидации, прежде чем
    ///      автор сможет вернуть депозит через cancelPendingWork.
    uint256 public constant PENDING_WORK_TIMEOUT = 7 days;

    IERC20 public immutable workToken;

    struct Project {
        address owner;
        uint256 reward;
        uint256 depositAmount;
        uint16  feeBps;
        bool    active;
        /// @dev Неизрасходованный эскроу наград в WORK.
        uint256 rewardEscrow;
    }

    uint256 public projectCount;
    mapping(uint256 => Project) public projects;

    enum WorkStatusV6 { NONE, PENDING, APPROVED_PENDING, APPROVED, REJECTED, DISPUTED, CANCELLED }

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
    /// @dev Окно оспаривания уже продлевалось после отмены спора.
    ///      Повторный cancelDispute не продлевает окно ещё раз (F-8).
    mapping(uint256 => bool) internal windowExtended;
    /// @dev Момент submitWork: отсчёт PENDING_WORK_TIMEOUT.
    mapping(uint256 => uint256) public workSubmittedAt;
    /// @dev Последний момент, до которого ещё можно оспорить отклонённую
    ///      работу проекта. Пока он в будущем, проект нельзя деактивировать:
    ///      иначе владелец заблокировал бы право автора на спор.
    mapping(uint256 => uint256) public projectLastRejectWindowEnd;

    mapping(address => uint256) public rep;
    mapping(uint256 => mapping(address => bool)) public isValidator;
    mapping(uint256 => bool) public repGranted;
    mapping(uint256 => uint8) public repGrantCount;

    struct RepGrant {
        uint256 amount;
        uint256 eta;
    }
    mapping(address => RepGrant) public pendingRepGrants;

    address[] public activeJurors;
    mapping(address => bool) public isJuror;
    mapping(address => uint256) public jurorStake;
    /// @dev Блок вступления в пул. В assignJury учитываются только арбитры,
    ///      вступившие до открытия спора: нельзя после seed-блока добавлять
    ///      sybil-арбитров, чтобы перебирать состав жюри.
    mapping(address => uint256) public jurorJoinedBlock;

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
        uint256 seedBlock;
        bool juryAssigned;
        WorkStatusV6 priorStatus;
        uint256 deposit;
        address[JURY_SIZE] jury;
        mapping(address => bytes32) commits;
        mapping(address => bool) revealed;
        /// @dev За кого раскрыл голос арбитр (для выплаты только большинству).
        mapping(address => bool) revealedAuthor;
    }

    uint256 public disputeCount;
    mapping(uint256 => Dispute) public disputes;

    mapping(address => uint256) public pendingWithdrawals;
    mapping(address => uint256) public pendingTokenWithdrawals;

    mapping(address => uint256) public lockedStakes;
    uint256 public totalLockedStakes;

    mapping(uint256 => bool) public disputeResolved;
    mapping(uint256 => bool) public rewardPaid;
    mapping(uint256 => uint256) public pendingReward;
    mapping(uint256 => uint256) public pendingRewardByProject;
    mapping(uint256 => uint256) public openDisputesByProject;
    /// @dev A-2/#4: последний seed-блок среди ОТКРЫТЫХ споров. Пока
    ///      openDisputeCount > 0 и block.number <= lastSeedBlock + SEED_WINDOW,
    ///      арбитр не может покинуть пул: assignJury доступен весь SEED_WINDOW,
    ///      поэтому короткое окно SEED_DELAY + 1 не защищало от grinding.
    uint256 public lastSeedBlock;
    /// @dev A-2/#4: суммарное число открытых споров по всем проектам, чтобы
    ///      leaveJuror мог проверить окно за O(1).
    uint256 public openDisputeCount;

    uint256 public totalPendingEth;
    /// @dev ETH, выведенный из оборота: слэш неявившихся арбитров,
    ///      который не был возвращён инициатору. Остаётся на контракте,
    ///      но не может быть выведен (F-9).
    uint256 public burnedEth;
    uint256 public totalTokenObligations;
    /// @dev Незабикованная часть обязательств (Σ pendingReward): входит в
    ///      totalTokenObligations, но не обеспечена эскроу до пополнения.
    uint256 public deferredObligations;

    // =====================================================================
    // СОБЫТИЯ
    // =====================================================================
    event ProjectRegistered(uint256 indexed projectId, address indexed owner, uint256 reward, uint16 feeBps);
    event ProjectActiveSet(uint256 indexed projectId, bool active);
    event ValidatorAdded(uint256 indexed projectId, address indexed validator);
    event ValidatorRemoved(uint256 indexed projectId, address indexed validator);
    event RepGranted(address indexed user, uint256 amount);
    event RepGrantQueued(address indexed user, uint256 amount, uint256 eta);
    event RepGrantCancelled(address indexed user);
    event WorkSubmitted(uint256 indexed workId, uint256 indexed projectId, address indexed author, uint256 deposit);
    event WorkApprovedPending(uint256 indexed workId, address indexed validator, uint256 disputeWindowEnd, uint256 escrow);
    event WorkRejected(uint256 indexed workId, address indexed validator);
    event WorkCancelled(uint256 indexed workId, address indexed author, uint256 refund);
    event WorkFinalized(uint256 indexed workId, address indexed author, uint256 payout, uint256 fee);
    event RewardDeferred(uint256 indexed workId, address indexed author, uint256 amount);
    event RewardEscrowFunded(uint256 indexed projectId, uint256 amount);
    event RewardEscrowToppedUp(uint256 indexed projectId, uint256 amount);
    event RewardEscrowRefunded(uint256 indexed projectId, uint256 amount);
    event RewardEscrowReturned(uint256 indexed workId, uint256 amount);
    event DisputeOpened(uint256 indexed disputeId, uint256 indexed workId, address indexed initiator, string reasonURI);
    event JuryAssigned(uint256 indexed disputeId, address juror1, address juror2, address juror3);
    event DisputeCancelled(uint256 indexed disputeId, uint256 refund);
    event DisputeResolved(uint256 indexed disputeId, DisputeStatus status, uint256 votesForAuthor, uint256 votesForValidator);
    event RepSlashed(address indexed user, uint256 amount);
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
    error PendingRepGrantExists();
    error InsufficientRewardEscrow();
    error PendingRewardOutstanding();
    error OpenDisputeOutstanding();
    error TokenTransferShortfall(uint256 received, uint256 expected);

    constructor(address _workToken, address _owner) Ownable(_owner) {
        if (_workToken == address(0)) revert ZeroAddress();
        workToken = IERC20(_workToken);
    }

    // =====================================================================
    // ПРОЕКТЫ
    // =====================================================================
    function registerProject(uint256 reward, uint256 depositAmount, uint16 feeBps)
        external
        nonReentrant
        returns (uint256 projectId)
    {
        if (feeBps > MAX_FEE_BPS) revert FeeTooHigh();
        if (reward > MAX_REWARD) revert RewardTooHigh();
        if (reward < MIN_REWARD) revert RewardTooLow();
        // A-4: нулевой депозит за работу открывал бесплатный REP-фарм.
        if (depositAmount < MIN_DEPOSIT) revert WrongDeposit();

        uint256 received = _pullExact(msg.sender, reward);

        projectId = projectCount++;
        projects[projectId] = Project({
            owner: msg.sender,
            reward: reward,
            depositAmount: depositAmount,
            feeBps: feeBps,
            active: true,
            rewardEscrow: received
        });
        totalTokenObligations += received;
        emit RewardEscrowFunded(projectId, received);
        emit ProjectRegistered(projectId, msg.sender, reward, feeBps);
    }

    function topUpRewardEscrow(uint256 projectId, uint256 amount) external nonReentrant {
        if (projects[projectId].owner != msg.sender) revert NotProjectOwner();
        if (amount == 0) revert InvalidStatus();

        uint256 received = _pullExact(msg.sender, amount);
        projects[projectId].rewardEscrow += received;
        totalTokenObligations += received;

        emit RewardEscrowToppedUp(projectId, received);
    }

    function setProjectActive(uint256 projectId, bool active) external nonReentrant {
        Project storage p = projects[projectId];
        if (p.owner != msg.sender) revert NotProjectOwner();

        if (active) {
            // Нельзя включить проект без резерва хотя бы на одну награду.
            if (!p.active && p.rewardEscrow < p.reward) revert InsufficientRewardEscrow();
        } else {
            if (pendingRewardByProject[projectId] > 0) revert PendingRewardOutstanding();
            if (openDisputesByProject[projectId] > 0) revert OpenDisputeOutstanding();
            // Не даём деактивацией обогнать openDispute по отклонённой работе.
            if (block.timestamp <= projectLastRejectWindowEnd[projectId]) revert DisputeWindowOpen();
        }

        p.active = active;
        if (!active) projectLastRejectWindowEnd[projectId] = 0;

        if (!active && p.rewardEscrow > 0) {
            uint256 refund = p.rewardEscrow;
            p.rewardEscrow = 0;
            totalTokenObligations -= refund;
            _creditToken(p.owner, refund);
            emit RewardEscrowRefunded(projectId, refund);
        }

        emit ProjectActiveSet(projectId, active);
    }

    function addValidator(uint256 projectId, address validator) external {
        if (projects[projectId].owner != msg.sender) revert NotProjectOwner();
        if (openDisputesByProject[projectId] > 0) revert OpenDisputeOutstanding();
        if (validator == address(0)) revert ZeroAddress();
        if (rep[validator] < VALIDATOR_REP) revert NotAValidator();
        isValidator[projectId][validator] = true;
        emit ValidatorAdded(projectId, validator);
    }

    function removeValidator(uint256 projectId, address validator) external {
        if (projects[projectId].owner != msg.sender) revert NotProjectOwner();
        if (openDisputesByProject[projectId] > 0) revert OpenDisputeOutstanding();
        isValidator[projectId][validator] = false;
        emit ValidatorRemoved(projectId, validator);
    }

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
        if (grant.eta == 0 || grant.amount == 0) revert NothingToRetry();
        if (block.timestamp < grant.eta) revert TimelockNotReady();

        delete pendingRepGrants[user];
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
        workSubmittedAt[workId] = block.timestamp;
        emit WorkSubmitted(workId, projectId, msg.sender, msg.value);
    }

    /// @notice Возврат депозита автора по зависшей PENDING-работе.
    /// @dev Доступно, если проект деактивирован (валидация невозможна) или
    ///      истёк PENDING_WORK_TIMEOUT. Работа переводится в CANCELLED:
    ///      валидировать и оспаривать её больше нельзя.
    function cancelPendingWork(uint256 workId) external nonReentrant {
        Work storage w = works[workId];
        if (w.status != WorkStatusV6.PENDING) revert InvalidStatus();
        if (w.author != msg.sender) revert NotAuthorOrOwner();
        if (projects[w.projectId].active && block.timestamp <= workSubmittedAt[workId] + PENDING_WORK_TIMEOUT) {
            revert DisputeWindowOpen();
        }

        uint256 dep = w.deposit;
        w.deposit = 0;
        w.status = WorkStatusV6.CANCELLED;
        _credit(w.author, dep);
        emit WorkCancelled(workId, w.author, dep);
    }

    function validateWork(uint256 workId, uint8, uint8, bool approve) external nonReentrant {
        Work storage w = works[workId];
        if (w.status != WorkStatusV6.PENDING) revert InvalidStatus();

        Project storage p = projects[w.projectId];
        if (!p.active) revert ProjectInactive();

        if (p.owner == msg.sender) revert CannotValidateOwnWork();
        if (w.author == msg.sender) revert CannotValidateOwnWork();
        if (!isValidator[w.projectId][msg.sender]) revert NotAValidator();
        // rep могла быть срезана после addValidator — проверяем актуальную.
        if (rep[msg.sender] < VALIDATOR_REP) revert RepTooLow();

        w.validatorOf = msg.sender;

        if (!approve) {
            uint256 dep = w.deposit;
            w.deposit = 0;
            w.status = WorkStatusV6.REJECTED;
            uint256 end = block.timestamp + DISPUTE_WINDOW;
            workDisputeWindowEnd[workId] = end;
            projectLastRejectWindowEnd[w.projectId] = end;
            _credit(w.author, dep);
            emit WorkRejected(workId, msg.sender);
            return;
        }

        uint256 reward = p.reward;
        if (p.rewardEscrow < reward) revert InsufficientRewardEscrow();
        p.rewardEscrow -= reward;

        uint256 depositToRefund = w.deposit;
        w.deposit = 0;
        w.status = WorkStatusV6.APPROVED_PENDING;
        w.escrow = reward;
        workDisputeWindowEnd[workId] = block.timestamp + DISPUTE_WINDOW;
        _credit(w.author, depositToRefund);

        emit WorkApprovedPending(workId, msg.sender, workDisputeWindowEnd[workId], reward);
    }

    function finalizeWork(uint256 workId) external nonReentrant {
        Work storage w = works[workId];
        if (w.status != WorkStatusV6.APPROVED_PENDING) revert InvalidStatus();
        if (disputeResolved[workId]) revert InvalidStatus();
        if (block.timestamp <= workDisputeWindowEnd[workId]) revert DisputeWindowOpen();
        if (w.escrow == 0) revert InvalidStatus();

        _grantApprovalRep(workId, true);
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
        jurorJoinedBlock[msg.sender] = block.number;
        activeJurors.push(msg.sender);
        emit JurorJoined(msg.sender, msg.value);
    }

    function leaveJuror() external nonReentrant {
        if (!isJuror[msg.sender]) revert NotAValidator();
        if (lockedStakes[msg.sender] != 0) revert StakeLocked();
        // A-2/#4: assignJury доступен в течение всего SEED_WINDOW после
        // seed-блока, поэтому выход из пула запрещён на весь этот интервал,
        // пока есть открытый спор. Иначе арбитр может выйти после раскрытия
        // blockhash и перебрать состав жюри (grinding).
        if (openDisputeCount > 0 && block.number <= lastSeedBlock + SEED_WINDOW) {
            revert DisputeWindowOpen();
        }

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
        for (uint256 i; i < len;) {
            if (activeJurors[i] == juror) {
                activeJurors[i] = activeJurors[len - 1];
                activeJurors.pop();
                break;
            }
            unchecked { ++i; }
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
        if (disputeResolved[workId]) revert InvalidStatus();

        Work storage w = works[workId];
        if (w.author == address(0)) revert InvalidStatus();

        Project storage p = projects[w.projectId];
        if (msg.value != _depositAt(p.reward)) revert WrongDeposit();

        if (w.status == WorkStatusV6.REJECTED) {
            // Отклонённую работу автор вправе оспорить даже после деактивации
            // проекта: право на спор уже возникло, а деактивация до конца
            // окна запрещена projectLastRejectWindowEnd.
            if (msg.sender != w.author) revert NotAuthorOrOwner();
        } else if (w.status == WorkStatusV6.APPROVED_PENDING) {
            if (!p.active) revert ProjectInactive();
            if (msg.sender != p.owner) revert NotAuthorOrOwner();
        } else {
            revert InvalidStatus();
        }
        if (block.timestamp > workDisputeWindowEnd[workId]) revert DisputeWindowClosed();

        disputeId = disputeCount++;
        Dispute storage d = disputes[disputeId];
        d.workId = workId;
        d.initiator = msg.sender;
        d.reasonURI = reasonURI;
        d.createdAt = block.timestamp;
        d.seedBlock = block.number + SEED_DELAY;
        d.priorStatus = w.status;
        d.deposit = msg.value;
        d.status = DisputeStatus.OPEN;
        openDisputesByProject[w.projectId] += 1;
        openDisputeCount += 1;
        lastSeedBlock = d.seedBlock;

        w.status = WorkStatusV6.DISPUTED;
        emit DisputeOpened(disputeId, workId, msg.sender, reasonURI);
    }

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
        address pOwner = projects[w.projectId].owner;

        uint256 poolSize = activeJurors.length;
        address[] memory eligible = new address[](poolSize);
        uint256 eligibleCount;
        uint256 joinCutoff = _joinCutoff(seedBlock);

        for (uint256 i; i < poolSize;) {
            address candidate = activeJurors[i];
            if (_isEligible(candidate, w, pOwner, d.initiator, joinCutoff)) {
                eligible[eligibleCount++] = candidate;
            }
            unchecked { ++i; }
        }
        if (eligibleCount < JURY_SIZE) revert NotEnoughJurors();

        uint256 rnd = uint256(keccak256(abi.encodePacked(blockHash, disputeId, address(this))));

        for (uint256 i; i < JURY_SIZE;) {
            rnd = uint256(keccak256(abi.encodePacked(rnd, i)));
            uint256 j = i + (rnd % (eligibleCount - i));

            (eligible[i], eligible[j]) = (eligible[j], eligible[i]);
            address chosen = eligible[i];

            d.jury[i] = chosen;
            lockedStakes[chosen] = JUROR_STAKE;
            totalLockedStakes += JUROR_STAKE;
            unchecked { ++i; }
        }

        d.juryAssigned = true;
        d.commitDeadline = block.timestamp + COMMIT_WINDOW;
        d.revealDeadline = d.commitDeadline + REVEAL_WINDOW;

        emit JuryAssigned(disputeId, d.jury[0], d.jury[1], d.jury[2]);
    }

    function cancelDispute(uint256 disputeId) external nonReentrant {
        Dispute storage d = disputes[disputeId];
        if (d.status != DisputeStatus.OPEN) revert DisputeNotOpen();
        if (d.juryAssigned) revert JuryAlreadyAssigned();

        Work storage w = works[d.workId];
        uint256 seedBlock = d.seedBlock;
        bool seedExpired = block.number > seedBlock + SEED_WINDOW;
        if (!seedExpired) {
            // F-6: если после фильтра кандидатов меньше JURY_SIZE, ждать
            // SEED_WINDOW бессмысленно — жюри уже не соберётся.
            address pOwner = projects[w.projectId].owner;
            bool lowEligible = block.number > seedBlock && _eligibleCount(d, w, pOwner) < JURY_SIZE;
            if (!lowEligible) revert DisputeWindowOpen();
        }

        d.status = DisputeStatus.CANCELLED;
        openDisputesByProject[w.projectId] -= 1;
        openDisputeCount -= 1;
        w.status = d.priorStatus;

        // F-8: продлеваем окно только один раз на работу; повторная отмена
        // возвращает депозит, но окно не двигает.
        if (!windowExtended[d.workId]) {
            windowExtended[d.workId] = true;
            uint256 newEnd = block.timestamp + DISPUTE_WINDOW;
            workDisputeWindowEnd[d.workId] = newEnd;
            if (d.priorStatus == WorkStatusV6.REJECTED) projectLastRejectWindowEnd[w.projectId] = newEnd;
        }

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
        d.revealedAuthor[msg.sender] = supportAuthor;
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
        Project storage p = projects[w.projectId];

        uint256 totalVotes = d.votesForAuthor + d.votesForValidator;
        uint256 winnerHalf = (d.deposit * WINNER_SHARE_BPS) / 10_000;
        uint256 jurorPool = (d.deposit * JUROR_REWARD_BPS) / 10_000;

        bool authorWins = d.votesForAuthor > d.votesForValidator;
        bool decided = totalVotes >= 2 && d.votesForAuthor != d.votesForValidator;

        // F-14: экономический победитель. При победе валидатора на
        // APPROVED_PENDING выигрывает владелец проекта (инициатор спора),
        // иначе — отклонивший валидатор.
        address winner = authorWins
            ? w.author
            : (d.priorStatus == WorkStatusV6.APPROVED_PENDING ? p.owner : w.validatorOf);

        uint256 unallocated = _settleJury(d, decided, authorWins, winner, jurorPool, winnerHalf);

        if (!decided) {
            d.status = DisputeStatus.CANCELLED;
            openDisputesByProject[w.projectId] -= 1;
            openDisputeCount -= 1;

            if (totalVotes < 2) {
                // Жюри не явилось. F-12: инициатору возвращается unallocated,
                // а слэш неявившихся компенсирует не более winnerHalf (учтён
                // в _settleJury) — симметрично для totalVotes == 0 и == 1.
                // F-16/F-1: потерянный winnerHalf учитывается как сожжённый.
                burnedEth += winnerHalf;
                _credit(d.initiator, unallocated);
                w.status = d.priorStatus;
                uint256 newEnd = block.timestamp + DISPUTE_WINDOW;
                workDisputeWindowEnd[d.workId] = newEnd;
                if (d.priorStatus == WorkStatusV6.REJECTED) projectLastRejectWindowEnd[w.projectId] = newEnd;
                emit DisputeResolved(disputeId, DisputeStatus.CANCELLED, d.votesForAuthor, d.votesForValidator);
                return;
            }

            // Ничья 1-1: одобрение/отклонение остаётся в силе.
            // F-2/F-16: unallocated сжигается (не owner()).
            burnedEth += unallocated;
            _credit(d.initiator, winnerHalf);
            if (d.priorStatus == WorkStatusV6.APPROVED_PENDING) {
                _grantApprovalRep(d.workId, true);
                // На APPROVED_PENDING escrow всегда зарезервирован (> 0).
                _releaseEscrow(d.workId);
            } else {
                w.status = WorkStatusV6.REJECTED;
            }
            disputeResolved[d.workId] = true;
            emit DisputeResolved(disputeId, DisputeStatus.CANCELLED, d.votesForAuthor, d.votesForValidator);
            return;
        }

        if (authorWins) {
            d.status = DisputeStatus.RESOLVED_AUTHOR;
            if (d.priorStatus == WorkStatusV6.REJECTED) {
                // Валидатор отклонил ошибочно: слэш, без +1 rep.
                _slashHalf(w.validatorOf);
                _payAuthorFromEscrow(d.workId, p.reward, false);
            } else if (w.escrow > 0) {
                // Валидатор одобрил верно: не слэшим, начисляем rep.
                _grantApprovalRep(d.workId, true);
                _releaseEscrow(d.workId);
            } else {
                _payAuthorFromEscrow(d.workId, p.reward, true);
            }
            _credit(w.author, winnerHalf);
        } else {
            d.status = DisputeStatus.RESOLVED_VALIDATOR;
            w.status = WorkStatusV6.REJECTED;
            _slashHalf(w.author);
            // Если валидатор одобрил, а спор он проиграл — слэшим и его.
            if (d.priorStatus == WorkStatusV6.APPROVED_PENDING) _slashHalf(w.validatorOf);

            uint256 amount = w.escrow;
            if (amount > 0) {
                w.escrow = 0;
                // F-4: деактивация запрещена при openDisputes > 0, поэтому
                // проект, по которому решается спор, всегда активен —
                // escrow возвращается в rewardEscrow, не протоколу.
                p.rewardEscrow += amount;
                emit RewardEscrowReturned(d.workId, amount);
            }

            _credit(winner, winnerHalf);
        }
        // F-14: нераспределённый остаток уходит экономическому победителю.
        _credit(winner, unallocated);

        disputeResolved[d.workId] = true;
        // F-7: решение по REJECTED-работе терминально. Сбрасываем окно,
        // только если оно последнее по проекту: более поздняя отклонённая
        // работа сохраняет своё право на спор и не должна блокироваться.
        if (
            d.priorStatus == WorkStatusV6.REJECTED
                && projectLastRejectWindowEnd[w.projectId] == workDisputeWindowEnd[d.workId]
        ) {
            projectLastRejectWindowEnd[w.projectId] = 0;
        }
        openDisputesByProject[w.projectId] -= 1;
        openDisputeCount -= 1;
        emit DisputeResolved(disputeId, d.status, d.votesForAuthor, d.votesForValidator);
    }

    /// @dev Разблокировка стейков, слэш неявившихся и выплата жюри.
    ///      F-2: слэш и unallocated идут победившей стороне; при CANCELLED
    ///      (нет решения) слэш сжигается, unallocated возвращается вызывающим.
    ///      F-9/F-12: при недоборе (totalVotes < 2, включая 1 reveal) часть
    ///      слэша возвращается инициатору не более winnerHalf, остаток — в
    ///      burnedEth; при ничьей 1-1 весь слэш неявившегося уходит в burnedEth.
    ///      F-14: слэш победившей стороне начисляется на winner (на
    ///      APPROVED_PENDING при победе валидатора — владельцу проекта).
    function _settleJury(
        Dispute storage d,
        bool decided,
        bool authorWins,
        address winner,
        uint256 jurorPool,
        uint256 winnerHalf
    ) internal returns (uint256 unallocated) {
        uint256 majorityCount;
        uint256 totalVotes = d.votesForAuthor + d.votesForValidator;
        uint256 initiatorRebate = winnerHalf;

        for (uint256 i; i < JURY_SIZE;) {
            address juror = d.jury[i];
            uint256 locked = lockedStakes[juror];
            if (locked < JUROR_STAKE) revert StakeAccountingError();
            lockedStakes[juror] = locked - JUROR_STAKE;
            totalLockedStakes -= JUROR_STAKE;

            if (!d.revealed[juror]) {
                uint256 stake = jurorStake[juror];
                jurorStake[juror] = 0;
                isJuror[juror] = false;
                _removeJuror(juror);

                if (decided) {
                    _credit(winner, stake);
                } else if (totalVotes < 2) {
                    uint256 toInitiator = stake < initiatorRebate ? stake : initiatorRebate;
                    if (toInitiator > 0) {
                        initiatorRebate -= toInitiator;
                        _credit(d.initiator, toInitiator);
                    }
                    burnedEth += stake - toInitiator;
                } else {
                    // Ничья 1-1: стейк неявившегося не достаётся никому.
                    burnedEth += stake;
                }
                emit JurorSlashed(juror, stake);
            } else if (decided && d.revealedAuthor[juror] == authorWins) {
                majorityCount++;
            }
            unchecked { ++i; }
        }

        uint256 paid;
        if (decided) {
            uint256 per = jurorPool / majorityCount;
            for (uint256 i; i < JURY_SIZE;) {
                address juror = d.jury[i];
                if (d.revealed[juror] && d.revealedAuthor[juror] == authorWins) {
                    paid += per;
                    _credit(juror, per);
                }
                unchecked { ++i; }
            }
        } else {
            uint256 per = jurorPool / JURY_SIZE;
            for (uint256 i; i < JURY_SIZE;) {
                address juror = d.jury[i];
                if (d.revealed[juror]) {
                    paid += per;
                    _credit(juror, per);
                }
                unchecked { ++i; }
            }
        }
        unallocated = jurorPool - paid;
    }

    // =====================================================================
    // ОТЛОЖЕННАЯ НАГРАДА
    // =====================================================================
    function claimReward(uint256 workId) external nonReentrant {
        uint256 amount = pendingReward[workId];
        if (amount == 0) revert NothingToWithdraw();

        Work storage w = works[workId];
        if (w.status != WorkStatusV6.APPROVED) revert InvalidStatus();
        if (rewardPaid[workId]) revert InvalidStatus();
        // A-6: проверка openDisputesByProject убрана. Эскроу открытого спора
        // уже изолирован в w.escrow на validateWork/approve, поэтому выплата
        // по другой работе не может его съесть, а блокировка создавала DoS.

        if (!_reserveReward(w.projectId, amount)) revert InsufficientRewardEscrow();

        pendingReward[workId] = 0;
        pendingRewardByProject[w.projectId] -= amount;
        // F-3: снимаем необеспеченную надбавку, добавленную при deferred.
        deferredObligations -= amount;
        totalTokenObligations -= amount;
        w.escrow = amount;
        _releaseEscrow(workId);
    }

    // =====================================================================
    // ВНУТРЕННИЕ
    // =====================================================================
    function _isSelectedJuror(Dispute storage d, address who) internal view returns (bool) {
        return who == d.jury[0] || who == d.jury[1] || who == d.jury[2];
    }

    function _isStakeholder(address candidate, Work storage w, address pOwner, address initiator)
        internal
        view
        returns (bool)
    {
        if (candidate == w.author) return true;
        if (candidate == pOwner) return true;
        if (candidate == w.validatorOf) return true;
        if (candidate == initiator) return true;
        if (candidate == owner()) return true;
        if (isValidator[w.projectId][candidate]) return true;
        return false;
    }

    function _joinCutoff(uint256 seedBlock) internal pure returns (uint256) {
        return seedBlock > SEED_DELAY ? seedBlock - SEED_DELAY : 0;
    }

    function _isEligible(
        address candidate,
        Work storage w,
        address pOwner,
        address initiator,
        uint256 joinCutoff
    ) internal view returns (bool) {
        return isJuror[candidate] && lockedStakes[candidate] == 0
            && jurorJoinedBlock[candidate] < joinCutoff
            && rep[candidate] >= MIN_JURY_REP
            && !_isStakeholder(candidate, w, pOwner, initiator);
    }

    /// @dev Число арбитров, прошедших фильтр assignJury. Нужно cancelDispute,
    ///      чтобы разрешить досрочную отмену при недоборе жюри (F-6).
    function _eligibleCount(Dispute storage d, Work storage w, address pOwner)
        internal
        view
        returns (uint256 count)
    {
        uint256 poolSize = activeJurors.length;
        uint256 joinCutoff = _joinCutoff(d.seedBlock);
        for (uint256 i; i < poolSize;) {
            if (_isEligible(activeJurors[i], w, pOwner, d.initiator, joinCutoff)) ++count;
            unchecked { ++i; }
        }
    }

    function _pullExact(address from, uint256 amount) internal returns (uint256 received) {
        uint256 before = workToken.balanceOf(address(this));
        workToken.safeTransferFrom(from, address(this), amount);
        received = workToken.balanceOf(address(this)) - before;
        if (received < amount) revert TokenTransferShortfall(received, amount);
    }

    function _reserveReward(uint256 projectId, uint256 amount) internal returns (bool) {
        Project storage p = projects[projectId];
        if (p.rewardEscrow < amount) return false;
        p.rewardEscrow -= amount;
        return true;
    }

    function _payAuthorFromEscrow(uint256 workId, uint256 amount, bool grantValidatorRep) internal {
        if (rewardPaid[workId]) return;
        if (amount == 0) revert InvalidStatus();

        Work storage w = works[workId];

        if (!_reserveReward(w.projectId, amount)) {
            pendingReward[workId] = amount;
            pendingRewardByProject[w.projectId] += amount;
            deferredObligations += amount;
            totalTokenObligations += amount;
            w.status = WorkStatusV6.APPROVED;
            _grantApprovalRep(workId, grantValidatorRep);
            emit RewardDeferred(workId, w.author, amount);
            return;
        }

        w.escrow = amount;
        _grantApprovalRep(workId, grantValidatorRep);
        _releaseEscrow(workId);
    }

    function _releaseEscrow(uint256 workId) internal {
        Work storage w = works[workId];
        uint16 feeBps = projects[w.projectId].feeBps;

        uint256 amount = w.escrow;
        if (amount == 0) revert InvalidStatus();

        w.escrow = 0;
        w.status = WorkStatusV6.APPROVED;
        rewardPaid[workId] = true;

        uint256 fee = (amount * feeBps) / 10_000;
        uint256 payout = amount - fee;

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

    /// @dev Начисление rep за одобрение. Для отменённого по спору отказа
    ///      валидатору rep не начисляется (grantValidatorRep = false).
    function _grantApprovalRep(uint256 workId, bool grantValidatorRep) internal {
        if (repGranted[workId]) return;
        repGranted[workId] = true;
        repGrantCount[workId] += 1;

        Work storage w = works[workId];
        rep[w.author] += REP_AUTHOR_OK;
        if (grantValidatorRep && w.validatorOf != address(0)) rep[w.validatorOf] += REP_VALIDATOR_OK;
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

    function disputeDeposit(uint256 projectId) public view returns (uint256) {
        return _depositAt(projects[projectId].reward);
    }

    /// @notice Экономика спора. Награда жюри делится только между
    ///      раскрывшими за большинство (в решении 2-1 это jurorPool / 2).
    ///      Стейк раскрывшего не под риском (слэш только за нераскрытие),
    ///      поэтому в цене подкупа JUROR_STAKE не учитывается.
    ///      #7: breakevenReward убран — это была константа MIN_DISPUTE_DEPOSIT,
    ///      не зависящая от reward и вводившая в заблуждение. Точка
    ///      окупаемости подкупа зависит от reward и курса WORK/ETH; её должен
    ///      вычислять вызывающий из deposit/jurorPool/jurorPayout.
    function disputeEconomics(uint256 projectId)
        public
        view
        returns (uint256 deposit, uint256 jurorPool, uint256 jurorPayout)
    {
        deposit = _depositAt(projects[projectId].reward);
        jurorPool = (deposit * JUROR_REWARD_BPS) / 10_000;
        jurorPayout = jurorPool / 2;
    }

    /// @notice #7: порог `reward`, выше которого подкуп 2 из 3 арбитров
    ///      экономически выгоден инициатору (при допущении 1 WORK == 1 ETH).
    ///      Это НЕ константа: `bribeCost` растёт с `reward`, так как депозит
    ///      спора масштабируется от награды. Формула:
    ///          bribeCost = 2 * jurorPayout + deposit / 2
    ///      При `reward > bribeCost` подкуп выгоден; `reward <= bribeCost` —
    ///      нет. Для текущих параметров `bribeCost == deposit`
    ///      (= clamp(0.5% * reward, 0.01 ETH, 5 ETH)), так как
    ///      `2 * jurorPayout = deposit / 2`.
    function disputeBreakeven(uint256 projectId) public view returns (uint256 bribeCost) {
        uint256 deposit = _depositAt(projects[projectId].reward);
        uint256 jurorPayout = (deposit * JUROR_REWARD_BPS) / 10_000 / 2;
        bribeCost = 2 * jurorPayout + deposit / 2;
    }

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
    function renounceOwnership() public override {
        revert CannotRenounceOwnership();
    }
}
