// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import "@openzeppelin/contracts/token/ERC20/extensions/ERC20Capped.sol";
import "@openzeppelin/contracts/access/extensions/AccessControlDefaultAdminRules.sol";
import "./interfaces/IWorkToken.sol";

/// @title WorkToken
/// @notice ERC20 (capped) с ролью минтера, founder-аллокацией и burn.
/// @dev M-1: `totalMinted` (running-sum эмиссии) закрывает повторный минт
///      ранее сожжённых токенов; ERC20Capped оставлен как defense-in-depth.
/// @dev M-2: `DEFAULT_ADMIN_ROLE` управляется через
///      `AccessControlDefaultAdminRules` (двухэтапная передача + timelock).
contract WorkToken is IWorkToken, ERC20, ERC20Capped, AccessControlDefaultAdminRules {
    bytes32 public constant MINTER_ROLE = keccak256("MINTER_ROLE");

    uint256 public constant MAX_SUPPLY = 100_000_000 * 1e18;
    uint256 public constant FOUNDER_ALLOCATION = 10_000_000 * 1e18;

    /// @dev M-2: задержка на двухэтапную передачу DEFAULT_ADMIN_ROLE.
    uint48 public constant ADMIN_TRANSFER_DELAY = 3 days;

    /// @dev M-1: кумулятивно выпущено (включая founder-аллокацию).
    ///      Не уменьшается при burn, поэтому сожжённые токены нельзя
    ///      выпустить повторно.
    uint256 public totalMinted;

    error ZeroAddress();
    error MintCapExceeded();

    /// @param initialAdmin получатель DEFAULT_ADMIN_ROLE (не MINTER_ROLE).
    /// @param founderVesting получатель FOUNDER_ALLOCATION.
    constructor(address initialAdmin, address founderVesting)
        ERC20("WorkToken", "WORK")
        ERC20Capped(MAX_SUPPLY)
        AccessControlDefaultAdminRules(ADMIN_TRANSFER_DELAY, initialAdmin)
    {
        // L-1 / I-1: явная проверка нулевых адресов (custom error вместо
        // строки). Случай initialAdmin == 0 дополнительно отсекается базовым
        // конструктором OZ (AccessControlInvalidDefaultAdmin) до этого кода.
        if (initialAdmin == address(0) || founderVesting == address(0)) revert ZeroAddress();

        // M-1: founder-аллокация учитывается в running-sum с самого старта,
        // иначе её тоже можно было бы выпустить повторно после burn.
        totalMinted = FOUNDER_ALLOCATION;
        _mint(founderVesting, FOUNDER_ALLOCATION);

        // L-1: MINTER_ROLE намеренно НЕ выдаётся initialAdmin автоматически —
        // только явным grantRole(...) с DEFAULT_ADMIN_ROLE.
    }

    /// @dev M-1: cap по кумулятивной эмиссии, а не по текущему totalSupply.
    function mint(address to, uint256 amount) external onlyRole(MINTER_ROLE) {
        if (totalMinted + amount > MAX_SUPPLY) revert MintCapExceeded();
        totalMinted += amount;
        _mint(to, amount);
    }

    function burn(uint256 amount) external {
        _burn(msg.sender, amount);
    }

    function _update(address from, address to, uint256 value)
        internal
        override(ERC20, ERC20Capped)
    {
        super._update(from, to, value);
    }
}
