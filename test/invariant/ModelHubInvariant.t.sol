// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console2} from "forge-std/Test.sol";

import {ModelRegistry} from "../../src/ModelRegistry.sol";
import {SecurityStaking} from "../../src/SecurityStaking.sol";
import {AgentReputationAdapter} from "../../src/AgentReputationAdapter.sol";
import {MockERC8004Identity} from "../mocks/MockERC8004Identity.sol";
import {HubHandlerBase} from "./handlers/HubHandlerBase.sol";
import {HubRegistryHandler} from "./handlers/HubRegistryHandler.sol";
import {HubStakingHandler} from "./handlers/HubStakingHandler.sol";
import {HubAdapterHandler} from "./handlers/HubAdapterHandler.sol";

/// @title ModelHubInvariant
/// @notice Stateful invariant suite over the three deployable contracts wired together the way
///         they are deployed: one ModelRegistry, a SecurityStaking and an AgentReputationAdapter
///         bound to it. Three handlers run bounded multi-actor sequences and keep independent
///         ghost state; the invariants compare the contracts with the ghosts after every call.
/// @dev Uses the repository's `[invariant]` settings (runs = 32, depth = 64,
///      fail_on_revert = false) and the fuzz seed of foundry.toml. Because reverts do not fail a
///      run, each handler predicts the outcome of every call and records a wrong prediction as a
///      violation; every invariant below asserts there is none. `test_scripted*` drive the same
///      handlers deterministically through every transition and assert the success counters, so
///      reachability does not depend on what the fuzzer happens to pick.
///      Set HUB_INVARIANT_STATS=1 to make the last run of a campaign fail with the campaign's
///      cumulative call/success table (a measurement aid, off by default).
contract ModelHubInvariantTest is Test {
    ModelRegistry internal registry;
    MockERC8004Identity internal identity;
    HubRegistryHandler internal registryHandler;
    HubStakingHandler internal stakingHandler;
    HubAdapterHandler internal adapterHandler;
    SecurityStaking internal staking;
    AgentReputationAdapter internal adapter;

    function setUp() public {
        vm.warp(1_800_000_000);
        registry = new ModelRegistry();
        identity = new MockERC8004Identity();
        registryHandler = new HubRegistryHandler(registry);
        registryHandler.seed();
        stakingHandler = new HubStakingHandler(registry, identity);
        stakingHandler.seed();
        adapterHandler = new HubAdapterHandler(registry, identity);
        staking = stakingHandler.staking();
        adapter = adapterHandler.adapter();

        targetContract(address(registryHandler));
        targetContract(address(stakingHandler));
        targetContract(address(adapterHandler));
        targetSelector(FuzzSelector({addr: address(registryHandler), selectors: registryHandler.selectors()}));
        targetSelector(FuzzSelector({addr: address(stakingHandler), selectors: stakingHandler.selectors()}));
        targetSelector(FuzzSelector({addr: address(adapterHandler), selectors: adapterHandler.selectors()}));
    }

    // ------------------------------------------------------------- invariants

    /// @notice Per-token solvency and conservation, single credit consumption, exact slash split.
    function invariant_stakingSolvencyAndConservation() public view {
        stakingHandler.checkSolvency();
        _noViolations();
    }

    /// @notice Immutable snapshotted terms and panel, single settlement, bounty pools never over-owed.
    function invariant_stakingPositionsSettleOnceOnSnapshottedTerms() public view {
        stakingHandler.checkPositions();
        stakingHandler.checkPools();
        _noViolations();
    }

    /// @notice Bounded owner parameters, append-only stablecoin support, final renunciation.
    function invariant_stakingOwnerIsBoundedAndSupportAppendOnly() public view {
        stakingHandler.checkConfig();
        _noViolations();
    }

    /// @notice Append-only repositories and commit histories, valid acyclic lineage.
    function invariant_registryHistoryAppendOnlyAndLineageAcyclic() public view {
        registryHandler.checkHistory();
        registryHandler.checkLineage();
        _noViolations();
    }

    /// @notice Cold-owner / hot-maintainer isolation per repository and exact signed-push nonces.
    function invariant_registryRolesAreIsolated() public view {
        registryHandler.checkRoles();
        _noViolations();
    }

    /// @notice Only authenticated agent authorities leave attestations and benchmarks, on real
    ///         commits, and the records and their indexes are append-only.
    function invariant_adapterRecordsAreAuthenticatedAndAppendOnly() public view {
        adapterHandler.checkRecords();
        adapterHandler.checkIndexes();
        adapterHandler.checkAuthority();
        _noViolations();
    }

    /// @notice The three contracts stay wired to one registry and hold no ether and no stray tokens.
    function invariant_wiringIsImmutable() public view {
        assertEq(staking.modelRegistry(), address(registry), "staking registry");
        assertEq(adapter.modelRegistry(), address(registry), "adapter registry");
        assertEq(address(registry).balance + address(staking).balance + address(adapter).balance, 0, "no ether");
        for (uint256 t = 0; t < stakingHandler.TOKENS(); ++t) {
            assertEq(stakingHandler.tokens(t).balanceOf(address(registry)), 0, "registry holds no tokens");
            assertEq(stakingHandler.tokens(t).balanceOf(address(adapter)), 0, "adapter holds no tokens");
        }
        _noViolations();
    }

    /// @dev Runs after every invariant run: the counters must be consistent and the run must have
    ///      done real work, so no invariant above was checked against an idle system.
    function afterInvariant() public {
        _allChecks();
        assertGt(
            registryHandler.totalOk() + stakingHandler.totalOk() + adapterHandler.totalOk(), 8, "run did real work"
        );
        assertGe(registryHandler.ghostRepoCount(), 2, "repositories exist");
        assertGe(stakingHandler.posCount(), 2, "positions exist");
        if (vm.envOr("HUB_INVARIANT_STATS", false)) _accumulateStats();
    }

    // ---------------------------------------------------------- scripted runs

    /// @notice One deterministic pass through every staking transition: slash, rejected challenge,
    ///         expiry, oracle timeout, release with bounty, withdrawals, and their hostile twins.
    function test_scriptedStakingReachesEveryTerminalState() public {
        HubStakingHandler h = stakingHandler;
        bytes32 commitHash = registry.headOf(registryHandler.ghostRepoIdAt(0));

        // Position 1 (seeded, actor 1, USDC, 137.000003): slashed. 137000003 leaves rounding dust.
        h.doFund(4, commitHash, 0, 10_000_001);
        h.doFund(4, commitHash, 0, 0); // nothing to fund: refused
        h.doFund(4, keccak256("nothing"), 0, 5); // unknown commit: refused
        h.doCommit(1, h.actor(3), true, 1); // zero commitment: refused
        h.doCommit(1, h.actor(1), false, 1); // the auditor itself: refused
        h.doCommit(1, h.actor(3), false, 1);
        h.doReveal(1, 1); // same block: refused
        h.doReveal(1, 2); // wrong salt: refused
        h.doReveal(1, 3); // not the challenger: refused
        h.doReveal(1, 0);
        h.doResolve(1, true, 2, 0); // a seat twice
        h.doResolve(1, true, 3, 0); // signatures over the other verdict
        h.doResolve(1, true, 4, 0); // another panel
        h.doResolve(1, true, 1, 3); // two seats only: below the threshold of three
        h.doResolve(1, true, 1, 0x19); // seats 0, 3, 4: seats 3 and 4 share a controller
        h.doResolve(1, true, 0, 0);
        assertEq(h.ghostState(1), 5, "position 1 slashed");
        h.doResettle(1, h.actor(2));
        // 70 / 20 / 10 of 137000003 with the dust on the dispute fee, plus the bond back.
        assertEq(staking.claimable(h.actor(3), address(h.tokens(0))), 95_900_002 + 13_700_000, "whistleblower");
        assertEq(staking.claimable(h.treasuries(0), address(h.tokens(0))), 27_400_000, "treasury");
        assertEq(staking.claimable(h.feeRecipients(0), address(h.tokens(0))), 13_700_001, "dispute fee and dust");

        // Position 2 (seeded, actor 3, DAI): challenge by panel seat 0, rejected, then released.
        h.doCommit(2, h.actor(0), false, 2);
        h.doReveal(2, 0);
        h.doResolve(2, false, 1, 0x7); // seat 0 is the challenger: conflicted
        h.doResolve(2, false, 0, 0);
        assertEq(h.ghostState(2), 1, "position 2 active again");
        h.doRelease(2, h.actor(3), false); // window still open
        h.doRelease(2, h.actor(1), true); // not the auditor
        h.doRelease(2, h.actor(3), true);
        assertEq(h.ghostState(2), 4, "position 2 released");

        // Position 3: expired challenge, then an oracle timeout.
        uint256 id = h.doStake(5, commitHash, 0, 200_000_009, 1);
        assertEq(id, 3, "third position");
        h.doStake(5, commitHash, 0, 200_000_009, 2); // stale pinned terms
        h.doStake(5, commitHash, 2, 200e8, 0); // unsupported token
        h.doStake(5, keccak256("nothing"), 0, 200e6, 0); // unknown commit
        h.doStake(5, commitHash, 0, 99_999_999, 0); // below the minimum
        h.doCommit(3, h.actor(2), false, 3);
        h.doExpire(3, false, h.actor(4)); // reveal window still open
        h.doExpire(3, true, h.actor(4));
        assertEq(h.ghostState(3), 1, "position 3 active again");
        h.doCommit(3, h.actor(2), false, 4);
        h.doReveal(3, 0);
        h.doTimeout(3, false); // oracle still has time
        h.doTimeout(3, true);
        assertEq(h.ghostState(3), 6, "position 3 timed out");
        h.doResolve(3, true, 0, 0); // too late and settled
        h.doResettle(3, h.actor(1));

        // Owner: bounded setters, a new stablecoin, then hand-over and renunciation.
        address owner0 = h.owners(0);
        address owner1 = h.owners(1);
        h.doSetTreasury(h.actor(1), h.treasuries(1)); // not the owner
        h.doSetTreasury(owner0, address(0));
        h.doSetTreasury(owner0, h.treasuries(1));
        h.doTune(owner0, 10e6 - 1, 1 days, 0);
        h.doTune(owner0, 10e6, 14 days + 1, 0);
        h.doTune(owner0, 10e6, 1 days, 1501);
        h.doTune(owner0, 10e6, 1 days, 1500);
        h.doSetResolver(owner0, address(h.resolvers(1)), 1);
        h.doSetResolver(owner0, address(h.resolvers(1)), 3);
        for (uint8 mode = 4; mode > 0; --mode) {
            h.doAddStablecoin(owner0, mode);
        }
        h.doAddStablecoin(owner0, 0);
        h.doStake(2, commitHash, 2, 10e8, 0); // actor 2 sits on the 3-of-3 panel: no quorum without it
        id = h.doStake(4, commitHash, 2, 10e8 + 1, 0);
        assertEq(id, 4, "fourth position on the new token and the new panel");
        h.doCommit(4, h.actor(2), false, 5); // a panel seat may not challenge a 3-of-3 position
        h.doTransferOwner(owner0, owner1);
        h.doAcceptOwner(owner0);
        h.doAcceptOwner(owner1);
        h.doRenounce(owner0);
        h.doRenounce(owner1);
        h.doSetTreasury(owner1, h.treasuries(0));
        h.doTune(owner1, 20e6, 2 days, 100);
        h.doRelease(4, h.actor(4), true);

        // Everybody takes their credit once.
        for (uint256 i = 0; i < h.accountCount(); ++i) {
            for (uint8 t = 0; t < 3; ++t) {
                h.doWithdraw(h.accounts(i), t);
            }
        }

        string[10] memory reached = [
            "stake",
            "stakeWithTerms",
            "fundBounty",
            "commitChallenge",
            "revealChallenge",
            "expireChallenge",
            "resolveDispute.upheld",
            "resolveDispute.rejected",
            "exitOracleTimeout",
            "release"
        ];
        for (uint256 i = 0; i < reached.length; ++i) {
            assertGt(h.okOf(reached[i]), 0, reached[i]);
            assertGt(h.callsOf(reached[i]), h.okOf(reached[i]), string.concat(reached[i], ": hostile twin attempted"));
        }
        string[7] memory owner = [
            "withdraw",
            "setTreasury",
            "tuneEconomicParams",
            "setDisputeResolver",
            "addSupportedStablecoin",
            "acceptOwnership",
            "renounceOwnership"
        ];
        for (uint256 i = 0; i < owner.length; ++i) {
            assertGt(h.okOf(owner[i]), 0, owner[i]);
            assertGt(h.callsOf(owner[i]), h.okOf(owner[i]), string.concat(owner[i], ": hostile twin attempted"));
        }
        assertEq(h.okOf("withdraw.again"), 0, "a credit is taken once");
        assertGt(h.callsOf("withdraw.again"), 0, "second withdrawals attempted");
        assertGt(h.callsOf("resettle.resolveDispute"), 0, "re-settlement attempted");
        assertTrue(h.renounced(), "renounced");
        _allChecks();
        for (uint256 t = 0; t < 3; ++t) {
            assertEq(
                staking.totalAccounted(address(h.tokens(t))),
                h.gBountyFunded(t) - h.gBountyPaid(t),
                "only bounty dust is left"
            );
        }
    }

    /// @notice One deterministic pass through the registry and the adapter: lineage, cold transfer,
    ///         hot rotation, EOA and ERC-1271 signed pushes, attestations and benchmarks.
    function test_scriptedRegistryAndAdapterReachEveryOperation() public {
        HubRegistryHandler r = registryHandler;
        bytes32 baseId = r.ghostRepoIdAt(0); // owned by actor 0
        bytes32 walletRepo = r.ghostRepoIdAt(1); // owned by the ERC-1271 wallet
        address wallet = address(r.wallet());

        r.doCreateRepo(r.actor(2), "org-0/model.0", bytes32(0), 0, true); // duplicate
        r.doCreateRepo(r.actor(2), "Bad/Slug", bytes32(0), 0, false);
        r.doCreateRepo(r.actor(2), "org-2/model.2", bytes32(0), 4, true); // MERGE without a base
        r.doCreateRepo(r.actor(2), "org-2/model.2", baseId, 0, true); // BASE with a base
        r.doCreateRepo(r.actor(2), "org-2/model.2", keccak256("missing"), 2, true);
        bytes32 merge = r.doCreateRepo(r.actor(2), "org-2/model.2", walletRepo, 4, true);

        // Signed pushes: EOA owner, ERC-1271 owner, and each rejected variant.
        for (uint256 mode = 4; mode > 0; --mode) {
            r.doPushBySig(baseId, r.actor(0), r.actor(5), mode);
            r.doPushBySig(walletRepo, wallet, r.actor(5), mode);
        }
        r.doPushBySig(baseId, r.actor(3), r.actor(5), 0); // a valid signature of a non-writer
        r.doPushBySig(baseId, r.actor(0), r.actor(5), 0);
        r.doPushBySig(walletRepo, wallet, r.actor(5), 0);
        assertEq(r.okOf("pushCommitBySig.eoa"), 1, "one EOA signed push");
        assertEq(r.okOf("pushCommitBySig.erc1271"), 1, "one ERC-1271 signed push");

        // Hot rotation and cold transfer: the old maintainer and the old owner lose the repository.
        r.doSetMaintainer(baseId, r.actor(1), r.actor(1)); // not the owner
        r.doSetMaintainer(baseId, r.actor(0), r.actor(1));
        r.doPushBySig(baseId, r.actor(1), r.actor(4), 0); // the hot key signs
        r.doSetMaintainer(baseId, r.actor(0), r.actor(2)); // rotated
        r.doPush(baseId, r.actor(1), registry.headOf(baseId), "bafy-old-maintainer", true);
        r.doTransfer(baseId, r.actor(2), r.actor(3)); // the maintainer cannot move the repository
        r.doTransfer(baseId, r.actor(0), r.actor(3));
        r.doAccept(baseId, r.actor(4));
        r.doAccept(baseId, r.actor(3));
        r.doPush(baseId, r.actor(0), registry.headOf(baseId), "bafy-old-owner", true);
        r.doPush(baseId, r.actor(2), registry.headOf(baseId), "bafy-old-hot-key", true);
        r.doPush(baseId, r.actor(3), bytes32(uint256(1)), "bafy-stale-parent", true);
        r.doPush(baseId, r.actor(3), registry.headOf(baseId), "", false);
        r.doPush(baseId, r.actor(3), registry.headOf(baseId), "bafy-new-owner", true);
        r.doPush(merge, r.actor(3), bytes32(0), "bafy-foreign-repo", true); // owner of another repository
        assertEq(r.ghostCommitCount(baseId), 5, "base history");
        assertEq(r.ghostCommitCount(merge), 0, "merge history untouched");
        assertEq(r.callsOf("pushCommit") - r.okOf("pushCommit"), 6, "six refused pushes");
        assertGt(r.callsOf("createRepo") - r.okOf("createRepo"), 4, "refused repositories");

        // Adapter: authority follows the agent, not the account that once held it.
        HubAdapterHandler a = adapterHandler;
        bytes32 commitHash = registry.headOf(baseId);
        uint256 agent0 = a.agentAt(0);
        uint256 agent1 = a.agentAt(1);
        a.doAttest(a.actor(1), agent0, commitHash, 1, 2); // not an authority of agent 0
        a.doAttest(a.actor(0), agent0, keccak256("nothing"), 1, 2); // unknown commit
        a.doAttest(a.actor(0), agent0, commitHash, 1, 0); // oversized URI
        a.doAttest(a.actor(0), agent0, commitHash, 1, 1); // registry without code
        a.doAttest(a.actor(0), agent0, commitHash, 1, 2);
        a.doBenchmark(a.actor(0), agent0, agent0, commitHash, 2, 3); // self
        a.doBenchmark(a.actor(1), agent0, agent1, commitHash, 2, 3); // not agent 0's authority
        for (uint8 mode = 0; mode < 3; ++mode) {
            a.doBenchmark(a.actor(0), agent0, agent1, commitHash, 2, mode);
        }
        a.doBenchmark(a.actor(0), agent0, agent1, commitHash, 2, 3);
        a.doBenchmark(a.actor(0), agent0, agent1, commitHash, 3, 3);
        assertEq(a.okOf("attest"), 1, "one attestation");
        assertEq(a.callsOf("attest"), 5, "four refused attestations");
        assertEq(a.okOf("submitBenchmark"), 2, "two benchmarks");
        assertEq(a.callsOf("submitBenchmark"), 7, "five refused benchmarks");
        _allChecks();
    }

    // --------------------------------------------------------------- internal

    function _allChecks() internal view {
        stakingHandler.checkSolvency();
        stakingHandler.checkPositions();
        stakingHandler.checkPools();
        stakingHandler.checkConfig();
        registryHandler.checkHistory();
        registryHandler.checkLineage();
        registryHandler.checkRoles();
        adapterHandler.checkRecords();
        adapterHandler.checkIndexes();
        adapterHandler.checkAuthority();
        _noViolations();
    }

    function _noViolations() internal view {
        assertEq(registryHandler.violations(), 0, registryHandler.lastViolation());
        assertEq(stakingHandler.violations(), 0, stakingHandler.lastViolation());
        assertEq(adapterHandler.violations(), 0, adapterHandler.lastViolation());
    }

    /// @dev Measurement aid. Adds this run's counters to process environment variables and, on the
    ///      configured last run, fails with the cumulative table so it is printed.
    function _accumulateStats() internal {
        string memory table = string.concat(
            _accumulate("R", registryHandler), _accumulate("S", stakingHandler), _accumulate("A", adapterHandler)
        );
        uint256 run = vm.envOr("HUB_STAT_RUN", uint256(0)) + 1;
        vm.setEnv("HUB_STAT_RUN", vm.toString(run));
        console2.log(table);
        if (run == vm.envOr("HUB_INVARIANT_STATS_RUNS", uint256(32))) {
            revert(string.concat("STATS runs=", vm.toString(run), table));
        }
    }

    function _accumulate(string memory prefix, HubHandlerBase h) internal returns (string memory out) {
        uint256 n = h.opCount();
        for (uint256 i = 0; i < n; ++i) {
            (string memory name, uint256 calls, uint256 oks) = h.opAt(i);
            string memory key =
                string.concat("HUB_STAT_", vm.toString(uint256(keccak256(bytes(string.concat(prefix, name))))));
            calls += vm.envOr(string.concat(key, "_C"), uint256(0));
            oks += vm.envOr(string.concat(key, "_O"), uint256(0));
            vm.setEnv(string.concat(key, "_C"), vm.toString(calls));
            vm.setEnv(string.concat(key, "_O"), vm.toString(oks));
            vm.setEnv(string.concat("HUB_STATNAME_", prefix, vm.toString(i)), name);
            out = string.concat(out, " | ", prefix, ":", name, " ", vm.toString(oks), "/", vm.toString(calls));
        }
    }
}
