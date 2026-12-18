# Model hub contracts (Sepolia)

Three Solidity contracts for a non-KYC AI model hub, built with Foundry and OpenZeppelin
Contracts v5 for **Ethereum Sepolia only** (chain id 11155111).

| Contract | What it is | Admin surface |
|---|---|---|
| `ModelRegistry` | Permissionless model repositories with on-chain lineage and append-only commits | None: ownerless and immutable |
| `SecurityStaking` | Auditors stake stablecoins on a commit; challenges, slashing and bounties | `Ownable2Step`, four bounded operations, renounceable |
| `AgentReputationAdapter` | ERC-8004 attestations and benchmark records bound to registry commits | None: ownerless and immutable |

**Deployment status: not deployed.** Nothing has been broadcast. Addresses, transactions and
explorer verification do not exist yet; they are produced by the imd.fun Contracts Launcher child
launch and are recorded as `pending` in `docs/release/manifest.json`.

## Layout

```
src/ModelRegistry.sol              deployable 1
src/SecurityStaking.sol            deployable 2
src/AgentReputationAdapter.sol     deployable 3
src/interfaces/ModelHubSpec.sol    internal library: constants, type hashes, pure rules (inlined)
src/staking/BountyPool.sol         internal library: bounty accounting (inlined)
src/interfaces/I*.sol              ABIs of the three contracts, the dispute oracle and ERC-8004
script/deploy/Deploy.s.sol         launch rehearsal and read-only post-launch check
script/release/                    release evidence generator and gate
test/                              unit, fuzz, invariant, integration, deployment and spec tests
abi/                               ABI JSON of the three deployables, from the compiler output
docs/SPEC.md                       the shared ABI and behaviour specification
docs/DEPLOY.md                     launch procedure
docs/audit/                        review reports
docs/gas-report.md, docs/coverage.md, docs/release/   release evidence
lib/                               vendored OpenZeppelin v5.7.0 and forge-std v1.18.0 (lib/VERSIONS.md)
```

Dependencies are committed as plain files. There are no git submodules and `forge install` is not
needed; everything below runs offline.

## Design

The full specification is `docs/SPEC.md`. In short:

**Common.** Nothing is upgradeable, pausable or self-destructible. Signatures use EIP-712 (version
`"1"`) through OpenZeppelin `SignatureChecker`: ECDSA for plain accounts, ERC-1271 for accounts
with code, with no assumption about signature length, so smart wallets with other signature
schemes (including post-quantum ones) work without a contract change.

**ModelRegistry** (EIP-712 name `ModelRegistry`)
- `createRepo(slug, baseRepoId, relation)`: slugs are first come, first served, 3 to 96 bytes of
  `a-z 0-9 - _ . /`; `repoId = keccak256(bytes(slug))`.
- Lineage relation is one of `BASE, FINETUNE, QUANTIZED, ADAPTER, MERGE`, fixed at creation; the
  model tree is a forest.
- Commits are linear and append-only: commit hash, parent hash, `manifestCID` (1 to 128 bytes),
  timestamp and `changelogURI` (0 to 256 bytes). The commit hash binds chain, registry, repo,
  parent and index.
- Two roles per repo: a cold `REPO_OWNER` (two-step transfer) and an optional hot
  `REPO_MAINTAINER` that can only push. `pushCommitBySig` is relayable and binds a per-repo
  nonce, a deadline and the role epoch; `invalidateNonce` voids outstanding signatures.
- No owner, admin, pause, delete, blacklist or fee. Page views are capped at 100 entries.

**SecurityStaking** (EIP-712 name `SecurityStaking`; `Ownable2Step`, `ReentrancyGuard`, `SafeERC20`)
- Auditors stake a supported stablecoin on a commit hash and earn bounties funded for that commit.
- Challenges are commit-reveal with a bond of 10% of the stake. A slashed stake is split 70% to
  the whistleblower, 20% to the treasury and 10% to the dispute fee recipient.
- Disputes are decided by an N-of-M panel read from an external resolver (`IDisputeResolver`),
  signing EIP-712 verdicts, with `2N > M` and at most 16 seats. The auditor of the position cannot
  judge it and duplicate signers are rejected. If the oracle stays silent, `exitOracleTimeout`
  refunds everyone.
- The owner has exactly four operations: `setTreasury`, `addSupportedStablecoin` (append-only),
  `setDisputeResolver(resolver, threshold)` and `tuneEconomicParams` (`minStake` at least 10e6,
  `challengePeriod` 1 to 14 days, fee at most 1500 bps). There is no freeze, delist, ban, pause,
  sweep or rescue. Open positions keep the terms they were opened under; `stakeWithTerms` pins
  them. The treasury can never be the staking contract itself.
- `fundBounty` takes a bounty for a commit nobody is staked on only while a stake can be opened, so
  an unconfigured contract holds no token.
