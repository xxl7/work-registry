# WorkRegistry
## Live Demo & Giveth

- **Live site:** https://work-registry.vhvstas.workers.dev/
- **Giveth:** https://giveth.io/project/workregistry-honest-tribution-validation-public-go
- **Repo:** https://github.com/xxl7/work-registry

Support the public good on Giveth: https://giveth.io/project/workregistry-honest-contribution-validation-public-go
**WorkRegistry — Public Good for honest contribution validation with Commit-Reveal and economic arbitration.**

A permissionless on-chain registry where work is validated by independent validators and, on dispute, by a randomly selected jury — with escrowed rewards (no minting), commit-reveal voting, Chainlink VRF randomness, and an appeal ladder. Testnet-live on Ethereum Sepolia; mainnet gated behind an external audit.

- Docs: [`SECURITY.md`](SECURITY.md) (threat model S-1…S-17, mainnet gates) · [`NEXT_STEPS.md`](NEXT_STEPS.md) (campaign log with verified tx hashes)
- License: MIT

## Problem

Open-source contribution and DAO work lack an honest, tamper-resistant validation mechanism. Today the choices are: self-reporting (no accountability), a single maintainer's opinion (a single point of failure and a bribery target), or centralized gig platforms (opaque, off-chain, custodial).

Rewards make it worse: if payouts come from a mint, a colluding validator can inflate supply indefinitely; if payouts are manual, the operator can simply not pay. There is no public, verifiable record of *who validated what, and why*.

What is needed is a public good: a permissionless registry where rewards are pre-funded by the requester, validation requires independent quorum, disagreements are settled by a randomly drawn jury whose selection cannot be predicted or ground, and every decision — including who was paid and who was slashed — is an on-chain fact.

## Solution

WorkRegistry (V6.12, `src/WorkRegistryV6.sol` + `src/SeedVRFRegistry.sol`) implements that loop end-to-end:

- **Escrowed rewards, no minting.** A project owner deposits the full reward in WORK into escrow at registration (`registerProject` → `rewardEscrow`). Approvals draw from escrow; the registry never mints (`MINTER_ROLE` is not issued to the registry at all). `totalTokenObligations` (running-sum accounting) is checked by an on-chain solvency invariant: contract balance ≥ obligations, always.
- **Validator quorum.** Approval requires `VALIDATOR_QUORUM = 2` independent signatures; rejection needs one. Validators must hold reputation (`rep ≥ 100`), which is earned and can be slashed — reputation is the skin in the game, rewards are escrowed.
- **Commit-Reveal jury with VRF.** On dispute, a jury of 3 (5, then 7 on appeal) is drawn from the juror pool by **Chainlink VRF v2.5** (`SeedVRFRegistry`): the seed cannot be predicted by block producers, and jurors cannot know the jury composition before assignment. Votes are hash-committed for 48h, then revealed — no bandwagoning, no vote buying with certainty. Jurors post a 0.5 ETH stake; non-revealers and majority-losers are slashed.
- **Appeals.** The losing side may appeal (up to 2 rounds), raising a bigger jury with a fresh VRF seed — each instance multiplies the cost of bribing the jury.
- **Pull-only payouts.** ETH and WORK are paid via `pendingWithdrawals` / `pendingTokenWithdrawals` and explicit `withdraw()` / `withdrawToken()`; reentrancy-guarded, exact-amount checked (`_pullExact` / `_pushExact`), no `receive()`.

Deposit economics per dispute instance: `deposit = clamp(0.5% × reward, 0.01 ETH, 5 ETH)` split as 10% juror pool / 50% winner / 40% protocol (20% winner + 20% treasury on decided instances; full 40% to treasury plus burn on no-show/tie — the dispute is never free).

## Architecture

