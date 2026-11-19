// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

interface IWorkToken is IERC20 {
    function mint(address to, uint256 amount) external;
}

contract WorkRegistryV5 is Ownable, ReentrancyGuard {
    // ---------- Константы ----------
    uint256 public constant VALIDATOR_REP    = 100;
    uint256 public constant MIN_JURY_REP     = 50;
    uint256 public constant MIN_QUORUM       = 3;
    uint256 public constant DISPUTE_DEPOSIT  = 0.002 ether;
    uint256 public constant DISPUTE_WINDOW   = 24 hours;
    uint16  public constant MAX_FEE_BPS      = 200;   // 2%
    uint256 public constant REP_AUTHOR_OK    = 30;
    uint256 public constant REP_VALIDATOR_OK = 1;
    
    // Константы V4
    uint256 public constant JUROR_STAKE      = 0.01 ether; // Залог арбитра
    uint256 public constant COMMIT_WINDOW    = 2 days;     // Фаза Commit
    uint256 public constant REVEAL_WINDOW    = 1 days;     // Фаза Reveal
    uint256 public constant JUROR_REWARD_BPS = 3000;       // 30% от залога спора жюри

    IWorkToken public immutable workToken;

    // ---------- Проекты ----------
    enum ValidationMode { SELF, DELEGATED }
    struct Project {
        address owner;
        uint256 reward;
        uint256 depositAmount;
        uint16  feeBps;
        bool    active;
        ValidationMode mode;
    }
    uint256 public projectCount;
    mapping(uint256 => Project) public projects;

    // ---------- Вклады ----------
    enum WorkStatusV3 { NONE, PENDING, APPROVED_PENDING, APPROVED, REJECTED, DISPUTED }
    struct Work {
        uint256 projectId;
        address author;
        string  uri;
        uint8   difficulty;
        WorkStatusV3 status;
        uint256 deposit;
        address validatorOf;
        uint256 escrow;
    }
    uint256 public workCount;
    mapping(uint256 => Work) public works;
    mapping(uint256 => uint256) public workDisputeWindowEnd;

    // ---------- Репутация ----------
    mapping(address => uint256) public rep;
    mapping(uint256 => mapping(address => bool)) public isValidator;

    // ---------- Пул арбитров (V4) ----------
    address[] public activeJurors;
    mapping(address => bool) public isJuror;
    mapping(address => uint256) public jurorStake;

    // ---------- Споры ----------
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
        address[3] jury;
        mapping(address => bytes32) commits;
        mapping(address => bool) revealed;
    }
    uint256 public disputeCount;
    mapping(uint256 => Dispute) public disputes;

    // Геттеры для фронтенда
    function getCommit(uint256 disputeId, address juror) external view returns (bytes32) {
        return disputes[disputeId].commits[juror];
    }

    function getJury(uint256 disputeId) external view returns (address[3] memory) {
        return disputes[disputeId].jury;
    }

    // ---------- Аварийный минт ----------
    mapping(uint256 => bool) public mintFailed;

    // ---------- Pull-Payments & Stakes (V5) ----------
    mapping(address => uint256) public pendingWithdrawals;
    mapping(address => uint256) public lockedStakes;

    // ---------- События ----------
    event ProjectRegistered(uint256 indexed projectId, address indexed owner, uint256 reward, uint16 feeBps, ValidationMode mode);
    event ProjectActiveSet(uint256 indexed projectId, bool active);
    event ValidatorAdded(uint256 indexed projectId, address indexed validator);
    event ValidatorRemoved(uint256 indexed projectId, address indexed validator);
    event RepGranted(address indexed user, uint256 amount);
    event WorkSubmitted(uint256 indexed workId, uint256 indexed projectId, address indexed author, uint256 deposit);
    event WorkApprovedPending(uint256 indexed workId, address indexed validator, uint256 disputeWindowEnd, uint256 escrow);
    event WorkRejected(uint256 indexed workId, address indexed validator);
    event WorkFinalized(uint256 indexed workId, address indexed author, uint256 payout, uint256 fee);
    event MintFailed(uint256 indexed workId, bytes reason);
    event DisputeOpened(uint256 indexed disputeId, uint256 indexed workId, address indexed initiator, string reasonURI);
    event DisputeResolved(uint256 indexed disputeId, DisputeStatus status, uint256 votesForAuthor, uint256 votesForValidator);
    event RepSlashed(address indexed user, uint256 amount);
    event TreasuryPaid(uint256 indexed workId, uint256 amount);
    
    // Новые события V4
    event JurorJoined(address indexed juror, uint256 stake);
    event JurorLeft(address indexed juror);
    event VoteCommitted(uint256 indexed disputeId, address indexed juror);
    event VoteRevealed(uint256 indexed disputeId, address indexed juror, bool supportAuthor);
    event JurorSlashed(address indexed juror, uint256 amount);

    // ---------- Ошибки ----------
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

    constructor(address _workToken, address _owner) Ownable(_owner) {
        workToken = IWorkToken(_workToken);
    }

    // =====================================================================
    // ПРОЕКТЫ
    // =====================================================================
    function registerProject(uint256 reward, uint256 depositAmount, uint16 feeBps, ValidationMode mode) external returns (uint256 projectId) {
        if (feeBps > MAX_FEE_BPS) revert FeeTooHigh();
        projectId = projectCount++;
        projects[projectId] = Project({ owner: msg.sender, reward: reward, depositAmount: depositAmount, feeBps: feeBps, active: true, mode: mode });
        emit ProjectRegistered(projectId, msg.sender, reward, feeBps, mode);
    }

    function setProjectActive(uint256 projectId, bool active) external {
        if (projects[projectId].owner != msg.sender) revert NotProjectOwner();
        projects[projectId].active = active;
        emit ProjectActiveSet(projectId, active);
    }

    function addValidator(uint256 projectId, address validator) external {
        if (projects[projectId].owner != msg.sender) revert NotProjectOwner();
        if (rep[validator] < VALIDATOR_REP) revert NotAValidator();
        isValidator[projectId][validator] = true;
        emit ValidatorAdded(projectId, validator);
    }

    function removeValidator(uint256 projectId, address validator) external {
        if (projects[projectId].owner != msg.sender) revert NotProjectOwner();
        isValidator[projectId][validator] = false;
        emit ValidatorRemoved(projectId, validator);
    }

    function grantRep(address user, uint256 amount) external onlyOwner {
        rep[user] += amount;
        emit RepGranted(user, amount);
    }

    // =====================================================================
    // ВКЛАДЫ
    // =====================================================================
    function submitWork(uint256 projectId, string calldata uri, uint8 difficulty) external payable returns (uint256 workId) {
        Project memory p = projects[projectId];
        if (!p.active) revert ProjectInactive();
        if (msg.value != p.depositAmount) revert WrongDeposit();

        workId = workCount++;
        works[workId] = Work({ projectId: projectId, author: msg.sender, uri: uri, difficulty: difficulty, status: WorkStatusV3.PENDING, deposit: msg.value, validatorOf: address(0), escrow: 0 });
        emit WorkSubmitted(workId, projectId, msg.sender, msg.value);
    }

    function validateWork(uint256 workId, uint8, uint8, bool approve) external nonReentrant {
        Work storage w = works[workId];
        if (w.status != WorkStatusV3.PENDING) revert InvalidStatus();
        Project memory p = projects[w.projectId];
        if (p.owner == msg.sender) revert CannotValidateOwnWork(); // Владелец не может валидировать
        if (!isValidator[w.projectId][msg.sender]) revert NotAValidator();
        if (w.author == msg.sender) revert CannotValidateOwnWork();

        w.validatorOf = msg.sender;

        if (!approve) {
            uint256 dep = w.deposit;
            w.deposit = 0;
            w.status = WorkStatusV3.REJECTED;
            _returnDeposit(w.author, dep);
            emit WorkRejected(workId, msg.sender);
            return;
        }

        w.status = WorkStatusV3.APPROVED_PENDING;
        workDisputeWindowEnd[workId] = block.timestamp + DISPUTE_WINDOW;
        w.escrow = p.reward;
        w.deposit = 0;

        _mintToEscrow(workId, p.reward);
        rep[w.author] += REP_AUTHOR_OK;
        rep[msg.sender] += REP_VALIDATOR_OK;
        emit WorkApprovedPending(workId, msg.sender, workDisputeWindowEnd[workId], p.reward);
    }

    function finalizeWork(uint256 workId) external nonReentrant {
        Work storage w = works[workId];
        if (w.status != WorkStatusV3.APPROVED_PENDING) revert InvalidStatus();
        if (block.timestamp <= workDisputeWindowEnd[workId]) revert DisputeWindowOpen();
        _releaseEscrow(workId);
    }

    // =====================================================================
    // ПУЛ АРБИТРОВ (СТЕЙКИНГ)
    // =====================================================================
    function becomeJuror() external payable nonReentrant {
        if (isJuror[msg.sender]) revert AlreadyVoted(); // Используем для "уже в пуле"
        if (rep[msg.sender] < MIN_JURY_REP) revert RepTooLow();
        if (msg.value != JUROR_STAKE) revert WrongDeposit();
        
        isJuror[msg.sender] = true;
        jurorStake[msg.sender] = msg.value;
        activeJurors.push(msg.sender);
        emit JurorJoined(msg.sender, msg.value);
    }

    function leaveJuror() external nonReentrant {
        if (!isJuror[msg.sender]) revert NotAValidator(); // Используем для "не в пуле"
        
        isJuror[msg.sender] = false;
        uint256 stake = jurorStake[msg.sender];
        jurorStake[msg.sender] = 0;
        _removeJuror(msg.sender);
        
        _sendEth(msg.sender, stake);
        emit JurorLeft(msg.sender);
    }

    function _removeJuror(address juror) internal {
        for (uint i = 0; i < activeJurors.length; i++) {
            if (activeJurors[i] == juror) {
                activeJurors[i] = activeJurors[activeJurors.length - 1];
                activeJurors.pop();
                break;
            }
        }
    }

    // =====================================================================
    // СПОРЫ V4 (Commit-Reveal + Случайное жюри)
    // =====================================================================
    function openDispute(uint256 workId, string calldata reasonURI) external payable nonReentrant returns (uint256 disputeId) {
        if (msg.value != DISPUTE_DEPOSIT) revert WrongDeposit();
        if (mintFailed[workId]) revert InvalidStatus(); // Нельзя спорить, если минт упал
        Work storage w = works[workId];
        Project memory p = projects[w.projectId];

        if (w.status == WorkStatusV3.REJECTED) {
            if (msg.sender != w.author) revert NotAuthorOrOwner();
        } else if (w.status == WorkStatusV3.APPROVED_PENDING) {
            if (block.timestamp > workDisputeWindowEnd[workId]) revert DisputeWindowClosed();
            if (msg.sender != p.owner) revert NotAuthorOrOwner();
        } else {
            revert InvalidStatus();
        }

        if (activeJurors.length < 3) revert NotEnoughJurors();

        disputeId = disputeCount++;
        Dispute storage d = disputes[disputeId];
        d.workId = workId;
        d.initiator = msg.sender;
        d.reasonURI = reasonURI;
        d.createdAt = block.timestamp;
        d.commitDeadline = block.timestamp + COMMIT_WINDOW;
        d.revealDeadline = d.commitDeadline + REVEAL_WINDOW;
        d.status = DisputeStatus.OPEN;

        // Выбор жюри
        uint256 seed = uint256(keccak256(abi.encodePacked(block.timestamp, block.prevrandao, disputeId)));
        uint256[3] memory chosenIndices;
        chosenIndices[0] = seed % activeJurors.length;
        chosenIndices[1] = (seed / 100) % activeJurors.length;
        chosenIndices[2] = (seed / 10000) % activeJurors.length;

        if (chosenIndices[1] == chosenIndices[0]) chosenIndices[1] = (chosenIndices[1] + 1) % activeJurors.length;
        if (chosenIndices[2] == chosenIndices[0] || chosenIndices[2] == chosenIndices[1]) {
            chosenIndices[2] = (chosenIndices[2] + 1) % activeJurors.length;
            if (chosenIndices[2] == chosenIndices[0] || chosenIndices[2] == chosenIndices[1]) {
                chosenIndices[2] = (chosenIndices[2] + 1) % activeJurors.length;
            }
        }

        d.jury[0] = activeJurors[chosenIndices[0]];
        d.jury[1] = activeJurors[chosenIndices[1]];
        d.jury[2] = activeJurors[chosenIndices[2]];

        // Блокируем стейки, чтобы они не могли выйти
        lockedStakes[d.jury[0]] += JUROR_STAKE;
        lockedStakes[d.jury[1]] += JUROR_STAKE;
        lockedStakes[d.jury[2]] += JUROR_STAKE;

        w.status = WorkStatusV3.DISPUTED;
        emit DisputeOpened(disputeId, workId, msg.sender, reasonURI);
    }

    function commitVote(uint256 disputeId, bytes32 commitHash) external {
        Dispute storage d = disputes[disputeId];
        if (d.status != DisputeStatus.OPEN) revert DisputeNotOpen();
        if (block.timestamp > d.commitDeadline) revert VotingClosed();
        
        bool isSelected = (msg.sender == d.jury[0] || msg.sender == d.jury[1] || msg.sender == d.jury[2]);
        if (!isSelected) revert NotSelectedAsJuror();

        d.commits[msg.sender] = commitHash;
        emit VoteCommitted(disputeId, msg.sender);
    }

    function revealVote(uint256 disputeId, bool supportAuthor, bytes32 secretSalt) external {
        Dispute storage d = disputes[disputeId];
        if (d.status != DisputeStatus.OPEN) revert DisputeNotOpen();
        if (block.timestamp <= d.commitDeadline) revert DisputeWindowOpen();
        if (block.timestamp > d.revealDeadline) revert VotingClosed();

        bool isSelected = (msg.sender == d.jury[0] || msg.sender == d.jury[1] || msg.sender == d.jury[2]);
        if (!isSelected) revert NotSelectedAsJuror();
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
        if (block.timestamp <= d.revealDeadline) revert DisputeWindowOpen();

        Work storage w = works[d.workId];
        Project memory p = projects[w.projectId];
        uint256 totalVotes = d.votesForAuthor + d.votesForValidator;

        uint256 jurorPool = (DISPUTE_DEPOSIT * JUROR_REWARD_BPS) / 10000;
        uint256 rewardPerJuror = jurorPool / 3;
        uint256 protocolPool = DISPUTE_DEPOSIT - (DISPUTE_DEPOSIT / 2) - jurorPool;
        uint256 winnerHalf = DISPUTE_DEPOSIT / 2;

        for (uint i = 0; i < 3; i++) {
            address juror = d.jury[i];
            lockedStakes[juror] -= JUROR_STAKE;
            if (!d.revealed[juror]) {
                uint256 stake = jurorStake[juror];
                jurorStake[juror] = 0;
                isJuror[juror] = false;
                _removeJuror(juror);
                _sendEth(owner(), stake); // Штраф в Treasury
                emit JurorSlashed(juror, stake);
            } else {
                _sendEth(juror, rewardPerJuror); // Награда
            }
        }

        // Кворум: минимум 2 голоса (если 1 прогулял)
        if (totalVotes < 2) {
            d.status = DisputeStatus.CANCELLED;
            w.status = (w.escrow > 0) ? WorkStatusV3.APPROVED_PENDING : WorkStatusV3.REJECTED;
            _sendEth(d.initiator, winnerHalf);
            _sendEth(owner(), protocolPool);
            emit DisputeResolved(disputeId, DisputeStatus.CANCELLED, d.votesForAuthor, d.votesForValidator);
            return;
        }

        bool authorWins;
        if (d.votesForAuthor == d.votesForValidator) {
            // Ничья (1 на 1): побеждает инициатор спора
            authorWins = (d.initiator == w.author);
        } else {
            authorWins = d.votesForAuthor > d.votesForValidator;
        }
        if (authorWins) {
            d.status = DisputeStatus.RESOLVED_AUTHOR;
            w.status = WorkStatusV3.APPROVED;
            _slashHalf(w.validatorOf);
            if (w.escrow > 0) _releaseEscrow(d.workId);
            _sendEth(w.author, winnerHalf);
            _sendEth(owner(), protocolPool);
        } else {
            d.status = DisputeStatus.RESOLVED_VALIDATOR;
            w.status = WorkStatusV3.REJECTED;
            _slashHalf(w.author);
            _slashHalf(w.validatorOf); // Слэш валидатора (фикс V4)
            uint256 amount = w.escrow;
            if (amount > 0) {
                w.escrow = 0;
                if (!workToken.transfer(owner(), amount)) revert TransferFailed();
                emit TreasuryPaid(d.workId, amount);
            }
            _sendEth(p.owner, winnerHalf);
            _sendEth(owner(), protocolPool);
        }
        emit DisputeResolved(disputeId, d.status, d.votesForAuthor, d.votesForValidator);
    }

    // =====================================================================
    // RETRY MINT
    // =====================================================================
    function retryMint(uint256 workId) external nonReentrant onlyOwner {
        if (!mintFailed[workId]) revert NothingToRetry();
        Work storage w = works[workId];
        if (w.status != WorkStatusV3.APPROVED_PENDING && w.status != WorkStatusV3.APPROVED) revert InvalidStatus();
        Project memory p = projects[w.projectId];
        mintFailed[workId] = false;
        w.escrow = p.reward;
        _mintToEscrow(workId, p.reward);
    }

    // =====================================================================
    // ВНУТРЕННИЕ
    // =====================================================================
    function _mintToEscrow(uint256 workId, uint256 amount) internal returns (bool) {
        try workToken.mint(address(this), amount) {
            return true;
        } catch (bytes memory reason) {
            mintFailed[workId] = true;
            emit MintFailed(workId, reason);
            return false;
        }
    }

    function _releaseEscrow(uint256 workId) internal {
        Work storage w = works[workId];
        Project memory p = projects[w.projectId];
        uint256 amount = w.escrow;
        if (amount == 0) {
            w.status = WorkStatusV3.APPROVED;
            emit WorkFinalized(workId, w.author, 0, 0);
            return;
        }
        w.escrow = 0;
        w.status = WorkStatusV3.APPROVED;

        uint256 fee = (amount * p.feeBps) / 10_000;
        uint256 payout = amount - fee;
        if (!workToken.transfer(w.author, payout)) revert TransferFailed();
        if (fee > 0 && !workToken.transfer(owner(), fee)) revert TransferFailed();
        emit WorkFinalized(workId, w.author, payout, fee);
    }

    function _slashHalf(address user) internal {
        uint256 r = rep[user];
        uint256 amount = r / 2;
        if (amount == 0) return;
        rep[user] = r - amount;
        emit RepSlashed(user, amount);
    }

    function _returnDeposit(address to, uint256 amount) internal {
        if (amount == 0) return;
        _sendEth(to, amount);
    }

    function _sendEth(address to, uint256 amount) internal {
        // slither-disable-next-line arbitrary-send-eth
        (bool ok,) = to.call{value: amount}("");
        if (!ok) revert TransferFailed();
    }

    receive() external payable {}
}