// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

interface IWorkToken is IERC20 {
    function mint(address to, uint256 amount) external;
}

contract WorkRegistryV3 is Ownable, ReentrancyGuard {
    // ---------- Константы ----------
    uint256 public constant VALIDATOR_REP = 100;
    uint256 public constant MIN_JURY_REP = 50;
    uint256 public constant MIN_QUORUM = 3;
    uint256 public constant DISPUTE_DEPOSIT = 0.002 ether;
    uint256 public constant DISPUTE_WINDOW = 24 hours;
    uint256 public constant VOTING_WINDOW = 3 days;
    uint16 public constant MAX_FEE_BPS = 200; // 2%
    uint256 public constant REP_AUTHOR_OK = 30;
    uint256 public constant REP_VALIDATOR_OK = 1;

    IWorkToken public immutable workToken;

    // ---------- Проекты ----------
    enum ValidationMode {
        SELF,
        DELEGATED
    }

    struct Project {
        address owner;
        uint256 reward;
        uint256 depositAmount;
        uint16 feeBps;
        bool active;
        ValidationMode mode;
    }
    uint256 public projectCount;
    mapping(uint256 => Project) public projects;

    // ---------- Вклады ----------
    enum WorkStatusV3 {
        NONE,
        PENDING,
        APPROVED_PENDING,
        APPROVED,
        REJECTED,
        DISPUTED
    }

    struct Work {
        uint256 projectId;
        address author;
        string uri;
        uint8 difficulty;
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

    // ---------- Споры ----------
    enum DisputeStatus {
        NONE,
        OPEN,
        RESOLVED_AUTHOR,
        RESOLVED_VALIDATOR,
        CANCELLED
    }

    struct Dispute {
        uint256 workId;
        address initiator;
        string reasonURI;
        uint256 createdAt;
        uint256 deadline;
        DisputeStatus status;
        uint256 votesForAuthor;
        uint256 votesForValidator;
    }
    uint256 public disputeCount;
    mapping(uint256 => Dispute) public disputes;
    mapping(uint256 => mapping(address => bool)) public hasVoted;

    // ---------- Аварийный минт ----------
    mapping(uint256 => bool) public mintFailed;

    // ---------- События ----------
    event ProjectRegistered(
        uint256 indexed projectId, address indexed owner, uint256 reward, uint16 feeBps, ValidationMode mode
    );
    event ProjectActiveSet(uint256 indexed projectId, bool active);
    event ValidatorAdded(uint256 indexed projectId, address indexed validator);
    event RepGranted(address indexed user, uint256 amount);
    event WorkSubmitted(uint256 indexed workId, uint256 indexed projectId, address indexed author, uint256 deposit);
    event WorkApprovedPending(
        uint256 indexed workId, address indexed validator, uint256 disputeWindowEnd, uint256 escrow
    );
    event WorkRejected(uint256 indexed workId, address indexed validator);
    event WorkFinalized(uint256 indexed workId, address indexed author, uint256 payout, uint256 fee);
    event MintFailed(uint256 indexed workId, bytes reason);
    event DisputeOpened(uint256 indexed disputeId, uint256 indexed workId, address indexed initiator, string reasonURI);
    event VoteCast(uint256 indexed disputeId, address indexed juror, bool supportAuthor);
    event DisputeResolved(
        uint256 indexed disputeId, DisputeStatus status, uint256 votesForAuthor, uint256 votesForValidator
    );
    event RepSlashed(address indexed user, uint256 amount);
    event TreasuryPaid(uint256 indexed workId, uint256 amount);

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

    constructor(address _workToken, address _owner) Ownable(_owner) {
        workToken = IWorkToken(_workToken);
    }

    // =====================================================================
    // ПРОЕКТЫ
    // =====================================================================
    function registerProject(uint256 reward, uint256 depositAmount, uint16 feeBps, ValidationMode mode)
        external
        returns (uint256 projectId)
    {
        if (feeBps > MAX_FEE_BPS) revert FeeTooHigh();
        projectId = projectCount++;
        projects[projectId] = Project({
            owner: msg.sender, reward: reward, depositAmount: depositAmount, feeBps: feeBps, active: true, mode: mode
        });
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

    function grantRep(address user, uint256 amount) external onlyOwner {
        rep[user] += amount;
        emit RepGranted(user, amount);
    }

    // =====================================================================
    // ВКЛАДЫ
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
            status: WorkStatusV3.PENDING,
            deposit: msg.value,
            validatorOf: address(0),
            escrow: 0
        });
        emit WorkSubmitted(workId, projectId, msg.sender, msg.value);
    }

    /// approve=true  -> APPROVED_PENDING + минт в escrow (V3), окно 24ч
    /// approve=false -> REJECTED, автор может оспорить
    function validateWork(uint256 workId, uint8, uint8, bool approve) external nonReentrant {
        Work storage w = works[workId];
        if (w.status != WorkStatusV3.PENDING) revert InvalidStatus();

        Project memory p = projects[w.projectId];
        if (p.owner != msg.sender && !isValidator[w.projectId][msg.sender]) revert NotAValidator();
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

        // Approve: минт в ESCROW (V3), автор получит после окна
        w.status = WorkStatusV3.APPROVED_PENDING;
        workDisputeWindowEnd[workId] = block.timestamp + DISPUTE_WINDOW;
        w.escrow = p.reward;
        w.deposit = 0;

        _mintToEscrow(workId, p.reward);

        rep[w.author] += REP_AUTHOR_OK;
        rep[msg.sender] += REP_VALIDATOR_OK;

        emit WorkApprovedPending(workId, msg.sender, workDisputeWindowEnd[workId], p.reward);
    }

    // =====================================================================
    // ФИНАЛИЗАЦИЯ
    // =====================================================================
    function finalizeWork(uint256 workId) external nonReentrant {
        Work storage w = works[workId];
        if (w.status != WorkStatusV3.APPROVED_PENDING) revert InvalidStatus();
        if (block.timestamp <= workDisputeWindowEnd[workId]) revert DisputeWindowOpen();
        _releaseEscrow(workId);
    }

    // =====================================================================
    // СПОРЫ (жёсткая матрица)
    // =====================================================================
    function openDispute(uint256 workId, string calldata reasonURI)
        external
        payable
        nonReentrant
        returns (uint256 disputeId)
    {
        if (msg.value != DISPUTE_DEPOSIT) revert WrongDeposit();

        Work storage w = works[workId];
        Project memory p = projects[w.projectId];

        if (w.status == WorkStatusV3.REJECTED) {
            if (msg.sender != w.author) revert NotAuthorOrOwner(); // только автор
        } else if (w.status == WorkStatusV3.APPROVED_PENDING) {
            if (block.timestamp > workDisputeWindowEnd[workId]) revert DisputeWindowClosed();
            if (msg.sender != p.owner) revert NotAuthorOrOwner(); // только заказчик
        } else {
            revert InvalidStatus();
        }

        disputeId = disputeCount++;
        disputes[disputeId] = Dispute({
            workId: workId,
            initiator: msg.sender,
            reasonURI: reasonURI,
            createdAt: block.timestamp,
            deadline: block.timestamp + VOTING_WINDOW,
            status: DisputeStatus.OPEN,
            votesForAuthor: 0,
            votesForValidator: 0
        });
        w.status = WorkStatusV3.DISPUTED;
        emit DisputeOpened(disputeId, workId, msg.sender, reasonURI);
    }

    function voteOnDispute(uint256 disputeId, bool supportAuthor) external {
        Dispute storage d = disputes[disputeId];
        if (d.status != DisputeStatus.OPEN) revert DisputeNotOpen();
        if (block.timestamp > d.deadline) revert VotingClosed();

        // Сначала отсекаем стороны спора (конфликт интересов)
        Work memory w = works[d.workId];
        Project memory p = projects[w.projectId];
        if (msg.sender == w.author || msg.sender == p.owner) revert NotAuthorOrOwner();

        // Потом — репутация и дубли голоса
        if (rep[msg.sender] < MIN_JURY_REP) revert RepTooLow();
        if (hasVoted[disputeId][msg.sender]) revert AlreadyVoted();

        hasVoted[disputeId][msg.sender] = true;
        if (supportAuthor) d.votesForAuthor++;
        else d.votesForValidator++;
        emit VoteCast(disputeId, msg.sender, supportAuthor);
    }

    function resolveDispute(uint256 disputeId) external nonReentrant {
        Dispute storage d = disputes[disputeId];
        if (d.status != DisputeStatus.OPEN) revert DisputeNotOpen();
        if (block.timestamp <= d.deadline) revert DisputeWindowOpen();

        Work storage w = works[d.workId];
        Project memory p = projects[w.projectId];
        uint256 totalVotes = d.votesForAuthor + d.votesForValidator;

        // Кворум не набран -> CANCELLED, залог инициатору, статус откатываем
        if (totalVotes < MIN_QUORUM) {
            d.status = DisputeStatus.CANCELLED;
            w.status = (w.escrow > 0) ? WorkStatusV3.APPROVED_PENDING : WorkStatusV3.REJECTED;
            _sendEth(d.initiator, DISPUTE_DEPOSIT);
            emit DisputeResolved(disputeId, DisputeStatus.CANCELLED, d.votesForAuthor, d.votesForValidator);
            return;
        }

        bool authorWins = d.votesForAuthor > d.votesForValidator;
        uint256 winnerHalf = DISPUTE_DEPOSIT / 2;
        uint256 protocolHalf = DISPUTE_DEPOSIT - winnerHalf;

        if (authorWins) {
            d.status = DisputeStatus.RESOLVED_AUTHOR;
            w.status = WorkStatusV3.APPROVED;
            _slashHalf(w.validatorOf);
            if (w.escrow > 0) _releaseEscrow(d.workId);
            _sendEth(w.author, winnerHalf);
            _sendEth(owner(), protocolHalf);
        } else {
            d.status = DisputeStatus.RESOLVED_VALIDATOR;
            w.status = WorkStatusV3.REJECTED;
            _slashHalf(w.author);
            uint256 amount = w.escrow;
            if (amount > 0) {
                w.escrow = 0;
                if (!workToken.transfer(owner(), amount)) revert TransferFailed();
                emit TreasuryPaid(d.workId, amount);
            }
            _sendEth(p.owner, winnerHalf);
            _sendEth(owner(), protocolHalf);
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
    function _mintToEscrow(uint256 workId, uint256 amount) internal {
        try workToken.mint(address(this), amount) {
        // ok
        }
        catch (bytes memory reason) {
            mintFailed[workId] = true;
            emit MintFailed(workId, reason);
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
