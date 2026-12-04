// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/utils/Pausable.sol";
import "./interfaces/IWorkToken.sol";

contract WorkRegistryV2 is Ownable, ReentrancyGuard, Pausable {
    uint256 public constant VALIDATOR_REP = 100;
    uint256 public constant BASE_REP = 10;
    uint256 public constant VALIDATOR_BONUS_REP = 1;
    uint16 public constant MAX_FEE_BPS = 200; // 2%

    enum ValidationMode {
        SELF,
        DELEGATED,
        HYBRID
    }

    struct Project {
        address owner;
        string name;
        string metadataURI;
        ValidationMode mode;
        uint16 feeBps;
        bool active;
        uint256 modeChangeUnlock;
    }

    struct Work {
        uint256 projectId;
        address author;
        bytes32 hash;
        string uri;
        ValidationMode modeAtSubmit;
        bool validated;
        bool approved;
        uint256 deposit;
    }

    IWorkToken public token;
    address public treasury;
    uint256 public depositAmount = 0.001 ether;
    uint256 public rewardPerWork = 100 * 1e18;

    uint256 public projectCount;
    uint256 public workCount;

    mapping(uint256 => Project) public projects;
    mapping(uint256 => Work) public works;
    mapping(uint256 => mapping(address => bool)) public isValidator;
    mapping(address => uint256) public rep;

    event TokenUpdated(address indexed token);
    event TreasuryUpdated(address indexed treasury);
    event DepositAmountUpdated(uint256 amount);
    event RewardPerWorkUpdated(uint256 amount);
    event ProjectRegistered(
        uint256 indexed projectId, address indexed owner, string name, ValidationMode mode, uint16 feeBps
    );
    event ValidatorAdded(uint256 indexed projectId, address indexed validator);
    event ValidatorRemoved(uint256 indexed projectId, address indexed validator);
    event WorkSubmitted(
        uint256 indexed workId, uint256 indexed projectId, address indexed author, bytes32 hash, string uri
    );
    event WorkValidated(
        uint256 indexed workId, address indexed validator, bool approved, uint8 complexity, uint8 quality
    );
    event RepUpdated(address indexed account, uint256 newRep, int256 delta);
    event ValidatorSlashed(address indexed validator, uint256 repSlash, uint256 ethSlash);
    event FeeMinted(address indexed treasury, uint256 amount);

    error ZeroAddress();
    error NotProjectOwner();
    error ProjectInactive();
    error UnknownWork();
    error AlreadySettled();
    error ExactDepositRequired();
    error NotAValidator();
    error CannotValidateOwnWork();
    error InvalidComplexity();
    error InvalidQuality();
    error FeeTooHigh();
    error TimelockActive();
    error TransferFailed();
    error CastOverflow();

    constructor(address _token, address _treasury) Ownable(msg.sender) {
        if (_token == address(0) || _treasury == address(0)) revert ZeroAddress();
        token = IWorkToken(_token);
        treasury = _treasury;
    }

    // ---------- Внутренние ----------
    /// @dev Безопасный каст uint256 -> int256 (защита от truncation)
    function _toInt256(uint256 x) internal pure returns (int256) {
        // casting to 'int256' is safe because we check x <= type(int256).max above
        // forge-lint: disable-next-line(unsafe-typecast)
        if (x > uint256(type(int256).max)) revert CastOverflow();
        // forge-lint: disable-next-line(unsafe-typecast)
        return int256(x);
    }

    // ---------- Админ ----------
    function setToken(address _token) external onlyOwner {
        if (_token == address(0)) revert ZeroAddress();
        token = IWorkToken(_token);
        emit TokenUpdated(_token);
    }

    function setTreasury(address _treasury) external onlyOwner {
        if (_treasury == address(0)) revert ZeroAddress();
        treasury = _treasury;
        emit TreasuryUpdated(_treasury);
    }

    function setDepositAmount(uint256 _amount) external onlyOwner {
        depositAmount = _amount;
        emit DepositAmountUpdated(_amount);
    }

    function setRewardPerWork(uint256 _amount) external onlyOwner {
        rewardPerWork = _amount;
        emit RewardPerWorkUpdated(_amount);
    }

    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    /// @notice Тестовое начисление REP (Sepolia). Для mainnet — удалить.
    function grantRep(address _account, uint256 _amount) external onlyOwner {
        rep[_account] += _amount;
        emit RepUpdated(_account, rep[_account], _toInt256(_amount));
    }

    /// @notice Слэшинг валидатора: REP + ETH в treasury.
    function slashValidator(address _validator, uint256 _repSlash, uint256 _ethSlash) external nonReentrant onlyOwner {
        uint256 currentRep = rep[_validator];
        uint256 actualSlash = _repSlash > currentRep ? currentRep : _repSlash;
        rep[_validator] = currentRep - actualSlash;

        // События до внешнего вызова (CEI)
        emit ValidatorSlashed(_validator, actualSlash, _ethSlash);
        emit RepUpdated(_validator, rep[_validator], -_toInt256(actualSlash));

        if (_ethSlash > 0) {
            // treasury is owner-controlled, not arbitrary
            // forge-lint: disable-next-line(arbitrary-send-eth)
            (bool ok,) = payable(treasury).call{value: _ethSlash}("");
            if (!ok) revert TransferFailed();
        }
    }

    // ---------- Проекты ----------
    function registerProject(string calldata _name, string calldata _metadataURI, ValidationMode _mode, uint16 _feeBps)
        external
        returns (uint256 projectId)
    {
        if (_feeBps > MAX_FEE_BPS) revert FeeTooHigh();
        projectId = projectCount++;
        projects[projectId] = Project({
            owner: msg.sender,
            name: _name,
            metadataURI: _metadataURI,
            mode: _mode,
            feeBps: _feeBps,
            active: true,
            modeChangeUnlock: 0
        });
        emit ProjectRegistered(projectId, msg.sender, _name, _mode, _feeBps);
    }

    function addValidator(uint256 _projectId, address _validator) external {
        Project storage p = projects[_projectId];
        if (p.owner != msg.sender) revert NotProjectOwner();
        if (!p.active) revert ProjectInactive();
        if (rep[_validator] < VALIDATOR_REP) revert NotAValidator();
        isValidator[_projectId][_validator] = true;
        emit ValidatorAdded(_projectId, _validator);
    }

    function removeValidator(uint256 _projectId, address _validator) external {
        Project storage p = projects[_projectId];
        if (p.owner != msg.sender) revert NotProjectOwner();
        isValidator[_projectId][_validator] = false;
        emit ValidatorRemoved(_projectId, _validator);
    }

    function changeMode(uint256 _projectId, ValidationMode _newMode) external {
        Project storage p = projects[_projectId];
        if (p.owner != msg.sender) revert NotProjectOwner();
        // block.timestamp manipulation (~15s) is negligible for a 7-day timelock
        // forge-lint: disable-next-line(block-timestamp)
        if (block.timestamp < p.modeChangeUnlock) revert TimelockActive();
        p.mode = _newMode;
        p.modeChangeUnlock = block.timestamp + 7 days;
    }

    // ---------- Вклады ----------
    function submitWork(uint256 _projectId, bytes32 _hash, string calldata _uri)
        external
        payable
        whenNotPaused
        returns (uint256 workId)
    {
        Project storage p = projects[_projectId];
        if (!p.active) revert ProjectInactive();
        if (msg.value != depositAmount) revert ExactDepositRequired();

        workId = workCount++;
        works[workId] = Work({
            projectId: _projectId,
            author: msg.sender,
            hash: _hash,
            uri: _uri,
            modeAtSubmit: p.mode,
            validated: false,
            approved: false,
            deposit: msg.value
        });
        emit WorkSubmitted(workId, _projectId, msg.sender, _hash, _uri);
    }

    function validateWork(uint256 _workId, uint8 _complexity, uint8 _quality, bool _approve)
        external
        nonReentrant
        whenNotPaused
    {
        Work storage w = works[_workId];
        if (w.author == address(0)) revert UnknownWork();
        if (w.validated) revert AlreadySettled();
        if (w.author == msg.sender) revert CannotValidateOwnWork();
        if (_complexity < 1 || _complexity > 5) revert InvalidComplexity();
        if (_quality < 50 || _quality > 150) revert InvalidQuality();

        Project storage p = projects[w.projectId];

        if (w.modeAtSubmit == ValidationMode.SELF) {
            if (msg.sender != p.owner) revert NotAValidator();
        } else {
            if (!isValidator[w.projectId][msg.sender]) revert NotAValidator();
        }

        // CEI: сначала состояние
        w.validated = true;
        w.approved = _approve;

        uint256 dep = w.deposit;
        w.deposit = 0;

        if (_approve) {
            uint256 repGain = (BASE_REP * _complexity * _quality) / 100;
            rep[w.author] += repGain;
            emit RepUpdated(w.author, rep[w.author], _toInt256(repGain));

            rep[msg.sender] += VALIDATOR_BONUS_REP;
            emit RepUpdated(msg.sender, rep[msg.sender], _toInt256(VALIDATOR_BONUS_REP));

            uint256 fee = 0;
            if (w.modeAtSubmit != ValidationMode.SELF && p.feeBps > 0) {
                fee = (rewardPerWork * p.feeBps) / 10_000;
                if (fee > rewardPerWork) fee = rewardPerWork; // safety
            }

            // События до внешних вызовов (CEI)
            if (fee > 0) {
                emit FeeMinted(treasury, fee);
            }
            emit WorkValidated(_workId, msg.sender, _approve, _complexity, _quality);

            // Внешние вызовы последними
            token.mint(w.author, rewardPerWork - fee);
            if (fee > 0) {
                token.mint(treasury, fee);
            }

            if (dep > 0) {
                // w.author is set at submitWork by msg.sender, not arbitrary
                // forge-lint: disable-next-line(arbitrary-send-eth)
                (bool ok,) = payable(w.author).call{value: dep}("");
                if (!ok) revert TransferFailed();
            }
        } else {
            // Событие до внешнего вызова (CEI)
            emit WorkValidated(_workId, msg.sender, _approve, _complexity, _quality);

            if (dep > 0) {
                emit FeeMinted(treasury, dep);
                // treasury is owner-controlled, not arbitrary
                // forge-lint: disable-next-line(arbitrary-send-eth)
                (bool ok,) = payable(treasury).call{value: dep}("");
                if (!ok) revert TransferFailed();
            }
        }
    }

    receive() external payable {}
}