```mermaid
flowchart LR
    A[Project owner<br>registerProject + reward escrow] --> B[Author<br>submitWork + deposit]
    B --> C{Validators<br>quorum 2 = approve,<br>1 = reject}
    C -- approve 2/2 --> D[APPROVED_PENDING<br>escrow reserved]
    C -- reject --> E[REJECTED<br>24h dispute window]
    D --> F
    E --> F{Dispute opened<br>by author/owner}
    F --> G[ensureVrfSeed<br>Chainlink VRF v2.5]
    G --> H[assignJury<br>3/5/7 from pool,<br>eligibility-filtered]
    H --> I[commitVote x48h]
    I --> J[revealVote x24h]
    J --> K{resolveDispute<br>quorum 2+, majority}
    K -- author wins --> L[finalizeDispute<br>validator slashed,<br>reward released]
    K -- validator wins --> M[finalizeDispute<br>author slashed,<br>escrow returned]
    K -- tie / no-show --> N[dispute cancelled<br>no free dispute]
    L -. appeal 2x .-> H
    M -. appeal 2x .-> H
```

Lifecycle: **Project → Work → Validation (quorum) → Dispute → VRF → Jury → Commit/Reveal → Resolve → Finalize**, with appeal loops (3→5→7 jurors) between Resolve and Finalize.

## Live on Sepolia