- A challenge window that resumes after an expired or rejected challenge is open for at least
  `MIN_REOPENED_WINDOW` = 1 day (a named constant in `src/interfaces/ModelHubSpec.sol`, chosen equal
  to the shortest challenge period the owner can set). `commitChallengeInRound` refuses a commitment
  computed for an earlier round before the bond is taken; challengers should use it.
- Payouts are pull credits. Fee-on-transfer tokens are refused.

**AgentReputationAdapter**
- `attest` requires authority over the ERC-8004 agent (owner, approved, operator or agent wallet).
- `submitBenchmark` makes a real `giveFeedback` call on the ERC-8004 reputation registry and
  rejects self-benchmarks: the same agent id, a caller with authority over the subject, or two
  agents with the same owner.
- ERC-8004 registries are passed in by the caller and act as a namespace only; consumers must
  filter by the registry they trust. Records are append-only.

## Build and test

Requires Foundry. `foundry.toml` does not pin the compiler, so pass it on the command line. The
release evidence in this repository was produced with **solc 0.8.38+commit.1835d247**:

```sh
forge build --offline --use 0.8.38
forge test --offline --use 0.8.38                 # full suite
forge test --offline --use 0.8.38 --gas-report    # with the gas tables
forge coverage --offline --use 0.8.38 --report summary
forge build --offline --use 0.8.38 --sizes

# one area at a time
forge test --offline --match-path 'test/registry/*.t.sol'
forge test --offline --match-path 'test/staking/*.t.sol'
forge test --offline --match-path 'test/adapter/*.t.sol'
forge test --offline --match-path 'test/integration/*.t.sol'
forge test --offline --match-path 'test/invariant/*'
forge test --offline --match-path 'test/deploy/*.t.sol'

# deeper invariant campaign
FOUNDRY_INVARIANT_RUNS=96 FOUNDRY_INVARIANT_DEPTH=128 forge test --offline --match-path 'test/invariant/*'
```

Build settings (from `foundry.toml`, confirmed against the compiler metadata): optimizer on with
200 runs, EVM version `cancun`, `via_ir` off, `bytecode_hash = "none"`. Fuzz tests run 256 times
with a fixed seed; invariant campaigns run 32 times at depth 64.

## Release evidence and gate

```sh
sh script/release/check.sh       # verify: exits 0 only if everything below holds
sh script/release/generate.sh    # regenerate the evidence after any source or test change
```

`check.sh` is offline and fail-closed. It compiles from scratch in a temporary directory with the
compiler recorded in the manifest, runs the full suite with a gas report, runs it again
instrumented for coverage, and then:

- requires the three contracts, the review reports and passing tests in every test area, with
  fuzz, invariant, ERC-1271, lineage, cap and anti-collusion tests present, none failed or skipped;
- requires strictly more than 95% line **and** branch coverage for every production file
  (the three contracts and the two inlined libraries) and for the combined scope, counted from
  the raw `lcov` records; a missing record or a zero denominator fails;
- checks code size against EIP-170 and EIP-3860;
- regenerates every evidence file and compares it with the committed one, so evidence that no
  longer matches the sources fails the gate.

If the recorded compiler is not installed for offline use, the gate does not download it. It
measures with the compiler forge resolves offline and says so: everything that does not depend on
the compiler version (ABIs, source, test, dependency, configuration and audit digests, test results,
coverage records, the set of measured functions) is still compared exactly and every gate still
applies to the fresh measurement, while the recorded metadata, bytecode hashes, code sizes and
deployment gas are reported as **not re-verified on this machine**. The launcher must compile
with the recorded compiler; reproduce those figures with `--use` on a machine that has it.

It prints the measured counts and percentages, test, fuzz and invariant results, code sizes, gas
per function, review status and deployment readiness. It ignores `FOUNDRY_*` environment
overrides and writes nothing to the repository.

| Evidence | Path | Compared by the gate |
|---|---|---|
| ABI of `ModelRegistry` | `abi/ModelRegistry.json` | exactly (whitespace-insensitive) |
| ABI of `SecurityStaking` | `abi/SecurityStaking.json` | exactly (whitespace-insensitive) |
| ABI of `AgentReputationAdapter` | `abi/AgentReputationAdapter.json` | exactly (whitespace-insensitive) |
| Release manifest | `docs/release/manifest.json` | exactly, apart from the forge version line |
| solc metadata per contract | `docs/release/metadata/*.json` | exactly (whitespace-insensitive) |
| Coverage report | `docs/coverage.md`, `docs/release/coverage/summary.tsv` | exactly |
| Raw coverage tracefile | `docs/release/coverage/production.lcov` | covered lines, branches and functions |
| Gas report | `docs/gas-report.md`, `docs/release/gas/*` | see below |
| Per-suite test results | `docs/release/tests/suites.tsv` | exactly |

