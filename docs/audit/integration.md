# Cross-contract integration and anti-collusion suite

Target `integration` of batch `implement-v2`. Scope: `test/integration/**`, `src/**`,
`docs/audit/integration.md`.

## Result

- **No production defect was found. `src/**` is unchanged by this target**, so there is no fix and no
  ABI change to record. Every attack listed below was reproduced as a test against the real
  contracts and was refused by them.
- 57 new tests (49 scripted, 8 fuzz at 256 runs each) in three suites, all passing. Full repository
  suite after the change: see "Checks".
- The suite is not vacuous: 20 defects were seeded into `src/**` one at a time; 19 made at least one
  integration test fail and the remaining one is an equivalent mutant (table below).
- Two residual risks are recorded (INT-R1, INT-R2). Neither is fixable inside the three contracts
  without changing the specified behaviour; each is pinned by a test that asserts today's behaviour.

## Files

| Path | Content |
| --- | --- |
| `test/integration/IntegrationBase.sol` | Fixture: the three real contracts wired as deployed, panel, repo, helpers |
| `test/integration/ModelHubIntegration.t.sol` | 11 tests: wiring, lineage, ERC-1271 roles, adapter, four end-to-end money flows, slash fuzz |
| `test/integration/ModelHubAntiCollusion.t.sol` | 28 tests: absent/wrong commits, moved signatures, malformed signer lists, parties judging, repeated identities, quorum, front-running |
| `test/integration/ModelHubEconomics.t.sol` | 18 tests: parameter/time boundaries, failed ownership operations, snapshot safety, exits, 4 fuzz tests |

## Setup under test

Real implementations only: one `ModelRegistry`, one `SecurityStaking(owner, treasury, registry)` and
one `AgentReputationAdapter(registry)`. `MockModelRegistry` is not used anywhere in this suite.
`block.chainid` is 11155111 (Sepolia) and both EIP-712 domains are checked against it.

External systems are the existing doubles of `test/mocks/**`, each implementing its documented ABI:
`MockERC20` (ERC-20 with decimals; 6-decimal "USDC", 18-decimal "DAI"), `MockERC8004Identity`
(`IERC8004Identity`, ERC-721), `MockERC8004Reputation` (`IERC8004Reputation`), `MockDisputeResolver`
(`IDisputeResolver`) and `MockERC1271Wallet` (`IERC1271`).

- Panel: 5 seats, threshold 3. Seats 0..3 are EOAs owning their ERC-8004 agent; seat 4 is an
  ERC-1271 wallet owning its agent. Default resolution uses seats 0, 1 and 4, so every happy path
  verifies one ERC-1271 verdict signature.
- Repository `imd/base-model` (BASE) is owned by an ERC-1271 cold wallet; its first commit is pushed
  with `pushCommitBySig` through an unrelated relayer. The maintainer is a second ERC-1271 wallet.

## Flows exercised (positive)

| Flow | Test | What is asserted |
| --- | --- | --- |
| Lineage | `test_Lineage_baseAndEveryDerivativeRelation` | BASE plus FINETUNE, QUANTIZED, ADAPTER and MERGE (a derivative of a derivative); derivative lists, relation and base of each, walk to the root; a commit, a stake and an attestation on every derivative |
| ERC-1271 roles | `test_ERC1271_ownerAndMaintainerPushBySig`, `test_ERC1271_ownershipHandoverDropsMaintainerAndOldSignatures` | owner and maintainer wallets push by signature; key rotation inside the wallet; maintainer revocation; two-step handover clears the maintainer and voids everything signed before |
| Attestation and benchmark | `test_Adapter_attestationAndBenchmarkOnRealCommit` | records and per-commit indexes; a real `giveFeedback` on the reputation registry with index 1 then 2; an ERC-1271 wallet attests |
| A: slash | `test_Flow_slashPaysWhistleblowerTreasuryAndDisputeFee` | bounty parked then accrued; bond 10%; 3-of-5 verdict; 70% + bond / 20% / 10%; every withdrawal; terminal state refuses everything; the returned bounty is paid to the next auditor less the fee; contract ends at zero |
| B: reject | `test_Flow_rejectedChallengeThenRelease` | bond split 90/10 treasury / dispute fee; window resumes moved by the challenge's duration; release one second early refused; 18-decimal token |
| C: pro rata | `test_Flow_twoAuditorsProRataAndSlashedShareMovesToSurvivor` | 3:1 bounty split, slashed share moves to the survivor, a second token's pool on the same commit is untouched |
| D: everything | `test_Flow_derivativeCommitAttestedStakedChallengedByWalletAndSlashed` | derivative repo, maintainer push by ERC-1271 signature, attestation, benchmark, bounty, stake, challenge and withdrawal by a smart wallet, payouts; registry and adapter never hold tokens |

