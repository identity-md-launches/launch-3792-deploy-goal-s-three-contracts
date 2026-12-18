# SecurityStaking — adversarial review

Scope: `src/SecurityStaking.sol`, `src/staking/BountyPool.sol`, against `docs/SPEC.md` section 4 and
the pure rules in `src/interfaces/ModelHubSpec.sol` (read, not changed). Target chain: Ethereum
Sepolia. Toolchain: forge 1.9.0, solc 0.8.38, vendored OpenZeppelin v5.7.0, `via_ir = false`.

## Summary

| Id | Severity | Title | Status |
|---|---|---|---|
| SS-01 | Medium (high impact, privileged actor) | A setter or resolver change ordered in front of `stake` swaps the dispute panel under the staker | **Closed**: `stakeWithTerms` / `currentTermsHash` / `TermsChanged` are in `ISecurityStaking` and SPEC 4.4; plain `stake` kept as a documented caller choice (remediation) |
| SS-02 | Medium | A party that sits on the panel makes the quorum unreachable | **Fixed** |
| SS-03 | Medium | One ERC-8004 controller behind several seats is counted several times | **Fixed** |
| SS-04 | Medium | An auditor front-runs the whistleblower with its own challenge and keeps 70% | **Closed**: `resolveDisputeWithAward` + `claimPriority` (remediation); residual attribution trust in the panel, Low |
| SS-05 | Low | An oracle that does not answer lets any challenger push an auditor out without its bounty, at no cost | Open (specified behaviour, trust assumption) |
| SS-06 | Low | Bounty timing: unchallengeable positions keep earning; just-in-time and first-staker capture | Open (specified behaviour) |
| SS-07 | Low | A credited contract that cannot call `withdraw` strands its credit | **Closed**: `withdrawFor` (remediation) |
| SS-08 | Info | `rewardDebt` is rounded up; SPEC 4.7 writes a floor | **Closed**: SPEC 4.7 follows the code (remediation) |
| SS-09 | Info | Rounding dust: slash remainder to the dispute fee, bounty dust stays in the contract | Accepted |
| SS-10 | Info | A panel signer with code (ERC-1271, or an EIP-7702 delegated account) is checked by ERC-1271 only | Accepted |
| SS-11 | Info | Views read during a token callback see a half-updated `totalAccounted` | Accepted |

**Unresolved findings by severity after target `remediation`: critical 0, high 0, medium 0.
Accepted low: SS-05, SS-06, and the SS-04 residual (reward attribution rests on the panel).**
The status before remediation was: medium 1 fully open (SS-04) and 1 partly open (SS-01), low 3.
Closure evidence is in the section "Closure (target `remediation`)" at the end of this file and
in `docs/audit/remediation.md`.
No finding lets anyone take funds out of the accounting: balance conservation held under every
attack tried.

## Findings

### SS-01 Terms can change between a staker's review and its stake — Medium

`stake(commitHash, token, amount)` snapshots whatever terms are live when it executes. The owner
can order `setDisputeResolver(evil, 1)` in front of a pending stake, and the operator of the
resolver contract can change its panel or fee recipient with no owner transaction at all. The new
position then belongs to a panel the attacker controls, which upholds a challenge from the
attacker's second address: 70% to that address, 20% to the treasury, 10% to the dispute fee
recipient. The honest auditor loses the whole stake. Every bound in `tuneEconomicParams` holds;
the panel is simply not one of the bounded things.

- Exploit: `test_SS01_Exploit_OwnerSwapsPanelInFrontOfPlainStake`.
- Fix: `stakeWithTerms(commitHash, token, amount, expectedTermsHash)` reverts with
  `TermsChanged(expected, actual)` unless the snapshot hashes to the value the staker read from
  `currentTermsHash()`. The hash covers treasury, resolver, identity registry, fee recipient,
  threshold, bounty fee, panel hash and challenge period:
  `keccak256(abi.encode(keccak256(abi.encode(treasury, resolver, identityRegistry, feeRecipient)), threshold, bountyFeeBps, panelHash, challengePeriod))`.
  `stake` is unchanged.
- Regression: `test_SS01_StakeWithTerms_RefusesSwappedPanel`, `test_SS01_EveryTermIsPinned`,
  `test_SS01_StakeWithTerms_OpensTheSamePositionAsStake`,
  `test_SS01_CurrentTermsHash_RevertsWhileResolverUnusable`.
- Remaining: a caller of plain `stake` is still exposed. **For remediation (interface):** add
  `stakeWithTerms`, `currentTermsHash` and `error TermsChanged(bytes32,bytes32)` to
  `ISecurityStaking` and SPEC 4.4, and have every front end and integration stake through it.
  The three are additive to the ABI; they are declared in `SecurityStaking.sol` only for now.