The manifest records the solc version, the build settings, a sha256 for every production file,
digests of the test, script and dependency trees and of `foundry.toml` and `remappings.txt`, and
for each contract the keccak256 and size of its creation and runtime code. The solc metadata
files additionally carry the keccak256 of every source file the compiler read. Together they let
the launcher reproduce the exact compilation without changing configuration.

Gas figures are not all reproducible to the unit, and the gate treats them accordingly:
deployment size and the set of measured functions are compared exactly; deployment gas within
0.1% (it depends on constructor calldata); min, avg, median, max and call counts include the
invariant campaigns, which pick different call sequences on each run, so the committed tables are
a sample and the gate prints its own fresh figures.

## Reviews

| Report | Scope |
|---|---|
| [docs/audit/registry.md](docs/audit/registry.md) | `ModelRegistry` |
| [docs/audit/staking.md](docs/audit/staking.md) | `SecurityStaking` |
| [docs/audit/adapter.md](docs/audit/adapter.md) | `AgentReputationAdapter` |
| [docs/audit/invariants.md](docs/audit/invariants.md) | Cross-contract invariants |
| [docs/audit/integration.md](docs/audit/integration.md) | End-to-end and anti-collusion scenarios |
| [docs/audit/remediation.md](docs/audit/remediation.md) | Final status of every finding |

`docs/audit/remediation.md` reports no unresolved critical, high or medium finding. Accepted
low and informational items are listed there with their reasons, among them: lineage edges are
unilateral claims, slugs can be squatted, a silent oracle lets a challenger push an auditor out
without its bounty, and a self-challenge cannot be detected on chain.

These reviews were written by the same pipeline that wrote the code. **They are not an
independent audit**, and every dispute resolver and ERC-8004 registry in the tests is a mock.

An audit of the code as imported for the launch later reported three limits these reviews missed. They
follow from the specified design and were kept, because the launch brief asks for no change of
behaviour; docs/SPEC.md section 9 states them in full:

- the treasury a position snapshotted can hold that position open indefinitely for gas only. The
  launch owner is the first treasury: move it with `setTreasury` before staking opens if auditors
  should not have to trust the owner for this;
- the owner of a rated agent can block all benchmarks about it by approving the adapter as its
  ERC-721 operator, so a missing low score is not evidence;
- the same owner can block one chosen attester by approving that attester.

An independent review of the launch adaptation then reported six more findings. Five changed code
(the bounty rule, the one-day minimum of a reopened window, `commitChallengeInRound`, the contract
as its own payee, same-owner benchmarks) and one the release evidence;
[ADAPTATION.md](ADAPTATION.md), "Review findings", lists each with its tests.

The release review, when it lands, is `docs/audit/release.md` and `docs/release/review.json`.

## Preparing the Sepolia deployment

The procedure is `docs/DEPLOY.md`; this is the outline. The launch path is the imd.fun Contracts
Launcher, from trunk, three deployments, all or nothing. Broadcasting with the script is not the
launch path.

1. Run `sh script/release/check.sh` and confirm it exits 0.
2. The owner and the initial treasury of `SecurityStaking` are both the launch owner (`$owner`). The
   repository names no address and has no default.
3. Rehearse offline, with no broadcast:

   ```sh
   forge script script/deploy/Deploy.s.sol --offline --use 0.8.38 --chain 11155111 \
     --sig "run(address,address)" "$OWNER" "$TREASURY"
   ```

   The script reads no environment variable, refuses any chain other than 11155111, and rejects a
   zero owner or treasury.
4. Launch in this order:
   1. `ModelRegistry()`
   2. `SecurityStaking(initialOwner, initialTreasury, modelRegistry)`
   3. `AgentReputationAdapter(modelRegistry)`
5. After the launch, run the read-only `check(...)` entry point of the deploy script against the
   new addresses and verify the sources on the explorer with compiler
   `0.8.38+commit.1835d247`, 200 optimizer runs and EVM version `cancun` (commands in
   `docs/DEPLOY.md`). The launched creation code must hash to the `creationCodeKeccak256` values in
   `docs/release/manifest.json`. `foundry.toml` does not pin the compiler: if the launch was built with
   another version, read it from the launch's artifacts, run
   `sh script/release/generate.sh <version>` on the launched commit, compare with those values and
   verify with that version. The behaviour is the same, the bytecode is not.
6. Owner configuration, in this order. Staking reverts until the first two are done:
   1. `addSupportedStablecoin(token)` for each stablecoin (6 to 18 decimals, permanent, at most 32)
   2. `setDisputeResolver(resolver, threshold)`
   3. optionally `tuneEconomicParams` and `setTreasury`

   Do not call `renounceOwnership()` before steps 1 and 2: it is final and would leave staking
   unusable. Until step 2 `fundBounty` reverts as well, so no token can be stranded in between.
7. Record the addresses, transaction hashes and verification links. Until then they stay `pending`.

`docs/DEPLOY.md` names the same compiler and the same figures. What changed in the code for this
launch, and why, is in [ADAPTATION.md](ADAPTATION.md).
