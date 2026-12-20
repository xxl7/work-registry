// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Script, console} from "forge-std/Script.sol";

interface ISafeW {
    function nonce() external view returns (uint256);
    function execTransaction(
        address to,
        uint256 value,
        bytes calldata data,
        uint8 operation,
        uint256 safeTxGas,
        uint256 baseGas,
        uint256 gasPrice,
        address gasToken,
        address refundReceiver,
        bytes calldata signatures
    ) external payable returns (bool success);
}

interface IRegistryFees {
    function withdraw() external;
    function withdrawToken() external;
    function pendingWithdrawals(address) external view returns (uint256);
    function pendingTokenWithdrawals(address) external view returns (uint256);
    function totalPendingEth() external view returns (uint256);
    function totalTokenObligations() external view returns (uint256);
}

/// @dev Вывод протокольных fee с главного реестра 0xe75Db на Safe:
///      0.002 ETH (procCut/2 смоука did=0) + 0.02 WORK (fee 2% награды).
///      Две Safe-транзакции: withdraw() и withdrawToken() от имени Safe
///      (to = REGISTRY, средства уходят на баланс Safe — pull в реестре).
///      Подписанты: AUTHOR_PK (0x3963) и PRIVATE_KEY (0x5735, executor —
///      платит газ); порядок подписей по возрастанию адреса.
///      Broadcast ТОЛЬКО с --slow (EIP-7702 аккаунты не терпят параллель).
contract SafeWithdrawFees is Script {
    address constant SAFE = 0x4C6E76a56051a2E10a3aA008D98bcf53908A354a;
    address constant REGISTRY = 0xe75Db62982C5d1A708D7803D66d909bdCE87f033;
    uint256 constant CHAIN_ID = 11155111;

    bytes32 constant DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(uint256 chainId,address verifyingContract)");
    bytes32 constant SAFE_TYPEHASH =
        keccak256(
            "SafeTx(address to,uint256 value,bytes data,uint8 operation,uint256 safeTxGas,uint256 baseGas,uint256 gasPrice,address gasToken,address refundReceiver,uint256 nonce)"
        );

    function run() external {
        uint256 pk1 = _key("PRIVATE_KEY"); // 0x5735 (owner, executor)
        uint256 pk0 = _key("AUTHOR_PK"); // 0x3963 (owner)
        require(vm.addr(pk0) < vm.addr(pk1), "signers must be sorted ascending");

        bytes[2] memory CALLS = [
            abi.encodeCall(IRegistryFees.withdraw, ()),
            abi.encodeCall(IRegistryFees.withdrawToken, ())
        ];

        vm.startBroadcast(pk1);
        for (uint256 i = 0; i < CALLS.length; i++) {
            uint256 nonce = ISafeW(SAFE).nonce();
            bytes32 domainSeparator = keccak256(abi.encode(DOMAIN_TYPEHASH, CHAIN_ID, SAFE));
            bytes32 structHash =
                keccak256(
                    abi.encode(
                        SAFE_TYPEHASH,
                        REGISTRY,
                        uint256(0),
                        keccak256(CALLS[i]),
                        uint8(0),
                        uint256(0),
                        uint256(0),
                        uint256(0),
                        address(0),
                        address(0),
                        nonce
                    )
                );
            bytes32 digest = keccak256(abi.encodePacked(hex"1901", domainSeparator, structHash));

            (uint8 v0, bytes32 r0, bytes32 s0) = vm.sign(pk0, digest);
            (uint8 v1, bytes32 r1, bytes32 s1) = vm.sign(pk1, digest);
            bytes memory signatures = abi.encodePacked(r0, s0, v0, r1, s1, v1);

            bool ok = ISafeW(SAFE).execTransaction(REGISTRY, 0, CALLS[i], 0, 0, 0, 0, address(0), address(0), signatures);
            require(ok, "execTransaction failed");
            console.log("Safe call", i, "executed; registry pendingEth:", IRegistryFees(REGISTRY).pendingWithdrawals(SAFE));
            console.log("  registry pendingToken:", IRegistryFees(REGISTRY).pendingTokenWithdrawals(SAFE));
        }
        vm.stopBroadcast();
    }

    /// @dev .env-ключи хранятся без 0x-префикса — нормализуем и парсим.
    function _key(string memory name) internal view returns (uint256 pk) {
        string memory s = vm.envString(name);
        if (bytes(s).length < 2 || (bytes(s)[0] != "0" || bytes(s)[1] != "x")) {
            s = string.concat("0x", s);
        }
        bytes memory b = vm.parseBytes(s);
        require(b.length == 32, "key must be 32 bytes");
        for (uint256 i = 0; i < 32; i++) {
            pk = (pk << 8) | uint8(b[i]);
        }
    }
}