## Negative cases (reproductions)

Each line is an attack that was run against the real contracts; the test asserts the exact error and
then shows that the honest path still succeeds.

| Attack | Test | Refused with |
| --- | --- | --- |
| Stake, fund, attest or benchmark on a commit that was never pushed, or on `0x0` | `test_Neg_absentCommitIsRefusedByStakingAndAdapter` | `CommitNotFound` (staking and adapter) |
| Commit of another registry (same slug, same content), commit predicted but not yet pushed, adapter bound to another registry | `test_Neg_wrongCommitFromAnotherRegistryOrNotYetPushed` | `CommitNotFound`; the hash binds chain id and registry address |
| Push signature for repo A used on repo B; content, changelog or deadline swapped; owner of one repo signing for another | `test_Neg_pushSignatureCannotCrossRepositories` | `InvalidSignature`, `NotRepoWriter` |
| Push signature made for another registry, under the staking domain, or replayed after the chain id changes | `test_Neg_pushSignatureCannotCrossContractsOrChains` | `InvalidSignature` |
| Forged signer, non-writer signer, expired, replayed, withdrawn by `invalidateNonce`, revoked by epoch bump; stranger burning another signer's nonce | `test_Neg_pushSignatureWrongSignerExpiredReplayedRevoked` | `InvalidSignature`, `NotRepoWriter`, `SignatureExpired`, `ParentMismatch` |
| Verdict signed for a second SecurityStaking with an identical position, under the registry domain, or on another chain id | `test_Neg_verdictCannotCrossContractsOrChains` | `InvalidVerdictSignature` |
| Verdict of position 1 on position 2 (same commit, parties, evidence, round); outcome flipped by the submitter; round-1 verdicts replayed in round 2 | `test_Neg_verdictCannotCrossPositionsOutcomesOrRounds` | `InvalidVerdictSignature` |
| Challenge commitment for another chain, contract, position or round; wrong evidence or salt | `test_Neg_challengeCommitmentCannotBeMoved` | `CommitmentMismatch`, `EmptyEvidence` |
| Duplicate seats `[0,0,1]`, `[0,1,1]`; valid but unsorted `[4,1,0]`, `[1,0,4]`; out-of-range index; one seat's signature presented as another's | `test_Neg_duplicateAndUnsortedSignersAreRefused` | `SignersNotAscending`, `PanelIndexOutOfBounds`, `InvalidVerdictSignature` |
| Reordered, substituted, truncated or length-mismatched panel | `test_Neg_panelMustBeTheSnapshottedOne` | `PanelMismatch` |
| 0 or 2 of 3 signatures; 2 for "upheld" plus 1 for "rejected"; a non-member's signature in a seat | `test_Neg_insufficientQuorum` | `ThresholdNotMet`, `InvalidVerdictSignature`; no balance moves |
| Original auditor on the panel votes on its own position (also alongside a full quorum of others) | `test_AntiCollusion_originalAuditorCannotJudgeOwnCommit`, `..._auditorSeatMayJudgeOtherPositionsOnly` | `ConflictedSigner` |
| Challenger on the panel (EOA seat, ERC-1271 seat) votes on its own challenge | `test_AntiCollusion_challengerCannotJudgeOwnChallenge`, `..._walletSeatChallengerCannotJudgeOwnChallenge` | `ConflictedSigner` |
| Auditor and challenger both on the panel settle between themselves | `test_AntiCollusion_auditorAndChallengerBothOnPanel` | `ConflictedSigner`, `ThresholdNotMet`; the three other seats decide |
| A party takes so many seats out of play that no quorum is reachable (4-of-5, 5-of-5) | `test_AntiCollusion_partyCannotStarveTheQuorum` | `ConflictedSigner` at `commitChallenge` / `stake`, no bond taken (SS-02) |
| Auditor (then challenger) owns the ERC-8004 agent of a seat and signs through an agent-wallet puppet key | `test_AntiCollusion_auditorControlledAgentSeatIsConflicted` | `ConflictedSigner` |
| Repeated agent id on two seats; repeated signer; minority threshold; resolver degrading its panel after acceptance | `test_AntiCollusion_repeatedAgentIdentityPanelIsRefused` | `PanelInvalid`, `ThresholdOutOfRange`; the open position still resolves on its snapshot |
| One controller behind two seats (owns both agents, second seat signs via agent wallet) | `test_AntiCollusion_oneControllerBehindTwoSeatsCountsOnce` | `ConflictedSigner` (SS-03) |
| Seat signs after giving its agent away (to the auditor, then to a third party) | `test_AntiCollusion_seatWithoutItsAgentCannotSign` | `SignerNotAgentAuthority` |
| Verdict signed with an ERC-1271 seat's key before the wallet rotated it | `test_AntiCollusion_rotatedWalletSeatOldKeyIsDead` | `InvalidVerdictSignature` |
| Attest/benchmark for somebody else's agent; self-benchmark by same id, by second agent of the same owner, by operator approval; foreign identity namespace; non-contract registry | `test_AntiCollusion_adapterRefusesSelfBenchmarksAndForeignAgents` | `NotAgentAuthority`, `SelfBenchmark`, `NamespaceMismatch`, `RegistryNotContract` |
| Front-run: commitment copied from the mempool and landed first | `test_FrontRun_copiedCommitmentIsWorthlessAndCostsTheBond` | copier cannot reveal (`CommitmentMismatch`), loses the bond to the treasury; blocked time is added back to the window; the auditor cannot leave meanwhile; the whistleblower wins in round 2 |
| Front-run: reveal in the commit block; reveal by a third party | `test_FrontRun_revealNeedsALaterBlockAndTheChallenger` | `RevealTooEarly`, `NotChallenger` |
| Front-run: owner swaps in a 1-seat friendly panel ahead of a stake, and again after it | `test_FrontRun_ownerSwapsPanelInFrontOfStake` | `TermsChanged` from `stakeWithTerms` (SS-01), each term shown to be pinned; afterwards `PanelMismatch` for the crony |
| Front-run: signed push races a direct push; relayer rebases it or claims authorship; slug squatting | `test_FrontRun_stalePushAndRelayerCannotRewriteHistory` | `ParentMismatch`, `InvalidSignature`, `NotRepoWriter`, `RepoAlreadyExists` |

