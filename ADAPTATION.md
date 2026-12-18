# Launch adaptation

Contracts-only launch on Ethereum Sepolia (chain id 11155111): three ordered deployments, with no
token, pool or distributor.

| # | Contract | Constructor arguments |
|---|---|---|
| 1 | `ModelRegistry` | none |
| 2 | `SecurityStaking` | `initialOwner` = `$owner`, `initialTreasury` = `$owner`, `modelRegistry_` = `$contract:ModelRegistry` |
| 3 | `AgentReputationAdapter` | `modelRegistry_` = `$contract:ModelRegistry` |

All arguments are static addresses, the constructors are nonpayable and make no external call, and
none reads `msg.sender` or `tx.origin`. The stablecoins and the dispute resolver are the owner's to set
after the launch (docs/DEPLOY.md, section 6).

## Source changes

| File | Change | Required by |
|---|---|---|
| `src/SecurityStaking.sol` | Removed the constructor line that reverted with `ModelRegistryInvalid` when the registry address has no code | Launch rule: constructors run on an empty chain. Audit finding d7e2523f |
| `src/AgentReputationAdapter.sol` | Same line removed | Same rule. Audit finding fe61a801 |
| `src/interfaces/ISecurityStaking.sol`, `src/interfaces/IAgentReputationAdapter.sol` | Comments only. `ModelRegistryInvalid` stays declared, so the ABIs do not change; it is no longer raised | Follows from the above |
| `src/SecurityStaking.sol`, `src/AgentReputationAdapter.sol` and 15 test files | `forge fmt`, layout only | `forge fmt --check` failed, as the brief says |

The removed check is covered by the first use. `stake`, `stakeWithTerms`, `fundBounty`, `attest` and
`submitBenchmark` each call `commitExists` on the registry before any token moves or anything is
recorded, and that call reverts (with empty data) while the address has no code. Nothing else
changed in the first round. The independent review that followed reported defects that reproduced;
their fixes change behaviour and are listed under "Review findings" below. The four owner operations
and their bounds, the 70/20/10 slash split, the bond and the N-of-M verdict rules are as on the
trunk, and so are `foundry.toml`, `remappings.txt` and `lib/`.

## Tests

Rewritten, because they asserted the constructor revert. They keep its meaning, that a registry
without code can never take a stake or a record:

| File | Before | Now |
|---|---|---|
| `test/staking/SecurityStaking.t.sol` | `test_Constructor_RevertsOnRegistryWithoutCode` | `test_Constructor_RegistryWithoutCodeCanNeverTakeAToken` |
| `test/adapter/AgentReputationAdapter.t.sol` | `test_ConstructorRevertsOnNonContract` | `test_RegistryWithoutCodeCanNeverRecordAnything` |
| `test/deploy/Deploy.t.sol` | `test_constructor_staking_registryWithoutCode` | `test_constructor_staking_registryNotDeployedYet` |
| `test/deploy/Deploy.t.sol` | `test_constructor_adapter_registryWithoutCode` | `test_constructor_adapter_registryNotDeployedYet` |
| `test/deploy/Deploy.t.sol` | `testFuzz_constructor_registryMustHaveCode` | `testFuzz_firstUse_registryMustHaveCode` |
| `test/deploy/Deploy.t.sol` | `test_constructor_orderMatters_registryMustExistFirst` | `test_firstUse_orderMatters_registryMustExistFirst` |

