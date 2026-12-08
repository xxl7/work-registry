// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Script, console} from "forge-std/Script.sol";

interface ISafe {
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

interface IRegistryRep {
    function executeRepGrant(address user) external;
    function rep(address user) external view returns (uint256);
}

/// @dev Исполнение queued executeRepGrant через Safe 2-of-3, подписи собираются
///      скриптом (vm.sign, EIP-712 схема Safe v1.3+/1.5). Подписанты:
///      AUTHOR_PK (0x3963, owner) и PRIVATE_KEY (0x5735, owner, он же executor
///      — платит газ). Порядок подписей — по возрастанию адреса подписанта.
///      Broadcast ТОЛЬКО с --slow (EIP-7702 аккаунты не терпят параллель).
contract SafeExecuteRepGrants is Script {
    address constant SAFE = 0x4C6E76a56051a2E10a3aA008D98bcf53908A354a;
    address constant REGISTRY = 0x4E60ac7b35BF6367fdd676Ca23895070568aD0B1;
    uint256 constant CHAIN_ID = 11155111;

    bytes32 constant DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(uint256 chainId,address verifyingContract)");
    bytes32 constant SAFE_TYPEHASH =
        keccak256(
            "SafeTx(address to,uint256 value,bytes data,uint8 operation,uint256 safeTxGas,uint256 baseGas,uint256 gasPrice,address gasToken,address refundReceiver,uint256 nonce)"
        );

    // Цели: JUROR1-3 (queueRepGrant(100) исполнены в Safe 06.12, зрелые)
    address constant JUROR1 = 0x3E25f7C7D3b55a95D54d7Ae8fec035F07ed0A029;
    address constant JUROR2 = 0x96d50e48378FC7108813B517936c5757A7D48e9b;
    address constant JUROR3 = 0xF272e572d7299eaDa429997a24B9b1a0076E96E4;

    function run() external {
        uint256 pk1 = _key("PRIVATE_KEY"); // 0x5735 (owner, executor)
        uint256 pk0 = _key("AUTHOR_PK"); // 0x3963 (owner)
        require(vm.addr(pk0) < vm.addr(pk1), "signers must be sorted ascending");

        address[3] memory targets = [JUROR1, JUROR2, JUROR3];

        vm.startBroadcast(pk1);
        for (uint256 i = 0; i < targets.length; i++) {
            address user = targets[i];
            bytes memory data = abi.encodeCall(IRegistryRep.executeRepGrant, (user));
            uint256 nonce = ISafe(SAFE).nonce();
            bytes32 domainSeparator = keccak256(abi.encode(DOMAIN_TYPEHASH, CHAIN_ID, SAFE));
            bytes32 structHash =
                keccak256(
                    abi.encode(
                        SAFE_TYPEHASH,
                        REGISTRY,
                        uint256(0),
                        keccak256(data),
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

            ISafe(SAFE).execTransaction(REGISTRY, 0, data, 0, 0, 0, 0, address(0), address(0), signatures);
            console.log("executeRepGrant done:", user, "rep:", IRegistryRep(REGISTRY).rep(user));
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