## Boundaries, ownership, snapshots, exits

| Area | Test | Edges |
| --- | --- | --- |
| `tuneEconomicParams` | `test_Bounds_tuneEconomicParamsEveryEdge` | minStake 0, 10e6-1 refused; 10e6 and 1_000_000e6 accepted; 1_000_000e6+1 refused. Period 0, 1d-1 refused; 1d and 14d accepted; 14d+1 refused. Fee 0 and 1500 accepted; 1501, 10000 refused. One bad value voids the call |
| minStake at entry | `test_Bounds_minStakeEdgesInBothTokenDecimals` | min-1 refused and min accepted for 10e6, 100e6 and 1_000_000e6 in 6- and 18-decimal units; raising the minimum never blocks an older position |
| Challenge period | `test_Bounds_challengePeriodEdges` | for 1 day and 14 days: at deadline-1 challenge accepted and release refused; at the deadline the opposite |
| Reveal window | `test_Bounds_revealWindowEdges` | same block refused; last second inside; +1 closed; expiry refused until +1; forfeited bond to treasury |
| Oracle deadline | `test_Bounds_oracleDeadlineEdges` | last second still resolvable and not exitable; +1 exitable and not resolvable |
| Fee | `test_Bounds_bountyFeeEdges` | 0 bps and 1500 bps on the same bounty |
| Failed ownership operations | `test_Ownership_everyFailedOperationLeavesStateUnchanged` | every setter and lifecycle call by three outsiders; owner calls out of bounds (zero address, duplicate token, 5/19 decimals, EOA resolver, thresholds 0, 2-of-5, 6-of-5); pending owner has no power; stranger cannot accept; after `renounceOwnership` (with a transfer pending) every call fails for everyone |
| Registry roles | `test_Ownership_registryRolesFailClosedAndStayInTheirRepository` | maintainer is not an owner; base owner has no power over a derivative and vice versa; unknown repository; cancelled transfer; the staking owner has no registry role |
| Snapshot safety | `test_Snapshot_allowedAdminChangesNeverTouchOpenPositions` | the owner changes treasury, resolver + threshold, all three parameters and adds a token while positions are open: positions are bit-for-bit unchanged, are judged by the old panel at the old threshold, pay the old treasury / fee recipient at the old fee on the old deadline; new positions get the new terms |
| Snapshot safety | `test_Snapshot_resolverMutatingInPlaceDoesNotMoveOpenPositions` | the resolver contract itself changes panel, fee recipient and identity registry |
| Exits | `test_Exit_afterRenunciationAndOracleSilenceEveryoneGetsOut` | owner renounces with one active, one challenge-committed and one disputed position; the oracle never answers; expiry, release, extended release and `exitOracleTimeout` (by a stranger) return every stake and bond; a late verdict is refused; the ownerless contract still takes stakes, slashes and pays, and ends at zero |
| Exits | `test_Exit_oracleUnableToSignStillTimesOut` | every seat lost its agent, resolution impossible, timeout exit works |