Added: `test_factoryLaunch_ownerIsTheInitialTreasury` (this launch's arguments) and the three
`test_Residual_*` tests named below. The suite had 435 tests after the first round (431 on the
trunk) and has 450 after the review fixes.

## Audit findings

| Finding | Reproduced | Outcome |
|---|---|---|
| d7e2523f, staking constructor needs the registry's code | yes | Fixed, see above |
| fe61a801, adapter constructor needs the registry's code | yes | Fixed, see above |
| 08fb0da9, the treasury can hold a position open for gas only | yes | Code kept, now documented and tested |
| fa1b7102, a rated agent's owner can block benchmarks by approving the adapter | yes, with the project's mocks | Code kept, now documented and tested |
| 31c1d50b, the same owner can block one attester by approving it | yes, with the project's mocks | Code kept, now documented and tested |
| f02f61df, the release evidence was made by a compiler the launch may not use | yes | Evidence regenerated, see below |
| 75a9543e, coverage note | not a defect | Nothing to change |

### Why three reproduced findings keep their code

The brief says the commit-reveal challenge with its bond stays as the trunk has it, and "Change no
behaviour otherwise". The audit itself leaves each of the three to the requester. Each one is now
stated in docs/SPEC.md section 9 (and 4.2 or 5.4) and in the README, and pinned by a test, so the
choice is visible and a later change would be noticed. What a code change would take:

- **08fb0da9** (`test_Residual_SnapshottedTreasuryCanHoldAPositionOpenForGasOnly`). Refusing the
  treasury as challenger does not help, since it can fund a second address. The forfeited bond would
  have to go somewhere else, for example stay uncredited, which changes the economics. The treasury
  can delay an auditor this way, not take its stake. **In this launch `$owner` is the first
  treasury.** Without a code change the owner can limit this by calling `setTreasury` with a neutral
  address before staking opens; positions opened earlier keep the old treasury.
- **fa1b7102** (`test_Residual_SubjectOwnerApprovingTheAdapterBlocksBenchmarks`). The adapter would
  have to keep a benchmark that the reputation registry refused, which changes what a recorded
  benchmark and `FeedbackNotRecorded` mean.
- **31c1d50b** (`test_Residual_SubjectOwnerApprovingAnAttesterBlocksThatAttesterOnly`).
  `SelfBenchmark` would have to ignore ERC-721 approvals, which lets an approved operator of an agent
  rate it and contradicts SPEC 5.4.

`AgentReputationAdapter` is immutable: changing either of the last two later means a new deployment.

### Compiler and release evidence (f02f61df)

`foundry.toml` pins no compiler and is not to be changed here. `abi/`, `docs/release/`,
`docs/gas-report.md` and `docs/coverage.md` are regenerated with `script/release/generate.sh` from
the tree as submitted, with solc 0.8.38, the version forge selects on the machine that built this
revision (the first round's machine selected 0.8.28). README.md and docs/DEPLOY.md name that
version. If the launch is built with another one, its bytecode hashes will differ: README,
"Preparing the Sepolia deployment", step 5, says how to regenerate and compare.

## Review findings

An independent reviewer reopened the accepted first round with seven findings. Each was run against
the starting tree first; all seven reproduced. Tests: `test/staking/SecurityStakingReview.t.sol`
unless another file is named.

| Finding | What was wrong | Change | Files | Tests |
|---|---|---|---|---|
| 3a8493f9 (medium) | `fundBounty` took tokens while no stake could open. With a stablecoin listed and no resolver (the documented bring-up order), or after the resolver became unusable, a bounty was parked for a staker that could not come; after `renounceOwnership` it was locked for good | While the pool has no live stake, `fundBounty` makes the resolver checks of `stake` and reverts with the same errors (`ResolverNotSet`, `ResolverInvalid`, `PanelSizeOutOfRange`, `PanelInvalid`, `ThresholdOutOfRange`). A bounty for a pool with live stake is owed to those positions at once and is accepted as before | `src/SecurityStaking.sol`, `src/interfaces/ISecurityStaking.sol` | `test_FundBounty_*` (4); `test_Residual_renouncingBeforeConfigurationBricksOnlyNewStakes` now also asserts it; the reviewer's proof passes |
| eb7ad14a (medium) | After an expired or rejected challenge the window resumed with only the time left when the challenge was committed. A second address of the auditor committing one second before the deadline left one second: the whistleblower was shut out and the auditor released its full stake for one bond | A reopened window is `max(old deadline + time the challenge was live, now + MIN_REOPENED_WINDOW)`. `MIN_REOPENED_WINDOW` = 1 day, a named constant in `ModelHubSpec`, chosen equal to the shortest challenge period the owner can set. With more than a day left nothing changes | `src/SecurityStaking.sol` (`_reopen`), `src/interfaces/ModelHubSpec.sol` | `test_Reopen_*` (3), `testFuzz_Reopen_*` |
| ef60d214 (low) | `commitChallenge` accepted a commitment computed for an earlier round; it could never be revealed and the bond was forfeited | Added `commitChallengeInRound(positionId, commitment, round)`, which reverts with `ChallengeRoundChanged(expected, actual)` before the bond is taken. `commitChallenge` keeps its signature and behaviour, in the way `stakeWithTerms` was added beside `stake` | `src/SecurityStaking.sol`, `src/interfaces/ISecurityStaking.sol` | `test_CommitInRound_*` (2), `test_Residual_UnpinnedCommitChallengeAcceptsAStaleCommitment` |
| d95a2638 (low) | The staking contract could be a treasury, a resolver's fee recipient or a named whistleblower. `withdrawFor(staking, token)` then zeroed the credit and transferred to itself: the tokens stayed with no owner | `PayeeIsThisContract` in the constructor, `setTreasury` and `resolveDisputeWithAward`; `ResolverInvalid` when the resolver's fee recipient is the staking contract | `src/SecurityStaking.sol`, `src/interfaces/ISecurityStaking.sol` | `test_Payee_*` (3) |
| f8109b39 (low) | `SelfBenchmark` looked at the caller's authority over the subject only: an operator approved on agent A alone could benchmark agent B of the same owner | `submitBenchmark` also reverts with `SelfBenchmark` when both agents have the same `ownerOf` | `src/AgentReputationAdapter.sol`, `src/interfaces/IAgentReputationAdapter.sol` (comment) | `test_SelfBenchmark_OperatorOfOneAgentCannotRateItsOwnersOtherAgent` in `test/adapter/AgentReputationAdapterSecurity.t.sol` |
| 573bce79 (info) | Two comments still said the registry must have code at construction | Comments corrected. `ModelRegistryInvalid` stays declared and unraised, as its own comment and SPEC 4 and 5 say: removing it would change two ABIs for no behaviour | `src/interfaces/ISecurityStaking.sol`, `script/deploy/Deploy.s.sol` | none (comments) |
| 4ba6ab0e (low) | The gas report listed `owner`, `pause`, `setTreasury` and similar rows under the two ownerless contracts, and the evidence was older than the test tree | The rows are forge's: tests that prove the absence of those functions call them and expect the revert, and forge lists reverted calls by selector name. `script/release/lib.sh` now keeps only rows of the contract's own ABI, and all evidence was regenerated from the submitted tree (24 suites, 450 tests); `script/release/check.sh` passes | `script/release/lib.sh`, `docs/gas-report.md`, `docs/release/**`, `docs/coverage.md` | `sh script/release/check.sh` |

Existing tests changed because they pinned the old behaviour, each with a comment:
`test_FrontRun_copiedCommitmentIsWorthlessAndCostsTheBond` and
`testFuzz_Time_rejectedChallengeMovesDeadlineExactly` (the one-day minimum),
`test/invariant/handlers/HubStakingHandler.sol` (its model of `_reopen`), and
`test_run_revertsWhenOwnerOrTreasuryIsAProjectContract` (the staking contract as its own treasury
is now refused by the constructor before the script's check).

ABI: `abi/SecurityStaking.json` gains `commitChallengeInRound`, `ChallengeRoundChanged` and
`PayeeIsThisContract`; nothing was removed or changed. The other two ABI files are unchanged.
`SecurityStaking` runtime is 20,933 bytes (limit 24,576).

What these fixes do not do, stated in docs/SPEC.md section 9:

- A parked bounty can still be stranded later, if the pool's stakers all leave or the resolver
  becomes unusable after the funding and nobody ever stakes on that commit and token again. Closing
  that needs a refund path, which the specification rules out ("not refundable", no sweep).
- An address that keeps committing in every reopened window still holds the slot, at one bond per
  round (nothing for the snapshotted treasury, finding 08fb0da9, unchanged). It cannot release
  meanwhile, and a whistleblower has a day after every round to commit first.
- Plain `commitChallenge` still accepts a stale commitment; challengers are told to use the pinned
  call.
- One person with two owner addresses still passes `SelfBenchmark`.

## Documentation changes

- `docs/SPEC.md` (sections 4, 4.1, 4.2, 4.4, 4.5, 4.6, 4.7, 5, 5.4, 7, 9), `docs/audit/staking.md`,
  `docs/audit/adapter.md`, `docs/audit/integration.md` (INT-R2, INT-R3): the constructor change, the
  three limits above and the review fixes.
- `docs/DEPLOY.md`, `README.md`: `$owner` as initial treasury, the constructor change, the compiler and
  figures of the regenerated build (the `SecurityStaking` row in docs/DEPLOY.md was already stale).

## Deliverables

| Item | Where |
|---|---|
| ABI JSON | `abi/ModelRegistry.json`, `abi/SecurityStaking.json`, `abi/AgentReputationAdapter.json` |
| Gas report | `docs/gas-report.md`; the three creations sum to 8,825,997 gas |
| Compiler and settings | solc 0.8.38+commit.1835d247, optimizer on with 200 runs, EVM `cancun`, `via_ir` off, `bytecode_hash = "none"`; `docs/release/manifest.json` |
| Addresses, deployment transactions, source verification status, deployed commit | **Pending.** They exist only once the launch has run; nothing has been deployed |