### SS-02 A party on the panel makes the quorum unreachable — Medium

`_checkSeat` rightly refuses a seat whose signer is the auditor or the challenger, but nothing
checked that N other seats exist. With a unanimous panel (N = M, which `isValidThreshold` allows),
or with both parties on a 2-of-3 panel:

- a panel member **staked and could never be slashed**: every dispute against it timed out with a
  full refund;
- a panel member **challenged any position for free**: the dispute timed out, the bond came back,
  and the auditor was forced into `TIMED_OUT` without its accrued bounty.

Fix: the seat signers of each snapshotted panel are recorded once per distinct `panelHash` (at
most 16 storage writes, paid by the first stake under that panel). `stake` reverts with
`ConflictedSigner(auditor)` and `commitChallenge` with `ConflictedSigner(challenger)` unless
`M - seats signed by a party >= N`. Membership is tested against the position's snapshotted panel,
never the resolver's current one.

- Regression: `test_SS02_PanelMemberCannotStakeWhenItsSeatIsNeeded`,
  `test_SS02_PanelMemberCannotChallengeWhenItsSeatIsNeeded`,
  `test_SS02_AuditorAndChallengerSeatsAreCountedTogether`, `test_SS02_UsesTheSnapshottedPanel`,
  and `testFuzz_SS02_AnOpenDisputeAlwaysHasAReachableQuorum` (every M 1..16, every valid N, every
  placement of the two parties: accepted exactly when N free seats exist, and then those N settle).
- Remaining: only the seat *signer* is counted. A party that is the agent owner or agent wallet of
  a seat it does not sign for is still refused at resolution but not at entry; that is the same as
  that seat abstaining and falls under the liveness assumption below. **For remediation
  (specification):** state the entry rule in SPEC 4.4 / 4.5.

### SS-03 One controller behind several seats — Medium

SPEC 4.6 reasons that distinct signers and distinct agent ids make "N entries N different
identities". They do not: one account can own agent 1 and agent 2 and sign seat 0 as owner while
seat 1 signs as agent 2's wallet, or two agents can share one agent wallet. Two such signatures met
a 2-of-3 threshold.

Fix: while verifying a verdict, the agent owner and non-zero agent wallet of every counted seat are
compared with those of the seats already counted (at most 30 comparisons); a repeat reverts with
`ConflictedSigner(signer)`. The independent seats still form a quorum.

- Regression: `test_SS03_AgentsOfOneOwnerCountOnce`, `test_SS03_SharedAgentWalletCountsOnce`,
  `test_SS03_ClearedWalletsAreNotASharedController`.
- Remaining: common control that the identity registry does not show (two keys of one person, an
  ERC-1271 wallet owned by a party) cannot be seen on chain. **For remediation (specification):**
  correct the sentence in SPEC 4.6 and list this `ConflictedSigner` case.

### SS-04 Self-challenge caps a guilty auditor's loss at 30% — Medium, open

One challenge is live per position. An auditor that sees a whistleblower's `commitChallenge` (or
knows its audit is wrong) commits first from a second address. The whistleblower's transaction
reverts with `WrongState`; the panel honestly upholds the auditor's own challenge; the second
address receives 70% plus its bond. The slash costs the auditor 30%, and the person who found the
problem earns nothing. Commit-reveal hides the evidence, not the fact that a challenge exists.

- Reproduction: `test_Residual_SS04_SelfChallengeCapsTheLossAt30Percent`.
- Not fixable inside the shared ABI and the 70/20/10 rule. **For remediation (specification and
  interface):** admit several concurrent bonded challengers per round and pay the whistleblower
  share to the one the verdict names, or have the verdict carry the beneficiary; either changes
  `ISecurityStaking`, the `DisputeVerdict` type and SPEC 4.5 / 4.6. Until then the economic
  security of a stake is 30% of its face value, and this should be stated to bounty sponsors.

### SS-05 Oracle timeout is free for the challenger and costs the auditor its bounty — Low, open

`exitOracleTimeout` refunds stake and bond and returns the accrued bounty to the pool (SPEC 4.6).
If the panel is offline for 14 days, anyone can force any position still inside its window into
`TIMED_OUT` at no cost, and a guilty auditor escapes with a full refund. The next staker on the
commit, possibly the challenger, picks up the returned bounty.
Reproduction: `test_Residual_SS05_TimeoutReturnsTheAuditorsBountyToThePool`. Specified behaviour;
it rests on the panel's liveness.

