## Foundry

**Foundry is a blazing fast, portable and modular toolkit for Ethereum application development written in Rust.**

Foundry consists of:

- **Forge**: Ethereum testing framework (like Truffle, Hardhat and DappTools).
- **Cast**: Swiss army knife for interacting with EVM smart contracts, sending transactions and getting chain data.
- **Anvil**: Local Ethereum node, akin to Ganache, Hardhat Network.
- **Chisel**: Fast, utilitarian, and verbose solidity REPL.

## Documentation

https://book.getfoundry.sh/

## Usage

### Build

```shell
$ forge build
```

### Test

```shell
$ forge test
```

### Format

```shell
$ forge fmt
```

### Gas Snapshots

```shell
$ forge snapshot
```

### Anvil

```shell
$ anvil
```

### Deploy

```shell
$ forge script script/Counter.s.sol:CounterScript --rpc-url <your_rpc_url> --private-key <your_private_key>
```

### Cast

```shell
$ cast <subcommand>
```

### Help

```shell
$ forge --help
$ anvil --help
$ cast --help
```
## Токен WORK — токеномика и ограничения

**Контракт:** WorkToken (WORK) — `0xBdeFd0f957d2530E4ba733E1cAB0183a44d748de` (Sepolia)
**Стандарт:** ERC-20, OpenZeppelin v5.x, Solidity `0.8.24`.

### `MAX_SUPPLY` — это лимит текущего предложения, а не кумулятивной эмиссии

`MAX_SUPPLY = 100 000 000 WORK` ограничивает **текущее предложение в обращении** (`totalSupply() <= cap()`), а не суммарную эмиссию за всё время жизни токена. Поскольку `burn()` уменьшает `totalSupply()`, держатель `MINTER_ROLE` может впоследствии выпустить объём, равный сожжённому.

Это **осознанное решение токеномики**: `burn` используется как дефляционный механизм, а не как жёсткий «выключатель» эмиссии. Если в будущем потребуется жёсткий лимит кумулятивной эмиссии, в V7 будет добавлен `totalMinted` с проверкой `totalMinted + amount <= MAX_SUPPLY` (см. Roadmap).

### Управление правами

- `DEFAULT_ADMIN_ROLE` передаётся на мультисиг (Safe), `MINTER_ROLE` у деплоера отзывается после выдачи роли контракту `WorkRegistryV6.6`.
- В V7 — `AccessControlDefaultAdminRules` + timelock (двухэтапная передача прав, защита от потери единственного админа).
- `ERC20Permit` (EIP-2612) — в бэклоге V7 (UX: один `permit` вместо `approve` + действие).