Fuzz (256 runs each, seed fixed in `foundry.toml`): slash conservation for any stake/bounty in both
tokens; release under any allowed `(minStake, period, fee)` with two stakes and a bounty, with the
owner re-tuning in between; challenge window exactness for any period and elapsed time; reveal and
oracle windows for any timing; rejected-challenge deadline arithmetic; snapshot immutability under
random tuning.

## Seeded defects

One change to `src/**` at a time, `forge test --offline --match-path 'test/integration/*'`, source
restored afterwards. Run with the suite as it stood before the last fixture refactor (56 tests).

| # | Seeded defect | Result |
| --- | --- | --- |
| M1 | drop `_isParty(signer)` in `_checkSeat` | survives: equivalent mutant. A counted signer is the agent's owner or wallet (line above), and both are tested by the next `_isParty` line with the same error and argument |
| M2 | drop the party-controls-agent check | killed |
| M3 | allow a repeated `panelIndex` | killed |
| M4 | accept a challenge at the deadline second | killed |
| M5 | slash 60/20/20 | killed (13 tests) |
| M6 | push digest ignores `repoId` | killed |
| M7 | slash pays the current treasury | killed |
| M8 | allow benchmarking one's second agent | killed |
| M9 | oracle deadline off by one | killed |
| M10 | verdict digest ignores the round | killed |
| M11 | drop the SS-02 reachable-quorum check | killed |
| M12 | stake on an absent commit | killed |
| M13 | drop the SS-03 shared-controller check | killed |
| M14 | threshold read live instead of snapshotted | killed |
| M15 | bounty fee read live at release | killed |
| M16 | timeout exit does not refund the bond | killed |
| M17 | maintainer survives an ownership handover | killed |
| M18 | adapter `attest` skips the commit check | killed |
| M19 | verdict ignores ERC-8004 agent authority | killed |
| M20 | reveal allowed in the commit block | killed |

## Residual findings (no source change)

### INT-R1 (informational): the key holder behind an ERC-1271 seat is not visible on chain

`SecurityStaking` excludes a seat whose signer, ERC-8004 agent owner or agent wallet is a party, and
counts one controller once. It cannot know which EOA can make an ERC-1271 wallet answer
`isValidSignature`. Reproduction: `test_Residual_keyHolderBehindERC1271SeatIsNotVisibleOnChain` — the
challenger is the key holder of the seat-4 wallet, and the wallet's signature is counted (two more
seats are still required). No contract-level fix exists that keeps ERC-1271 seats, which the goal
requires for post-quantum wallets. Mitigation is operational: the imd.fun panel directory must vet
who controls a seat wallet, and the threshold is a strict majority.