### SS-06 Bounty timing — Low, open

A position past `challengeDeadline` cannot be challenged but stays in the pool until its auditor
releases it, so it earns a share of every later bounty with nothing at risk
(`test_Residual_SS06_UnchallengeablePositionKeepsEarning`). A stake ordered in front of a
`fundBounty` takes a pro-rata share of it, and the first staker of a commit takes everything that
was funded before any stake existed (`test_FundBounty_BeforeAnyStakeGoesToFirstStaker`). All
specified in SPEC 4.7. **For remediation (specification):** let anyone release a position after
its window, or stop accrual at the deadline.

### SS-07 Credits can only be collected by the credited account — Low, open

`withdraw` pays `msg.sender`. A snapshotted treasury or a resolver's `feeRecipient()` that is a
contract without a way to call `withdraw` never collects. No user is affected. **For remediation
(interface / cross-contract):** add `withdrawFor(account, token)` that pays `account`, or require
in `IDisputeResolver` that `feeRecipient()` can call `withdraw`.

### SS-08 .. SS-11 — Info

- SS-08: `BountyPool.enter` rounds `rewardDebt` up; SPEC 4.7 writes `amount * acc / 1e18`. The code
  is the safe one (a floor lets positions together collect more than was funded,
  `test_CheckpointRoundingNeverOverpays`). SPEC should follow the code.
- SS-09: the slash floors 70% and 20% and gives the remainder, 10% plus at most 2 units, to the
  dispute fee (`testFuzz_PayoutDust_SlashSplitIsExact`). Bounty distribution floors; the dust stays
  inside `totalAccounted` for good, because there is no sweep.
- SS-10: OpenZeppelin 5.7 `SignatureChecker` uses ERC-1271 alone for a signer that has code. A
  panel account that takes an EIP-7702 delegation without ERC-1271 support stops being able to
  sign; the seat is then simply absent.
- SS-11: in `commitChallenge` the position is `CHALLENGE_COMMITTED` before the bond transfer
  returns, and `totalAccounted` grows after it. No state-changing entry point is reachable from a
  callback (`test_Reentrancy_*`); an integrator must not read views from inside a token callback.

## What was attacked and held

| Area | Result | Tests |
|---|---|---|
| False-returning token | refused by SafeERC20, nothing accounted | `test_Token_FalseReturnIsRefusedEverywhere` |
| No-return-value token | works end to end | `test_Token_NoReturnValueStyleWorksEndToEnd` |
| Fee-on-transfer, shrinking, bonus balance, bond pull | refused by the exact balance check | `test_HostileToken_*` |
| Fee switched on after listing | deposits stop, exits continue, books exact | `test_Token_FeeSwitchedOnLaterStopsDepositsNotExits` |
| Reentrant token, in and out | every entry point guarded | `test_Reentrancy_*` |
| Recipient that cannot receive | blocks only itself | `test_BlockedRecipientBlocksOnlyItself` |
| Accounting conservation | `balance == totalAccounted == in - out`; stakes + bonds + credits covered; pool totals equal live stakes | `SecurityStakingInvariant.t.sol`, `testFuzz_RandomWalk*`, `testFuzz_*Conserve*` |
| Exact 70/20/10, payout dust | parts sum to the stake for every amount and decimals | `testFuzz_PayoutDust_SlashSplitIsExact`, `testFuzz_SlashConservesExactly` |
| Duplicate resolution | a settled round accepts no verdict, timeout, expiry or release | `test_DuplicateResolution_SecondSettlementOfARoundIsImpossible`, `test_Release_TerminalPositionNeverChangesAgain` |
| Front-run reveal / copied commitment | bound to challenger, position, round | `test_FrontRun_RevealDataIsUselessToAnyoneElse`, `test_CopiedCommitmentIsWorthlessToTheCopier` |
| Bond griefing | each blocked day costs a full bond, the window is paused not consumed; not for the snapshotted treasury, which is paid the bond (see the addendum) | `test_BondGriefing_EveryBlockedDayCostsABondAndBuysNoTime` |
| Oracle timeout | exclusive with resolution at the deadline, refunds exactly | `test_OracleTimeout_*`, `testFuzz_TimeoutRefundsExactly` |
| Mutable panel membership | verdicts authenticated against the snapshotted `panelHash`; resolver changes do not reach open positions | `test_Snapshot_LaterSettingsDoNotRewriteOpenPositions`, `test_Resolve_RevertsOnStateDeadlineAndPanel`, `test_SS02_UsesTheSnapshottedPanel` |
| Repeated signers / agent identities | strictly ascending seats; `isValidPanel` at snapshot; SS-03 | `test_Resolve_RejectsDuplicateAndOutOfRangeSeats`, `test_SS03_*` |
| Auditor / challenger judging | signer, agent owner and agent wallet all checked | `test_Collusion_*` |
| Replay | round, position, contract and chain are in the digest | `test_Replay_*` |
| Quorum feasibility | `2N > M`, `N <= M` at set and at stake; SS-02 for conflicted seats | `test_SetDisputeResolver_RevertsOnThreshold`, `testFuzz_SS02_*` |
| Owner term changes | bounded, and never applied to an open position | `test_TuneEconomicParams*`, `invariant_ParametersStayBounded` |
| Decimal-normalised floor | `minStake * 10**(d-6)`, d in 6..18 | `test_Stake_MinimumIsNormalisedToTokenDecimals` |
| Append-only stablecoins, cap 32 | no removal path exists | `test_AddSupportedStablecoin*` |
| Renunciation | every live state exits, even with the resolver contract broken | `test_Renounce_EveryLiveStateStillExits`, `test_Renounce_ConfigurationFinalAndFlowsKeepWorking` |
| Bounded loops | panel <= 16, signatures <= M, controllers <= 2M, panel record <= 16 | `test_SetDisputeResolver_RevertsOnPanelBounds` |
| Pull-payment liveness | no function pushes to a third party | `test_OwnerCannotMoveFunds`, `test_BlockedRecipientBlocksOnlyItself` |

