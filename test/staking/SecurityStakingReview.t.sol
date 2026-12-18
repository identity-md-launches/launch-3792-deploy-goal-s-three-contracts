// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {StakingBase} from "./StakingBase.sol";
import {SecurityStaking} from "../../src/SecurityStaking.sol";
import {ISecurityStaking} from "../../src/interfaces/ISecurityStaking.sol";
import {ModelHubSpec} from "../../src/interfaces/ModelHubSpec.sol";

/// @notice Regressions for the findings of the independent review of the launch adaptation
///         (ADAPTATION.md, "Review findings"): a bounty is taken only while a stake can open, a
///         reopened challenge window is never shorter than a day, a commitment can be pinned to its
///         round, and the contract is never its own payee.
contract SecurityStakingReviewTest is StakingBase {
    address internal whistleblower = makeAddr("whistleblower");
    address internal sybil = makeAddr("auditor's second address");

    // ------------------------------------------------ fundBounty needs a stake that can open

    function _listedButNoResolver() internal returns (SecurityStaking fresh) {
        fresh = new SecurityStaking(owner, owner, address(registry));
        vm.prank(owner);
        fresh.addSupportedStablecoin(address(usdc)); // docs/DEPLOY.md section 6, step 1 only
        usdc.mint(sponsor, 10_000e6);
        vm.prank(sponsor);
        usdc.approve(address(fresh), type(uint256).max);
    }

    function _growPanelToFive() internal {
        address[] memory signers = new address[](5);
        uint256[] memory agentIds = new uint256[](5);
        for (uint256 i = 0; i < 5; ++i) {
            if (i < 3) {
                (signers[i], agentIds[i]) = (panelSigners[i], panelAgentIds[i]);
            } else {
                signers[i] = makeAddr(string.concat("late seat", vm.toString(i)));
                vm.prank(signers[i]);
                agentIds[i] = identity.register();
            }
        }
        resolver.setPanel(signers, agentIds); // threshold 2 is no majority of 5
    }

    function test_FundBounty_TakesNoTokenUntilAResolverIsSet() public {
        SecurityStaking fresh = _listedButNoResolver();
        vm.expectRevert(ISecurityStaking.ResolverNotSet.selector);
        vm.prank(sponsor);
        fresh.fundBounty(COMMIT, address(usdc), 10_000e6);
        assertEq(usdc.balanceOf(address(fresh)), 0);
        assertEq(fresh.totalAccounted(address(usdc)), 0);
        assertEq(fresh.unallocatedBounty(COMMIT, address(usdc)), 0);

        // Step 2 done: a stake can open, so a bounty may wait for it, and the first staker gets it.
        vm.prank(owner);
        fresh.setDisputeResolver(address(resolver), 2);
        vm.prank(sponsor);
        fresh.fundBounty(COMMIT, address(usdc), 10_000e6);
        assertEq(fresh.unallocatedBounty(COMMIT, address(usdc)), 10_000e6);
        usdc.mint(auditor, 1_000e6);
        vm.startPrank(auditor);
        usdc.approve(address(fresh), 1_000e6);
        uint256 id = fresh.stake(COMMIT, address(usdc), 1_000e6);
        vm.stopPrank();
        assertEq(fresh.unallocatedBounty(COMMIT, address(usdc)), 0);
        assertEq(fresh.pendingBounty(id), 10_000e6);
    }

    function test_FundBounty_RenouncingBeforeConfigurationLocksNothing() public {
        SecurityStaking fresh = _listedButNoResolver();
        vm.prank(owner);
        fresh.renounceOwnership();

        vm.expectRevert(ISecurityStaking.ResolverNotSet.selector);
        vm.prank(sponsor);
        fresh.fundBounty(COMMIT, address(usdc), 10_000e6);
        assertEq(usdc.balanceOf(sponsor), 10_000e6);
        assertEq(usdc.balanceOf(address(fresh)), 0);
        assertEq(fresh.totalAccounted(address(usdc)), 0);
    }

    function test_FundBounty_WithNobodyStakedRevertsLikeStakeWhileTheResolverIsUnusable() public {
        _growPanelToFive();
        _fund(usdc, sponsor, 500e6);
        _fund(usdc, auditor, 1_000e6);

        bytes memory reason = abi.encodeWithSelector(ISecurityStaking.ThresholdOutOfRange.selector, 2, 5);
        vm.expectRevert(reason);
        vm.prank(auditor);
        staking.stake(COMMIT, address(usdc), 1_000e6);
        vm.expectRevert(reason);
        vm.prank(sponsor);
        staking.fundBounty(COMMIT, address(usdc), 500e6);

        resolver.setPanel(panelSigners, panelAgentIds);
        resolver.setFeeRecipient(address(0));
        vm.expectRevert(ISecurityStaking.ResolverInvalid.selector);
        vm.prank(sponsor);
        staking.fundBounty(COMMIT, address(usdc), 500e6);
        assertEq(usdc.balanceOf(address(staking)), 0);

        // Usable again: accepted and parked.
        resolver.setFeeRecipient(feeRecipient);
        vm.prank(sponsor);
        staking.fundBounty(COMMIT, address(usdc), 500e6);
        assertEq(staking.unallocatedBounty(COMMIT, address(usdc)), 500e6);
        _assertSolvent(usdc);
    }

    /// @dev A bounty for a pool with live stake is owed to its positions at once and leaves with
    ///      them, whatever became of the resolver, so it is still accepted.
    function test_FundBounty_StillReachesLiveStakeWhileTheResolverIsUnusable() public {
        uint256 id = _stake(1_000e6);
        _growPanelToFive();

        _bounty(COMMIT, usdc, 500e6);
        assertEq(staking.unallocatedBounty(COMMIT, address(usdc)), 0);
        assertEq(staking.pendingBounty(id), 500e6);
        // The other pool of the same token has nobody staked.
        _fund(usdc, sponsor, 500e6);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ThresholdOutOfRange.selector, 2, 5));
        vm.prank(sponsor);
        staking.fundBounty(COMMIT2, address(usdc), 500e6);

        skip(7 days);
        vm.prank(auditor);
        staking.release(id);
        assertEq(staking.claimable(auditor, address(usdc)), 1_000e6 + 475e6);
        assertEq(staking.claimable(treasury, address(usdc)), 25e6);
        _assertSolvent(usdc);
    }

    // ------------------------------------------- a reopened window is never shorter than a day

    /// @dev The auditor's second address takes the single slot one second before the window ends
    ///      and never reveals. The window used to resume with that one second left.
    function test_Reopen_UnrevealedLastSecondChallengeDoesNotShutTheWhistleblowerOut() public {
        uint256 id = _stake(1_000e6);
        uint64 deadline0 = staking.getPosition(id).challengeDeadline;
        vm.warp(deadline0 - 1);
        _commitAs(sybil, id);
        _fund(usdc, whistleblower, 100e6);
        vm.expectRevert(
            abi.encodeWithSelector(
                ISecurityStaking.WrongState.selector, id, ISecurityStaking.PositionState.CHALLENGE_COMMITTED
            )
        );
        vm.prank(whistleblower);
        staking.commitChallenge(id, keccak256("blocked"));

        skip(ModelHubSpec.REVEAL_WINDOW + 1);
        staking.expireChallenge(id);
        uint64 deadline1 = staking.getPosition(id).challengeDeadline;
        assertEq(deadline1, vm.getBlockTimestamp() + ModelHubSpec.MIN_REOPENED_WINDOW);
        assertEq(deadline1, vm.getBlockTimestamp() + 1 days);

        // The next block, and any block of the following day: the auditor cannot leave and the
        // whistleblower can challenge.
        skip(12);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ChallengeWindowOpen.selector, deadline1));
        vm.prank(auditor);
        staking.release(id);
        vm.warp(deadline1 - 1);
        bytes32 commitment = staking.computeCommitment(id, whistleblower, EVIDENCE, SALT);
        vm.prank(whistleblower);
        staking.commitChallengeInRound(id, commitment, 2);
        _revealAs(whistleblower, id);
        _resolve(id, true);

        assertEq(staking.claimable(auditor, address(usdc)), 0, "the self-challenge saved nothing");
        assertEq(staking.claimable(whistleblower, address(usdc)), 700e6 + 100e6);
        assertEq(staking.claimable(treasury, address(usdc)), 100e6 + 200e6, "forfeited bond + 20%");
        assertEq(staking.claimable(feeRecipient, address(usdc)), 100e6);
        _assertSolvent(usdc);
    }

    function test_Reopen_RejectedLastSecondChallengeLeavesADayAsWell() public {
        uint256 id = _stake(1_000e6);
        vm.warp(staking.getPosition(id).challengeDeadline - 1);
        _dispute(id);
        skip(3 days);
        _resolve(id, false);
        assertEq(staking.getPosition(id).challengeDeadline, vm.getBlockTimestamp() + 1 days);
    }

    /// @dev With more than the minimum left, nothing changed: the window moves by the blocked time.
    function test_Reopen_WindowWithMoreThanADayLeftMovesByTheBlockedTimeOnly() public {
        uint256 id = _stake(1_000e6);
        uint64 deadline0 = staking.getPosition(id).challengeDeadline;
        skip(7 days - 1 days - 1); // one day and one second left
        _commitAs(sybil, id);
        skip(ModelHubSpec.REVEAL_WINDOW + 1);
        staking.expireChallenge(id);
        uint64 deadline1 = staking.getPosition(id).challengeDeadline;
        assertEq(deadline1, deadline0 + 1 days + 1);
        assertEq(deadline1 - vm.getBlockTimestamp(), 1 days + 1);
    }

    function testFuzz_Reopen_WindowIsTheBlockedTimeLaterAndNeverUnderADay(uint256 commitAfter, uint256 heldFor) public {
        commitAfter = bound(commitAfter, 0, 7 days - 1);
        heldFor = bound(heldFor, ModelHubSpec.REVEAL_WINDOW + 1, 30 days);
        uint256 id = _stake(1_000e6);
        uint256 deadline0 = staking.getPosition(id).challengeDeadline;
        skip(commitAfter);
        _commitAs(sybil, id);
        skip(heldFor);
        staking.expireChallenge(id);

        uint256 left = 7 days - commitAfter;
        uint256 deadline1 = staking.getPosition(id).challengeDeadline;
        assertEq(deadline1 - vm.getBlockTimestamp(), left > 1 days ? left : 1 days);
        assertGe(deadline1, deadline0 + heldFor, "never less than the blocked time");
        assertEq(staking.getPosition(id).openedAt + 7 days, deadline0);
    }

    // --------------------------------------------------- a commitment pinned to its round

    function test_CommitInRound_RefusesAStaleCommitmentBeforeTheBondIsTaken() public {
        uint256 id = _stake(1_000e6);
        bytes32 stale = staking.computeCommitment(id, whistleblower, EVIDENCE, SALT); // for round 1
        _fund(usdc, whistleblower, 100e6);
        _commitAs(sybil, id); // somebody else opens round 1
        skip(ModelHubSpec.REVEAL_WINDOW + 1);
        staking.expireChallenge(id);

        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ChallengeRoundChanged.selector, 1, 2));
        vm.prank(whistleblower);
        staking.commitChallengeInRound(id, stale, 1);
        assertEq(usdc.balanceOf(whistleblower), 100e6, "no bond taken");
        assertEq(uint8(_state(id)), uint8(ISecurityStaking.PositionState.ACTIVE));
        assertEq(staking.getPosition(id).challengeRound, 1);

        bytes32 fresh = staking.computeCommitment(id, whistleblower, EVIDENCE, SALT);
        assertTrue(fresh != stale);
        vm.prank(whistleblower);
        staking.commitChallengeInRound(id, fresh, 2);
        assertEq(staking.getPosition(id).challengeRound, 2);
        _revealAs(whistleblower, id);
        assertEq(uint8(_state(id)), uint8(ISecurityStaking.PositionState.DISPUTED));
        _assertSolvent(usdc);
    }

    function test_CommitInRound_KeepsEveryCheckOfCommitChallenge() public {
        uint256 id = _stake(1_000e6);
        _fund(usdc, whistleblower, 100e6);
        bytes32 commitment = staking.computeCommitment(id, whistleblower, EVIDENCE, SALT);

        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.PositionNotFound.selector, 99));
        vm.prank(whistleblower);
        staking.commitChallengeInRound(99, commitment, 1);
        vm.expectRevert(ISecurityStaking.AuditorCannotChallenge.selector);
        vm.prank(auditor);
        staking.commitChallengeInRound(id, commitment, 1);
        vm.expectRevert(ISecurityStaking.EmptyCommitment.selector);
        vm.prank(whistleblower);
        staking.commitChallengeInRound(id, bytes32(0), 1);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ChallengeRoundChanged.selector, 0, 1));
        vm.prank(whistleblower);
        staking.commitChallengeInRound(id, commitment, 0);
        vm.expectRevert(abi.encodeWithSelector(ISecurityStaking.ChallengeRoundChanged.selector, 2, 1));
        vm.prank(whistleblower);
        staking.commitChallengeInRound(id, commitment, 2);

        vm.expectEmit(address(staking));
        emit ISecurityStaking.ChallengeCommitted(
            id, whistleblower, 1, commitment, 100e6, uint64(vm.getBlockTimestamp() + ModelHubSpec.REVEAL_WINDOW)
        );
        vm.prank(whistleblower);
        staking.commitChallengeInRound(id, commitment, 1);
        assertEq(staking.getChallenge(id).challenger, whistleblower);

        vm.expectRevert(
            abi.encodeWithSelector(
                ISecurityStaking.WrongState.selector, id, ISecurityStaking.PositionState.CHALLENGE_COMMITTED
            )
        );
        vm.prank(sybil);
        staking.commitChallengeInRound(id, commitment, 2);

        uint64 deadline = staking.getPosition(id).challengeDeadline;
        skip(ModelHubSpec.REVEAL_WINDOW + 1);
        staking.expireChallenge(id);
        vm.warp(staking.getPosition(id).challengeDeadline);
        assertGt(vm.getBlockTimestamp(), deadline);
        vm.expectRevert(
            abi.encodeWithSelector(ISecurityStaking.ChallengeWindowClosed.selector, uint64(vm.getBlockTimestamp()))
        );
        vm.prank(whistleblower);
        staking.commitChallengeInRound(id, commitment, 2);
    }

    /// @dev RESIDUAL: `commitChallenge` keeps its signature and cannot know the round a commitment
    ///      was computed for. A stale one is accepted, can never be revealed and costs the bond.
    ///      Challengers use `commitChallengeInRound`.
    function test_Residual_UnpinnedCommitChallengeAcceptsAStaleCommitment() public {
        uint256 id = _stake(1_000e6);
        bytes32 stale = staking.computeCommitment(id, whistleblower, EVIDENCE, SALT);
        _fund(usdc, whistleblower, 100e6);
        _commitAs(sybil, id);
        skip(ModelHubSpec.REVEAL_WINDOW + 1);
        staking.expireChallenge(id);

        vm.prank(whistleblower);
        staking.commitChallenge(id, stale);
        skip(1);
        vm.expectRevert(ISecurityStaking.CommitmentMismatch.selector);
        vm.prank(whistleblower);
        staking.revealChallenge(id, EVIDENCE, SALT, URI);
    }

    // ------------------------------------------------------ the contract is never its own payee

    function test_Payee_TreasuryCannotBeTheStakingContract() public {
        vm.expectRevert(ISecurityStaking.PayeeIsThisContract.selector);
        vm.prank(owner);
        staking.setTreasury(address(staking));
        assertEq(staking.treasury(), treasury);

        address next = vm.computeCreateAddress(address(this), vm.getNonce(address(this)));
        vm.expectRevert(ISecurityStaking.PayeeIsThisContract.selector);
        new SecurityStaking(owner, next, address(registry));
    }

    function test_Payee_ResolverFeeRecipientCannotBeTheStakingContract() public {
        resolver.setFeeRecipient(address(staking));
        vm.expectRevert(ISecurityStaking.ResolverInvalid.selector);
        vm.prank(owner);
        staking.setDisputeResolver(address(resolver), 2);

        // A resolver that was valid when it was set and changed afterwards: no position snapshots it.
        _fund(usdc, auditor, 1_000e6);
        vm.expectRevert(ISecurityStaking.ResolverInvalid.selector);
        vm.prank(auditor);
        staking.stake(COMMIT, address(usdc), 1_000e6);
        vm.expectRevert(ISecurityStaking.ResolverInvalid.selector);
        staking.currentTermsHash();
    }

    function test_Payee_AwardCannotNameTheStakingContract() public {
        uint256 id = _stake(1_000e6);
        _dispute(id);
        bytes32 digest = staking.hashAward(id, address(staking));
        ISecurityStaking.VerdictSignature[] memory sigs = new ISecurityStaking.VerdictSignature[](2);
        sigs[0] = ISecurityStaking.VerdictSignature(0, _sign(panelKeys[0], digest));
        sigs[1] = ISecurityStaking.VerdictSignature(1, _sign(panelKeys[1], digest));

        vm.expectRevert(ISecurityStaking.PayeeIsThisContract.selector);
        staking.resolveDisputeWithAward(id, address(staking), panelSigners, panelAgentIds, sigs);
        assertEq(uint8(_state(id)), uint8(ISecurityStaking.PositionState.DISPUTED));

        // Nothing is credited to the contract by any path of this test, so nothing can be burned.
        _resolve(id, true);
        assertEq(staking.claimable(address(staking), address(usdc)), 0);
        _assertSolvent(usdc);
    }
}
