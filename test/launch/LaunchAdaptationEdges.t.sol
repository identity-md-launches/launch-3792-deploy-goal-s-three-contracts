// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ISecurityStaking} from "../../src/interfaces/ISecurityStaking.sol";
import {IAgentReputationAdapter} from "../../src/interfaces/IAgentReputationAdapter.sol";
import {LaunchBase} from "./LaunchBase.sol";

/// @notice Edges of the review changes on the launched contracts that the regressions in
///         test/staking/SecurityStakingReview.t.sol leave open: every round but the next one is
///         refused, the treasury refuses only zero and the contract itself, a pool that emptied
///         again takes a bounty only while a stake can open, and an agent wallet of one agent
///         cannot rate its owner's other agent.
contract LaunchAdaptationEdgesTest is LaunchBase {
    function setUp() public {
        _launch();
        _configure(3, 2, 0);
    }

    // --------------------------------------------------- commitChallengeInRound

    /// forge-config: default.fuzz.runs = 512
    function testFuzz_CommitInRound_OnlyTheNextRoundOpens(uint8 failed, uint32 round) public {
        failed = uint8(bound(failed, 0, 3));
        uint256 id = _stakeOf(auditor, usdc, 1_000e6);
        for (uint256 i = 0; i < failed; ++i) {
            _commitBy(stranger, id);
            skip(1 days + 1);
            staking.expireChallenge(id);
        }
        uint32 next = uint32(failed) + 1;
        ISecurityStaking.Position memory p = staking.getPosition(id);
        assertEq(p.challengeRound + 1, next);

        bytes32 commitment = staking.computeCommitment(id, challenger, EVIDENCE, SALT);
        _give(usdc, challenger, p.bond);
        uint256 held = usdc.balanceOf(challenger);
        uint256 accounted = staking.totalAccounted(address(usdc));
        if (round != next) {
            vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ChallengeRoundChanged.selector, round, next));
            vm.prank(challenger);
            staking.commitChallengeInRound(id, commitment, round);
            assertEq(usdc.balanceOf(challenger), held, "no bond taken");
            assertEq(staking.totalAccounted(address(usdc)), accounted);
            assertEq(keccak256(abi.encode(staking.getPosition(id))), keccak256(abi.encode(p)), "position unchanged");
        }
        vm.prank(challenger);
        staking.commitChallengeInRound(id, commitment, next);
        assertEq(staking.getPosition(id).challengeRound, next);
        assertEq(usdc.balanceOf(challenger), held - p.bond);
        skip(1);
        vm.prank(challenger);
        staking.revealChallenge(id, EVIDENCE, SALT, URI);
        assertEq(_state(id), uint8(ISecurityStaking.PositionState.DISPUTED));
    }

    // ------------------------------------------------------------- setTreasury

    function testFuzz_SetTreasury_RefusesOnlyZeroAndTheContract(address next) public {
        address before = staking.treasury();
        vm.prank(launchOwner);
        if (next == address(0)) {
            vm.expectRevert(ISecurityStaking.ZeroAddress.selector);
        } else if (next == address(staking)) {
            vm.expectRevert(ISecurityStaking.PayeeIsThisContract.selector);
        }
        staking.setTreasury(next);
        bool refused = next == address(0) || next == address(staking);
        assertEq(staking.treasury(), refused ? before : next);
    }

    function test_SetTreasury_TheContractIsRefusedFromEveryCaller() public {
        vm.expectRevert(ISecurityStaking.PayeeIsThisContract.selector);
        vm.prank(launchOwner);
        staking.setTreasury(address(staking));
        vm.expectRevert(abi.encodeWithSignature("OwnableUnauthorizedAccount(address)", stranger));
        vm.prank(stranger);
        staking.setTreasury(address(staking));
        assertEq(staking.treasury(), launchOwner);
    }

    // --------------------------------------------------- fundBounty, pool emptied

    function test_FundBounty_PoolThatEmptiedAgainTakesABountyOnlyWhileAStakeCanOpen() public {
        uint256 id = _stakeOf(auditor, usdc, 1_000e6);
        _bounty(usdc, 10e6);
        vm.warp(staking.getPosition(id).challengeDeadline);
        vm.prank(auditor);
        staking.release(id);
        assertEq(staking.totalStaked(commitHash, address(usdc)), 0);

        // The resolver turns unusable after the pool emptied: no stake can open, so no bounty is taken.
        resolver.setFeeRecipient(address(0));
        _give(usdc, sponsor, 5e6);
        uint256 held = usdc.balanceOf(sponsor);
        uint256 accounted = staking.totalAccounted(address(usdc));
        vm.expectRevert(ISecurityStaking.ResolverInvalid.selector);
        vm.prank(sponsor);
        staking.fundBounty(commitHash, address(usdc), 5e6);
        assertEq(usdc.balanceOf(sponsor), held);
        assertEq(staking.totalAccounted(address(usdc)), accounted);
        _give(usdc, auditor, 1_000e6);
        vm.expectRevert(ISecurityStaking.ResolverInvalid.selector);
        vm.prank(auditor);
        staking.stake(commitHash, address(usdc), 1_000e6);

        // Repaired, the bounty waits and the next staker gets it whole.
        resolver.setFeeRecipient(feeRecipient);
        vm.prank(sponsor);
        staking.fundBounty(commitHash, address(usdc), 5e6);
        assertEq(staking.unallocatedBounty(commitHash, address(usdc)), 5e6);
        uint256 next = _stakeOf(stranger, usdc, 1_000e6);
        assertEq(staking.pendingBounty(next), 5e6);
        assertEq(staking.unallocatedBounty(commitHash, address(usdc)), 0);
    }

    function test_FundBounty_ZeroAndUnknownCommitAreRefusedBeforeTheResolverIsRead() public {
        resolver.setFeeRecipient(address(0));
        _give(usdc, sponsor, 5e6);
        vm.expectRevert(ISecurityStaking.ZeroAmount.selector);
        vm.prank(sponsor);
        staking.fundBounty(commitHash, address(usdc), 0);
        bytes32 unknown = keccak256("no such commit");
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.CommitNotFound.selector, unknown));
        vm.prank(sponsor);
        staking.fundBounty(unknown, address(usdc), 5e6);
        assertEq(usdc.balanceOf(sponsor), 5e6);
    }

    // ------------------------------------------- adapter, the agent-wallet route

    function _input(uint256 agentId, uint256 subjectAgentId)
        internal
        view
        returns (IAgentReputationAdapter.BenchmarkInput memory)
    {
        return IAgentReputationAdapter.BenchmarkInput({
            identityRegistry: address(identity),
            reputationRegistry: address(reputation),
            agentId: agentId,
            subjectAgentId: subjectAgentId,
            commitHash: commitHash,
            value: 9_100,
            valueDecimals: 2,
            benchmarkTag: "mmlu",
            resultURI: "ipfs://result",
            resultHash: keccak256("result")
        });
    }

    function test_SameOwner_AgentWalletOfOneAgentCannotRateItsOwnersOtherAgent() public {
        address agentOwner = makeAddr("agent owner");
        (address hot, uint256 hotKey) = makeAddrAndKey("agent wallet of the first agent only");
        vm.startPrank(agentOwner);
        uint256 first = identity.register();
        uint256 second = identity.register();
        uint256 deadline = vm.getBlockTimestamp() + 1 hours;
        identity.setAgentWallet(first, hot, deadline, _sign(hotKey, identity.walletProofDigest(first, hot, deadline)));
        vm.stopPrank();
        assertTrue(adapter.isAgentAuthority(address(identity), first, hot));
        assertFalse(adapter.isAgentAuthority(address(identity), second, hot));

        vm.expectRevert(abi.encodeWithSelector(IAgentReputationAdapter.SelfBenchmark.selector, first, second));
        vm.prank(hot);
        adapter.submitBenchmark(_input(first, second));
        assertEq(adapter.benchmarkCount(), 0);
        assertEq(reputation.getLastIndex(second, address(adapter)), 0);

        // An agent of another owner it still rates.
        vm.prank(stranger);
        uint256 foreign = identity.register();
        vm.prank(hot);
        adapter.submitBenchmark(_input(first, foreign));
        assertEq(adapter.benchmarkCount(), 1);
    }

    function test_SameOwner_ASubjectThatDoesNotExistIsRefused() public {
        vm.prank(stranger);
        uint256 agent = identity.register();
        uint256 missing = agent + 1_000;
        vm.expectRevert(abi.encodeWithSignature("ERC721NonexistentToken(uint256)", missing));
        vm.prank(stranger);
        adapter.submitBenchmark(_input(agent, missing));
        assertEq(adapter.benchmarkCount(), 0);
    }
}