## Trust assumptions

1. **Listed stablecoins are honest ERC-20s.** The owner lists them and cannot delist. A token
   that later lies about `balanceOf`, rebases, or blocks the staking contract itself can freeze or
   unbalance that token's funds. Other tokens are unaffected.
2. **At least N panel seats are honest, independent and answer within 14 days.** Fewer honest
   seats means wrong verdicts; fewer live seats means timeouts (SS-05).
3. **The snapshotted ERC-8004 identity registry is honest.** It is called (statically) at
   resolution to tie signers to agents; a registry that lies can break the conflict checks, and one
   that reverts turns disputes into timeouts.
4. **The owner and the resolver operator are trusted for positions opened after their changes**,
   not before. `stakeWithTerms` removes this for a staker that pins the terms it reviewed.
   Renouncing ownership freezes the configuration; if no resolver was set before, staking never
   opens.
5. **`ModelRegistry` is the immutable contract of this repository**; only `commitExists` is used.

## Changes

- `src/SecurityStaking.sol`: `stakeWithTerms`, `currentTermsHash`, `TermsChanged` (SS-01); panel
  record and `_requireQuorumReachable` in `stake` and `commitChallenge` (SS-02); shared-controller
  check in `_checkSeat` (SS-03). Runtime size 18,958 bytes. No interface, specification,
  configuration or dependency file was touched.
- `test/staking/SecurityStakingAudit.t.sol` (24 tests), `test/staking/SecurityStakingInvariant.t.sol`
  (3 invariants and 1 test), `test/staking/mocks/AuditTokens.sol`.

## Checks run (offline)

| Command | Result |
|---|---|
| `forge test --offline --match-path 'test/staking/*.t.sol'` | 108 tests in 5 suites passed, 0 failed |
| `forge test --offline` | 278 tests in 13 suites passed, 0 failed |
| `forge coverage --offline --ir-minimum --match-path 'test/staking/*.t.sol'` | `src/SecurityStaking.sol` lines 99.68% (310/311), statements 99.74%, branches 100% (71/71), functions 100% (43/43); `src/staking/BountyPool.sol` 100% on all four |
| `forge coverage --offline` without `--ir-minimum` | does not compile (stack too deep in the unoptimised build); the same happens on the commit this work started from |

The one line reported unhit is the final `return false` of `_sharesController`, which every
successful multi-seat verdict executes; the miss is an artefact of the `--ir-minimum` source map.
The invariant run made 2,048 handler calls per invariant (32 runs, depth 64) with reverts allowed.
No deployment or broadcast is part of this work.

## Closure (target `remediation`)

Written by the remediation target; the findings above are kept as first recorded. Tests named
here are in `test/staking/SecurityStakingRemediation.t.sol` unless a file is given.