| Contract | Address | Notes |
|---|---|---|
| **WorkRegistry (SeedVRFRegistry, V6.12)** | [`0xe75Db62982C5d1A708D7803D66d909bdCE87f033`](https://sepolia.etherscan.io/address/0xe75db62982c5d1a708d7803d66d909bdce87f033) | main registry, owner = Safe 2-of-3 |
| **WorkToken (WORK)** | [`0xAa6ADC0FCF31084D3aaC60E88B35287649844c01`](https://sepolia.etherscan.io/address/0xaa6adc0fcf31084d3aac60e88b35287649844c01) | capped ERC20, 100M max, no MINTER_ROLE issued |
| **Safe (2-of-3)** | [`0x4C6E76a56051a2E10a3aA008D98bcf53908A354a`](https://sepolia.etherscan.io/address/0x4c6e76a56051a2e10a3aa008d98bcf53908a354a) | controls the registry: rep grants, pause, fees |
| **VRF Subscription** | subId `114101360327175305765793752454323071225172603349128324532398262593015888325605` | coordinator [`0x9DdfaCa8…68B1B`](https://sepolia.etherscan.io/address/0x9ddafaca8183c41ad55329bdeed9f6a8d53168b1b), keyHash 500 gwei, funded (20 LINK + native) |
| Archive (V6.10.1, no VRF) | `0x755f709d…36528` | drained, owner EOA, not in use |
| Archive (VRF 400k) | `0x4E60ac7b…D0B1` | superseded by 1.5M-gas deployment |

Registry runtime size: 23,632 B (EIP-170 limit 24,576 B); base V6: 21,953 B.

## Security

Full threat model, accepted risks and mainnet gates: [`SECURITY.md`](SECURITY.md).

- **S-1 randomness** — blockhash on testnet (accepted, GATE for mainnet); **mitigated for mainnet** by `SeedVRFRegistry` (VRF v2.5, live-tested) with blockhash fallback if the subscription fails.
- **S-2 reward inflation** — eliminated by the escrow model (no mint, `totalTokenObligations` invariant).
- **S-3 jury bribery / appeals** — commit-reveal + 0.5 ETH stakes + VRF + appeal ladder; bribe cost computable on-chain (`disputeBreakeven`).
- **S-5 owner centralization** — 2-of-3 Safe; rep grants are time-locked (2 days) and queue-writable; pause is a Safe-consensus action.
- **S-9 weird tokens** — only the native WORK token; fee-on-transfer/rebasing rejected with exact-amount checks.
- **S-15 reentrancy/CEI, S-16 solvency** — `nonReentrant` everywhere, pull-only, ETH and token solvency invariants in the handler suite.
- **Static analysis:** Slither High/Critical — none. **Tests:** 123+ (unit/fuzz), plus a 100,000-call invariant suite (10 invariants incl. ETH/token solvency, locked-stake accounting, deactivation bounds) and a 4-mode escrow-shortfall fuzz.
- **Honest status:** no independent third-party audit yet — that is a hard mainnet gate (see below).

## Proof of Work — full live cycle on Sepolia

The complete economic loop was executed on-chain (Nov–Dec 2026), not in a fork. Selected transactions on the main registry `0xe75Db…f033`:

| Step | Tx |
|---|---|
| Validator rejects work | `0x90e74d508d21cd4237b50fa8048746ae8fe895d68bd3898364eeb72c870a481b` |
| Author opens dispute (0.01 ETH deposit) | `0xa7f7b85b034624a7cb13c868bfec7e85f8d8a7f9e86df3b5961f4e64b24209d6` |
| VRF request accepted by Chainlink coordinator | `0x6160d85ceb07d147517057bfbb6d8fdcfe134a67129467e864884aa8b9bcf10e` |
| Random word fulfilled in ~1 minute; jury assigned | `0x755b1b2efc50455b559601da136e4f398343f4efdfdbd476dcb0f1c3919f1581` |
| Commits ×3 | `0x5108f6f1…25ccb`, `0x3773a903…ef7894`, `0x1b444cd8…434eb75` |
| Reveals ×3 (3-0 for author) | `0x1bca31fb…12736f`, `0x1b9ab1fb…548b31`, `0xd8cfbaf9…9fcf6d8a` |
| `resolveDispute` → RESOLVED_PENDING_APPEAL | `0xafb962ea2eaa4d77d569ad1cc3ef39ffd948c945c4416cfb45f4c72793e10392` |
| `finalizeDispute` → RESOLVED_AUTHOR (terminal) | `0xced53ca8e7562620e41a440324ae656a51720332a23ecef63de8ad49ae80bd82` |

Outcome (matched the spec to the wei): author received 0.98 WORK reward (1 − 2% fee) + 0.008 ETH (deposit + accumulated pot); the rejecting validator's reputation was slashed 200 → 100; jury received jurorPool thirds; treasury received its cut; `burnedEth = 0`; ETH and token solvency invariants hold exactly (`balance 1.502 ETH = 1.5 juror stakes + 0.002 treasury fee; WORK 0.02 = obligations 0.02`).

Governance was exercised live through the Safe (rep grants, fee withdrawal) — all multisig, no owner-side unilateral actions.

## Mainnet gates

Per [`SECURITY.md §8`](SECURITY.md) — mainnet deploy is blocked until all of these pass:

1. **External audit (S-gate):** Code4rena / Sherlock / similar; all Critical/High fixed. *Currently the only hard blocker.*
2. **S-1 randomness:** solved — deploy `SeedVRFRegistry` (Chainlink VRF v2.5), verify coordinator/keyHash against live docs at deploy time.
3. **S-11 upgradeability:** deliberately **no proxy** for v1 (immutable; a custom UUPS would not fit EIP-170 budget). Migration runbook instead.
4. **Keys:** Safe ≥ 2-of-3 live and exercised; escalate to Timelock if parameter surface grows.
5. **Economy:** testnet-level constants (`MIN_REWARD = 1 ether`, `MIN_DEPOSIT = 0.0001 ETH`) are **NO-GO for mainnet** — must be re-parameterized; bribe threshold recomputed via `disputeBreakeven` for target rewards.

## Run it

```bash
forge install
forge test            # 123+ tests: unit/fuzz/invariants
forge build --sizes   # runtime size check vs EIP-170
forge test --match-contract JurySelectionAuditTest -vv  # on-chain audit repro
```

Deploy to Sepolia: `script/DeployVRF.s.sol` (registry + VRF wiring, subscription created separately — see `NEXT_STEPS.md` for the deployment-lesson checklist). Frontend: static `index.html` (MetaMask / Safe App provider).

The jury-selection audit test reproduces the on-chain did=3 jury from first principles (`keccak` Fisher–Yates over the VRF word) and locks the commit/reveal hash packing — added after a decode-artifact incident that was proven to be an ABI artifact, not a contract bug.

## Team

Solo engineer running a tight AI-assisted development loop: contract engineering, an adversarial test campaign (123+ tests, invariant suite, mutation checks), a live Sepolia deployment campaign, and a documented threat model — with every operational decision and incident recorded in the repo (`NEXT_STEPS.md`, `SECURITY.md`).

## License

MIT.