### INT-R2 (low, deployment order): `renounceOwnership` before a resolver is set

`renounceOwnership` is unconditional, as specified. If it is called before `setDisputeResolver`,
`stake` reverts with `ResolverNotSet` for ever. Reproduction:
`test_Residual_renouncingBeforeConfigurationBricksOnlyNewStakes`. No funds can be affected (nothing
can be staked, and since the launch review `fundBounty` reverts with `ResolverNotSet` too: before
that fix a bounty funded in this state was locked for good) and the registry and adapter keep working. For target `deployment`: add stablecoins
and set the resolver before any renunciation, and note that after renunciation the resolver contract
is the only moving part (`test_Snapshot_resolverMutatingInPlace...` shows open positions are safe
from it, and that an unusable resolver stops new stakes with an explicit error).

### INT-R3 (informational): one challenge at a time

A position holds one challenge slot. An accomplice of the auditor can occupy it with an unrevealable
commitment. `test_FrontRun_copiedCommitmentIsWorthlessAndCostsTheBond` shows the cost and the limit:
each day of blocking costs 10% of the stake to the treasury, the blocked time is added back to the
window, and the auditor cannot release while blocked, so the whistleblower is delayed, not excluded.
The launch review showed that this did not hold for a slot taken in the last moment of the window:
only that moment was added back, and the whistleblower was excluded. The reopened window is now at
least one day (`MIN_REOPENED_WINDOW`, SPEC 4.5;
`test_Reopen_UnrevealedLastSecondChallengeDoesNotShutTheWhistleblowerOut`).

## Checks

See `artifacts/goal/batches/implement-v2/items/integration/result.json` for the exact output of the
target check (`forge test --offline`) on the final tree.

Coverage. `forge coverage --offline` cannot build this repository at all without `--ir-minimum`
(stack too deep in the unoptimised legacy pipeline; this is independent of this target). With
`--ir-minimum`:

- Suites that existed before this target (measured with `--skip 'test/integration/*'`):
  `ModelRegistry` 100% lines / 100% branches; `SecurityStaking` 99.68% lines (310/311) / 100%
  branches; `AgentReputationAdapter` 98.63% lines (72/73) / 100% branches.
- This target's suites alone, measured per file before the last fixture refactor:
  `ModelHubIntegration.t.sol` alone gives 81.67% of `SecurityStaking` lines, 82.14% of
  `ModelRegistry`, 91.78% of `AgentReputationAdapter`; `ModelHubEconomics.t.sol` alone gives 95.82%
  of `SecurityStaking` lines and 90.70% of its functions.
- **Open item for targets `remediation` / `reports`:** with `test/integration/ModelHubAntiCollusion.t.sol`
  in the build, `forge coverage --offline --ir-minimum` stops with `Variable expr_1 is 1 too deep in
  the stack` (the compiler names no function; splitting the fixture's `setUp`, the push helper and
  the panel builder, and removing a `setUp` override, did not move it, and time ran out before it was
  located). `forge build` and `forge test` are unaffected. Until it is located, measure coverage with
  `forge coverage --offline --ir-minimum --skip test/integration/ModelHubAntiCollusion.t.sol`, which
  built and ran for the other two integration files. No combined coverage figure for the final tree
  is claimed here.

## Closure (target `remediation`)

The open coverage item above is closed. The stack error did not come from
`ModelHubAntiCollusion.t.sol` itself but from two test doubles every adapter-using suite imports:
`MockERC8004Reputation.giveFeedback` and the `giveFeedback` stubs of `test/adapter/AdapterMocks.sol`
declared four `string calldata` parameters (two stack slots each), which the unoptimized legacy
code generator that `forge coverage` uses cannot decode. They now take `string memory`; the ABI and
behaviour are the same. `forge coverage --offline --report summary` compiles the whole tree with no
`--ir-minimum` and no `--skip`, and the combined figure is recorded in `docs/audit/remediation.md`.
INT-R1 to INT-R3 are unchanged (informational / handled by target `deployment`).