| Id | Change | Evidence |
|---|---|---|
| SS-01 | `stakeWithTerms`, `currentTermsHash`, `error TermsChanged` moved into `ISecurityStaking`; SPEC 4.4 documents them and tells integrations to stake through the pinned call. Plain `stake` is unchanged because the goal's ABI names it; using it is a documented caller choice, and `test_SS01_Exploit_OwnerSwapsPanelInFrontOfPlainStake` (`SecurityStakingAudit.t.sol`) still shows what that choice costs. | `test_SS01_PinnedStakeThroughTheSharedInterface`, `test_SharedAbi_RemediationSelectorsAndTopics`, and the four `test_SS01_*` tests of `SecurityStakingAudit.t.sol` |
| SS-02 | SPEC 4.4 and 4.5 now state the entry rule (`ConflictedSigner` at `stake` and `commitChallenge`). No code change. | existing `test_SS02_*`, `testFuzz_SS02_*` |
| SS-03 | SPEC 4.6 corrected: the wrong sentence is replaced and the shared-controller `ConflictedSigner` case is listed. No code change. | existing `test_SS03_*` |
| SS-04 | New `resolveDisputeWithAward(positionId, whistleblower, ...)` over a new `DisputeAward` typed struct: the panel names who receives the 70% share; the on-chain challenger gets its bond and nothing else. New `claimPriority` (event only) timestamps a front-run claim. With the panel naming the whistleblower, a self-challenge recovers 0% of the stake instead of 70%. | `test_SS04_PanelNamesWhistleblower_SelfChallengeRecoversNothing`, `test_SS04_Award_*` (state, deadline, beneficiary, seat rules, type and round binding), `test_SS04_HashAward_IsTheDocumentedEip712Digest`, `testFuzz_SS04_AwardConservesExactly`, `test_SS04_ClaimPriority_*` |
| SS-07 | New `withdrawFor(account, token)`: anyone triggers the payout, the credited account is always the payee. | `test_SS07_*`, `testFuzz_SS07_WithdrawForNeverMovesAnotherAccountsCredit` |
| SS-08 | SPEC 4.7 now writes the ceiling for `rewardDebt` and the zero floor of `pendingBounty`. | existing `test_CheckpointRoundingNeverOverpays` |

What SS-04 still leaves, stated plainly: the contract cannot tell an auditor's second address from
an honest challenger, so the award depends on the panel learning of the front-run whistleblower
(off chain, or through `PriorityClaimed`) and judging the claim. If the panel signs a plain
`DisputeVerdict` for a self-challenge, the old 70% recovery still happens
(`test_Residual_SS04_SelfChallengeCapsTheLossAt30Percent` is kept to show it). That is the same
trust the panel already carries for the slash itself, and it is rated Low. A panel majority could
already direct a slash to an address it controls by challenging through it, so naming a
beneficiary gives a dishonest majority nothing it did not have.

SS-05 and SS-06 are unchanged, Low, specified behaviour: SS-05 rests on panel liveness, and SS-06
would need `release` to be callable by anyone or accrual to stop at the deadline, both of which
change payouts the goal's economics describe; neither was changed here.

No owner function was added: `resolveDisputeWithAward`, `claimPriority` and `withdrawFor` are
permissionless, and the four `onlyOwner` functions are the same four as before.

## Addendum (launch adaptation)

A later audit of this code found a limit this report missed, accepted and stated in docs/SPEC.md
sections 4.2 and 9: the treasury a position snapshotted can keep that position open for gas only,
because the bonds it forfeits are credited to itself
(`test_Residual_SnapshottedTreasuryCanHoldAPositionOpenForGasOnly`). The constructor no longer
requires the registry to have code; the first use does. See ADAPTATION.md at the repository root.

## Launch review

An independent review of the launch adaptation reported four findings in this contract. All four
reproduced and were fixed; tests are in `test/staking/SecurityStakingReview.t.sol`.

| Finding | Fix |
|---|---|
| `fundBounty` took tokens while no stake could open; after `renounceOwnership` they were locked | With no live stake in the pool, `fundBounty` makes the resolver checks of `stake` and reverts with the same errors (SPEC 4.7) |
| A challenge committed in the last moment of the window and never revealed handed back that moment only: a guilty auditor escaped the slash for one bond and a whistleblower was shut out | A reopened window is at least `MIN_REOPENED_WINDOW` = 1 day (SPEC 4.5), after an expiry and after a rejection |
| `commitChallenge` accepted a commitment computed for an earlier round and the bond was lost | Additive `commitChallengeInRound(positionId, commitment, round)` and `error ChallengeRoundChanged`; `commitChallenge` is unchanged (SPEC 4.5, section 9) |
| The staking contract could be its own treasury, fee recipient or named whistleblower; `withdrawFor` then burned the credit and left the tokens unowned | `PayeeIsThisContract` in the constructor, `setTreasury` and `resolveDisputeWithAward`; `ResolverInvalid` for such a fee recipient |
