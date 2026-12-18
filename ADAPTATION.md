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
recorded, and that call reverts (with empty data) while the address has no code. No other behaviour
changed: owner operations, challenge, slash split and verdicts are as they were on the trunk, and so
are `foundry.toml`, `remappings.txt` and `lib/`.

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
`test_Residual_*` tests named below. The suite has 435 tests (431 before).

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
`docs/gas-report.md` and `docs/coverage.md` were regenerated with `script/release/generate.sh 0.8.28`,
the version forge selects on the build machine, and README.md and docs/DEPLOY.md name that version.
If the launch is built with another one, its bytecode hashes will differ: README, "Preparing the
Sepolia deployment", step 5, says how to regenerate and compare. The three ABI files did not change.

## Documentation changes

- `docs/SPEC.md` (sections 4, 4.2, 4.4, 4.5, 5, 5.4, 7, 9), `docs/audit/staking.md`,
  `docs/audit/adapter.md`: the constructor change and the three limits above.
- `docs/DEPLOY.md`, `README.md`: `$owner` as initial treasury, the constructor change, the compiler and
  figures of the regenerated build (the `SecurityStaking` row in docs/DEPLOY.md was already stale).

## Deliverables

| Item | Where |
|---|---|
| ABI JSON | `abi/ModelRegistry.json`, `abi/SecurityStaking.json`, `abi/AgentReputationAdapter.json` |
| Gas report | `docs/gas-report.md`; the three creations sum to 8,665,474 gas |
| Compiler and settings | solc 0.8.28+commit.7893614a, optimizer on with 200 runs, EVM `cancun`, `via_ir` off, `bytecode_hash = "none"`; `docs/release/manifest.json` |
| Addresses, deployment transactions, source verification status, deployed commit | **Pending.** They exist only once the launch has run; nothing has been deployed |
